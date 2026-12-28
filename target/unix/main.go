// Claude Stick helper for Linux and macOS. Runs in a terminal the person can see, as the logged-in
// user, and carries out requests from the stick until the terminal is closed or the stick is unplugged.
// Protocol: one JSON object per line in each direction, binary data as base64.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
)

const chunk = 48 * 1024

type msg map[string]any

type request struct {
	ID, Op           string
	Cmd, Cwd, Target string
	TimeoutMS        int64 `json:"timeout_ms"`
	Path             string
	Offset, Length   int64
	Data             []byte
	Append           int
	MaxWidth         int `json:"max_width"`
	Quality          int
	Token, Kind      string
}

type helper struct {
	host   string
	camera camera

	writing sync.Mutex
	conn    net.Conn

	mu      sync.Mutex // guards the two below
	cwd     string
	running map[string]*exec.Cmd
}

func main() {
	addr := "10.55.0.1:7000"
	if len(os.Args) > 1 {
		addr = os.Args[1]
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Usage: claude-stick-helper [host:port]")
		os.Exit(2)
	}
	conn, err := dial(addr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Could not reach the Claude Stick at %s. Is it plugged in?\n", addr)
		os.Exit(1)
	}
	h := &helper{host: host, conn: conn, cwd: home(), running: map[string]*exec.Cmd{}}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT)
	go func() { <-stop; h.quit() }()
	go h.watchCable()

	fmt.Printf("Claude Stick is connected as %s. Close this window to disconnect.\n", userName())
	h.loop()
	h.quit()
}

func dial(addr string) (net.Conn, error) {
	d := net.Dialer{Timeout: 10 * time.Second, KeepAliveConfig: net.KeepAliveConfig{
		Enable: true, Idle: 10 * time.Second, Interval: 5 * time.Second, Count: 4}}
	return d.Dial("tcp", addr)
}

func (h *helper) loop() {
	in := bufio.NewReader(h.conn)
	for {
		line, err := in.ReadBytes('\n')
		if err != nil {
			return
		}
		r := request{TimeoutMS: 120000, Length: -1, MaxWidth: 1600, Quality: 75}
		if err := json.Unmarshal(line, &r); err != nil {
			if r.ID != "" {
				h.send(r.ID, msg{"done": true, "error": "bad request: " + err.Error()})
			}
			continue
		}
		go h.handle(r)
	}
}

// watchCable notices an unplugged stick. Its network adapter disappears, but nothing tells the connection.
func (h *helper) watchCable() {
	own := h.conn.LocalAddr().(*net.TCPAddr).IP
	for range time.Tick(2 * time.Second) {
		addrs, err := net.InterfaceAddrs()
		if err == nil && !slices.ContainsFunc(addrs, func(a net.Addr) bool {
			n, ok := a.(*net.IPNet)
			return ok && n.IP.Equal(own)
		}) {
			h.quit()
		}
	}
}

// quit stops every running command and ends the helper. The lock stays held, so no new command can start.
func (h *helper) quit() {
	h.mu.Lock()
	for _, cmd := range h.running {
		killGroup(cmd)
	}
	h.camera.cleanUp()
	fmt.Println("\nDisconnected from the Claude Stick.")
	os.Exit(0)
}

func (h *helper) send(id string, m msg) {
	m["id"] = id
	b, _ := json.Marshal(m)
	h.writing.Lock()
	defer h.writing.Unlock()
	h.conn.Write(append(b, '\n')) // if this fails the connection is gone, and loop ends the helper
}

// sendAll sends data in pieces and returns how much there was.
func (h *helper) sendAll(id, name string, from io.Reader) (total int64, err error) {
	buf := make([]byte, chunk)
	for {
		n, err := io.ReadFull(from, buf)
		if n > 0 {
			h.send(id, msg{name: buf[:n]})
			total += int64(n)
		}
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			return total, nil
		}
		if err != nil {
			return total, err
		}
	}
}

func (h *helper) handle(r request) {
	var answer msg
	var err error
	switch r.Op {
	case "hello":
		answer = h.hello()
	case "run":
		say("run", r.Cmd)
		answer, err = h.run(r)
	case "kill":
		say("stop", "")
		answer = msg{"killed": h.kill(r.Target)}
	case "read":
		answer, err = h.read(r)
	case "write":
		answer, err = h.write(r)
	case "screenshot":
		say("screenshot", "")
		answer, err = h.screenshot(r)
	case "data":
		answer, err = msg{}, h.data(r)
	default:
		err = errors.New("unknown op")
	}
	if err != nil {
		answer = msg{"error": err.Error()}
	}
	answer["done"] = true
	h.send(r.ID, answer)
}

func (h *helper) hello() msg {
	name, _ := os.Hostname()
	m := msg{"os": strings.Replace(runtime.GOOS, "darwin", "macos", 1), "version": osVersion(), "arch": runtime.GOARCH,
		"host": name, "user": userName(), "admin": os.Geteuid() == 0, "cwd": h.folder(), "keyboard": "",
		"screen": nil, "screens": 0}
	caps := []string{"copy"}
	if p, err := h.camera.grab(); err == nil {
		m["screen"], m["screens"] = []int{0, 0, p.width, p.height}, h.camera.count()
	}
	if h.camera.pace() > 0 {
		caps = append(caps, "stream")
	}
	m["caps"] = caps
	return m
}

// data opens the second connection, which carries file copies or the live screen.
func (h *helper) data(r request) error {
	serve := map[string]func(net.Conn){"copy": h.copyFiles, "stream": h.stream}[r.Kind]
	if serve == nil {
		return errors.New("unknown kind of data connection")
	}
	if r.Kind == "stream" {
		if _, err := h.camera.grab(); err != nil {
			return err
		}
		if h.camera.pace() == 0 {
			return errors.New("Live view is off because every picture would make this desktop flash. Single screenshots work.")
		}
	}
	port := os.Getenv("STICK_DATA_PORT") // for tests
	if port == "" {
		port = "7001"
	}
	conn, err := dial(net.JoinHostPort(h.host, port))
	if err != nil {
		return err
	}
	if _, err := io.WriteString(conn, r.Token+"\n"); err != nil {
		conn.Close()
		return err
	}
	go serve(conn)
	return nil
}

func home() string {
	if dir, err := os.UserHomeDir(); err == nil && isDir(dir) {
		return dir
	}
	return "/"
}

func userName() string {
	if u, err := user.Current(); err == nil {
		return u.Username
	}
	return fmt.Sprint(os.Getuid())
}

// say prints one line per request, so the person at the computer can follow along.
func say(what, detail string) {
	first, _, more := strings.Cut(strings.TrimSpace(detail), "\n")
	// Control characters could change what the terminal shows, invisible ones what a name looks like
	line := []rune(strings.Map(func(r rune) rune {
		if r == '\t' {
			return ' '
		}
		if !unicode.IsPrint(r) {
			return -1
		}
		return r
	}, first))
	if len(line) > 150 {
		line, more = line[:150], true
	}
	text := string(line)
	if more {
		text += " ..."
	}
	fmt.Println(strings.TrimRight(fmt.Sprintf("  %s  %-11s %s", time.Now().Format("15:04:05"), what, text), " "))
}
