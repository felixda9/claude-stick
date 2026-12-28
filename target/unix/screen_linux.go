package main

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"time"
)

func osVersion() string {
	b, _ := os.ReadFile("/etc/os-release")
	for line := range strings.Lines(string(b)) {
		if name, ok := strings.CutPrefix(strings.TrimSpace(line), "PRETTY_NAME="); ok {
			return strings.Trim(name, `"'`)
		}
	}
	return "Linux"
}

func openScreen() (screen, error) {
	if os.Getenv("WAYLAND_DISPLAY") != "" || os.Getenv("XDG_SESSION_TYPE") == "wayland" {
		return &tools{wayland: true}, nil
	}
	if os.Getenv("DISPLAY") == "" {
		return nil, errors.New("There is no screen here. To allow screenshots, start the helper in a terminal window on the desktop.")
	}
	x, err := openX11()
	if err != nil {
		return &tools{}, nil
	}
	if x.onWayland() { // sudo hides the two variables above
		x.conn.Close()
		return &tools{wayland: true}, nil
	}
	return x, nil
}

// tools takes pictures with a screenshot program, because Wayland does not let others see the screen.
type tools struct {
	wayland bool
	using   int
}

var known = []struct {
	command string
	x11     bool // sees nothing useful on Wayland
	flashes bool // lights up the whole screen for every picture
}{
	{command: "grim -c"},
	{command: "spectacle -b -n -f -p -o"},
	{command: "spectacle -b -n -f -o"}, // older ones cannot add the mouse pointer
	{command: "gnome-screenshot -p -f", flashes: true},
	{command: "scrot -p", x11: true},
	{command: "maim", x11: true},
	{command: "import -window root", x11: true},
}

func (t *tools) grab() (picture, error) {
	for ; t.using < len(known); t.using++ {
		command := strings.Fields(known[t.using].command)
		if _, err := exec.LookPath(command[0]); err != nil || known[t.using].x11 && t.wayland {
			continue
		}
		if p, err := tool(".png", command...); err == nil {
			return p, nil
		}
	}
	if t.wayland {
		return picture{}, errors.New("No program here can take a picture of this Wayland desktop. Install gnome-screenshot (GNOME), " +
			"spectacle (KDE) or grim (Sway, Hyprland), and start the helper without sudo.")
	}
	return picture{}, errors.New("The screen could not be read. Installing scrot or maim may help.")
}

func (t *tools) pace() time.Duration {
	if known[t.using].flashes {
		return 0
	}
	return 500 * time.Millisecond
}

// count asks the X server, which most Wayland desktops also run.
func (t *tools) count() int {
	x, err := openX11()
	if err != nil {
		return 1
	}
	defer x.conn.Close()
	return x.count()
}
