package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

// The command arrives on stdin, so it has no length limit and needs no quoting. The last folder comes
// back through a spare descriptor: %d is one that scripts are unlikely to use themselves.
const runner = `exec %[1]d>&3 3>&-; trap 'pwd >&%[1]d' EXIT; eval "exec </dev/null; $(cat)"`

func (h *helper) run(r request) (msg, error) {
	dir, err := h.runFolder(r.Cwd)
	if err != nil {
		return nil, err
	}
	shell, spare := "bash", 99
	if _, err := exec.LookPath(shell); err != nil {
		shell, spare = "sh", 7 // plain sh only knows descriptors 0 to 9
	}
	cmd := exec.Command(shell, "-c", fmt.Sprintf(runner, spare))
	cmd.Dir = dir
	cmd.Stdin = strings.NewReader(r.Cmd)
	// Its own session makes one group to stop, and lets sudo fail at once instead of waiting for a password
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}

	lastFolder, folderEnd, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer lastFolder.Close()
	cmd.ExtraFiles = []*os.File{folderEnd}
	out := &output{send: func(name string, b []byte) { h.send(r.ID, msg{name: b}) }}
	outEnd, err := out.pipe("out")
	if err != nil {
		folderEnd.Close()
		return nil, err
	}
	errEnd, err := out.pipe("err")
	if err != nil {
		folderEnd.Close()
		outEnd.Close()
		return nil, err
	}
	cmd.Stdout, cmd.Stderr = outEnd, errEnd

	h.mu.Lock()
	err = cmd.Start()
	if err == nil {
		h.running[r.ID] = cmd
	}
	h.mu.Unlock()
	folderEnd.Close()
	outEnd.Close()
	errEnd.Close()
	if err != nil {
		return nil, err
	}

	timer := time.AfterFunc(time.Duration(r.TimeoutMS)*time.Millisecond, func() { killGroup(cmd) })
	cmd.Wait()
	timedOut := !timer.Stop()
	h.mu.Lock()
	delete(h.running, r.ID)
	h.mu.Unlock()
	out.finish()

	if lastFolder.SetReadDeadline(time.Now().Add(100*time.Millisecond)) == nil {
		b := make([]byte, 8192)
		n, _ := lastFolder.Read(b)
		if now := strings.TrimSuffix(string(b[:n]), "\n"); isDir(now) {
			h.setFolder(now)
		}
	}
	return msg{"exit": exitCode(cmd.ProcessState), "timed_out": timedOut, "cwd": h.folder()}, nil
}

// runFolder never falls back silently: the same command in another folder could do damage.
func (h *helper) runFolder(asked string) (string, error) {
	if asked != "" {
		if dir := h.full(asked); isDir(dir) {
			return dir, nil
		}
		return "", fmt.Errorf("there is no folder %s", asked)
	}
	dir := h.folder()
	if !isDir(dir) {
		h.setFolder(home())
		return "", fmt.Errorf("the folder %s is gone, so nothing was run. The working folder is now %s", dir, home())
	}
	return dir, nil
}

func (h *helper) folder() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cwd
}

func (h *helper) setFolder(dir string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.cwd = dir
}

func (h *helper) kill(id string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	cmd := h.running[id]
	return cmd != nil && killGroup(cmd) == nil
}

func killGroup(cmd *exec.Cmd) error {
	return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
}

// exitCode follows the shell's habit of 128 + signal for a command that was killed.
func exitCode(s *os.ProcessState) int {
	if w := s.Sys().(syscall.WaitStatus); w.Signaled() {
		return 128 + int(w.Signal())
	}
	return s.ExitCode()
}

// output passes on what a command prints while it runs.
type output struct {
	send     func(name string, b []byte)
	readers  sync.WaitGroup
	mu       sync.Mutex
	finished bool
}

func (o *output) pipe(name string) (*os.File, error) {
	r, w, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	o.readers.Go(func() {
		defer r.Close()
		b := make([]byte, chunk)
		for {
			n, err := r.Read(b)
			o.mu.Lock()
			if n > 0 && !o.finished {
				o.send(name, b[:n])
			}
			o.mu.Unlock()
			if err != nil {
				return
			}
		}
	})
	return w, nil
}

// finish waits briefly for the last output. A program left in the background can hold the pipes open;
// they are still read after this, because a closed pipe would end that program at its next message.
func (o *output) finish() {
	drained := make(chan struct{})
	go func() { o.readers.Wait(); close(drained) }()
	select {
	case <-drained:
	case <-time.After(time.Second):
	}
	o.mu.Lock()
	o.finished = true
	o.mu.Unlock()
}
