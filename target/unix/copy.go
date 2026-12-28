package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

type copyRequest struct {
	Op, Path, Key string
	Size, Offset  int64
	Mtime         float64
}

type fileEntry struct {
	Path  string `json:"p"`
	Size  int64  `json:"s"`
	Mtime int64  `json:"t"`
}

// errCut means file bytes were already under way, so an answer could not be told apart from them.
type errCut struct{ error }

func cut(path string, err error) error {
	if err == io.EOF || err == io.ErrUnexpectedEOF {
		err = errors.New("the connection was lost")
	}
	return errCut{fmt.Errorf("%s: %w", path, err)}
}

// copyFiles serves one copy connection: a JSON line per request and per answer, with raw bytes in between.
func (h *helper) copyFiles(conn net.Conn) {
	defer conn.Close()
	in := bufio.NewReaderSize(conn, 256*1024)
	for {
		line, err := in.ReadBytes('\n')
		if err != nil {
			return
		}
		var r copyRequest
		var answer any
		if err = json.Unmarshal(line, &r); err == nil {
			answer, err = h.copyOne(r, h.full(r.Path), in, conn)
		}
		if e := (errCut{}); errors.As(err, &e) {
			say("copy ended", e.Error())
			return
		}
		if err != nil {
			answer = msg{"error": err.Error()}
		}
		if answer != nil && writeLine(conn, answer) != nil {
			return
		}
	}
}

func writeLine(w io.Writer, answer any) error {
	b, err := json.Marshal(answer)
	if err == nil {
		_, err = w.Write(append(b, '\n'))
	}
	return err
}

func (h *helper) copyOne(r copyRequest, path string, in io.Reader, conn net.Conn) (any, error) {
	switch r.Op {
	case "stat":
		return stat(path)
	case "list":
		say("list", path)
		return list(path)
	case "mkdir":
		say("new folder", path)
		return msg{"ok": true}, os.MkdirAll(path, 0o777)
	case "put":
		say("copy to", fmt.Sprintf("%s (%s)", path, size(r.Size)))
		return msg{"ok": true}, put(r, path, in, conn)
	case "get":
		return nil, get(r, path, conn)
	}
	return nil, errors.New("unknown op")
}

func stat(path string) (any, error) {
	st, err := os.Stat(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return msg{"kind": "none", "size": 0, "mtime": 0, "path": path}, nil
	case err != nil:
		return nil, err
	case st.IsDir():
		return msg{"kind": "dir", "size": 0, "mtime": st.ModTime().Unix(), "path": path}, nil
	case !st.Mode().IsRegular():
		return nil, fmt.Errorf("%s is not a normal file", path)
	}
	return msg{"kind": "file", "size": st.Size(), "mtime": st.ModTime().Unix(), "path": path}, nil
}

func list(path string) (any, error) {
	root, err := filepath.EvalSymlinks(path)
	if err != nil {
		return nil, err
	}
	if !isDir(root) {
		return nil, fmt.Errorf("%s is not a folder", path)
	}
	files, dirs, skipped := []fileEntry{}, []string{}, 0
	err = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if p == root {
			return err
		}
		name, _ := filepath.Rel(root, p)
		switch {
		case err != nil: // a folder that cannot be opened; it was already added by an earlier call
			skipped++
		case !utf8.ValidString(name): // JSON could not carry this name
			skipped++
			if d.IsDir() {
				return fs.SkipDir
			}
		case d.IsDir():
			dirs = append(dirs, name)
		default:
			const readable = 4
			st, err := d.Info()
			if err != nil || !st.Mode().IsRegular() || syscall.Access(p, readable) != nil {
				skipped++
				return nil
			}
			files = append(files, fileEntry{name, st.Size(), st.ModTime().Unix()})
		}
		return nil
	})
	return msg{"path": path, "files": files, "dirs": dirs, "skipped": skipped}, err
}

var keyPattern = regexp.MustCompile(`^[0-9a-fA-F]{16}$`)

// put receives a file. It grows next to its final place under a temporary name, so a broken copy can
// continue later and the old file stays whole until the new one is complete.
func put(r copyRequest, path string, in io.Reader, conn net.Conn) error {
	if r.Size < 0 || !keyPattern.MatchString(r.Key) {
		return errors.New("bad put request")
	}
	if real, err := filepath.EvalSymlinks(path); err == nil {
		path = real // replace the file a link points to, not the link
	}
	old, err := regular(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	folder, name := filepath.Split(path)
	if err := os.MkdirAll(folder, 0o777); err != nil {
		return err
	}
	// A file name can have 255 bytes, and this one is 23 longer than the original
	short := strings.ToValidUTF8(name[:min(len(name), 230)], "")
	part := filepath.Join(folder, "."+short+"."+r.Key+".part")

	var have int64
	if st, err := os.Lstat(part); err == nil && st.Size() <= r.Size {
		have = st.Size()
	}
	if free, known := freeSpace(folder); known && free < r.Size-have {
		return fmt.Errorf("not enough space: %s needed, %s free", size(r.Size-have), size(free))
	}
	mode := fs.FileMode(0o666)
	if old != nil {
		mode = old.Mode().Perm() | 0o600
	}
	f, err := os.OpenFile(part, os.O_RDWR|os.O_CREATE, mode)
	if err != nil {
		return err
	}
	defer f.Close()
	if have == 0 {
		if err := f.Truncate(0); err != nil {
			return err
		}
	}
	sum := sha256.New()
	if _, err := io.CopyN(sum, f, have); err != nil {
		return err
	}

	if err := writeLine(conn, msg{"have": have}); err != nil {
		return cut(path, err)
	}
	want := make([]byte, sha256.Size)
	if _, err := io.CopyN(io.MultiWriter(f, sum), in, r.Size-have); err != nil {
		return cut(path, err)
	}
	if _, err := io.ReadFull(in, want); err != nil {
		return cut(path, err)
	}
	if !bytes.Equal(sum.Sum(nil), want) {
		os.Remove(part)
		return errors.New("the file arrived damaged and was thrown away, please copy it again")
	}
	if old != nil { // keep who may use the file, also when running as root
		if owner, ok := old.Sys().(*syscall.Stat_t); ok {
			f.Chown(int(owner.Uid), int(owner.Gid))
		}
		f.Chmod(old.Mode().Perm())
	}
	if err := f.Close(); err != nil {
		return err
	}
	if r.Mtime > 0 {
		os.Chtimes(part, time.Time{}, time.Unix(int64(r.Mtime), 0))
	}
	return os.Rename(part, path)
}

func get(r copyRequest, path string, conn net.Conn) error {
	if _, err := regular(path); err != nil {
		return err
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	if r.Offset < 0 || r.Offset > st.Size() {
		return errors.New("the offset is outside the file")
	}
	say("copy from", fmt.Sprintf("%s (%s)", path, size(st.Size())))
	sum := sha256.New()
	if _, err := io.CopyN(sum, f, r.Offset); err != nil {
		return err
	}
	if err := writeLine(conn, msg{"size": st.Size(), "mtime": st.ModTime().Unix()}); err != nil {
		return cut(path, err)
	}
	if _, err := io.CopyN(io.MultiWriter(conn, sum), f, st.Size()-r.Offset); err != nil {
		return cut(path, err)
	}
	if _, err := conn.Write(sum.Sum(nil)); err != nil {
		return cut(path, err)
	}
	return nil
}

func freeSpace(folder string) (free int64, known bool) {
	var st syscall.Statfs_t
	if syscall.Statfs(folder, &st) != nil || st.Blocks == 0 {
		return 0, false
	}
	return int64(st.Bavail) * int64(st.Bsize), true
}

func size(n int64) string {
	v, unit := float64(n), 0
	for v >= 1024 && unit < 4 {
		v, unit = v/1024, unit+1
	}
	if unit == 0 {
		return fmt.Sprintf("%d bytes", n)
	}
	return fmt.Sprintf("%.1f %s", v, []string{"", "KB", "MB", "GB", "TB"}[unit])
}
