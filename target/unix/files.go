package main

import (
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

var variable = regexp.MustCompile(`\$(\w+|\{\w+\})`)

// full makes a path absolute. Unknown variables stay as they are, since $ is allowed in file names.
func (h *helper) full(path string) string {
	path = variable.ReplaceAllStringFunc(path, func(v string) string {
		if value, ok := os.LookupEnv(strings.Trim(v, "${}")); ok {
			return value
		}
		return v
	})
	if path == "~" || strings.HasPrefix(path, "~/") {
		path = home() + path[1:]
	}
	if !filepath.IsAbs(path) {
		path = filepath.Join(h.folder(), path)
	}
	return filepath.Clean(path)
}

func isDir(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.IsDir()
}

// regular refuses folders, and devices and pipes, which could be endless or block.
func regular(path string) (fs.FileInfo, error) {
	st, err := os.Stat(path)
	switch {
	case err != nil:
		return nil, err
	case st.IsDir():
		return nil, fmt.Errorf("%s is a folder", path)
	case !st.Mode().IsRegular():
		return nil, fmt.Errorf("%s is not a normal file", path)
	}
	return st, nil
}

func (h *helper) read(r request) (msg, error) {
	path := h.full(r.Path)
	say("read", path)
	if _, err := regular(path); err != nil {
		return nil, err
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if _, err := f.Seek(r.Offset, io.SeekStart); err != nil {
		return nil, err
	}
	var from io.Reader = f
	if r.Length >= 0 {
		from = io.LimitReader(f, r.Length)
	}
	if _, err := h.sendAll(r.ID, "data", from); err != nil {
		return nil, err
	}
	st, err := f.Stat()
	if err != nil {
		return nil, err
	}
	return msg{"size": st.Size(), "path": path}, nil
}

func (h *helper) write(r request) (msg, error) {
	path := h.full(r.Path)
	say("write", path)
	if err := os.MkdirAll(filepath.Dir(path), 0o777); err != nil {
		return nil, err
	}
	how := os.O_TRUNC
	if r.Append != 0 {
		how = os.O_APPEND
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|how, 0o666)
	if err != nil {
		return nil, err
	}
	n, err := f.Write(r.Data)
	if closing := f.Close(); err == nil {
		err = closing
	}
	if err != nil {
		return nil, err
	}
	return msg{"path": path, "written": n}, nil
}
