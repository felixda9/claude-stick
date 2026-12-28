package main

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"time"
)

func osVersion() string {
	b, err := exec.Command("sw_vers", "-productVersion").Output()
	if err != nil {
		return "macOS"
	}
	return strings.TrimSpace(string(b))
}

func openScreen() (screen, error) { return &mac{}, nil }

// mac takes pictures of the main display with the tool that comes with macOS.
type mac struct{ allowed bool }

func (m *mac) grab() (picture, error) {
	// The first use also makes macOS ask the person for permission
	p, err := tool(".jpg", "screencapture", "-x", "-C", "-t", "jpg")
	if err == nil && !m.allowed {
		m.allowed = !blocked()
	}
	if err != nil || !m.allowed {
		return picture{}, errors.New("macOS did not allow a picture of the screen. Allow Screen Recording for this terminal app " +
			"in System Settings > Privacy & Security, then start the helper again.")
	}
	return p, nil
}

// blocked tells whether Screen Recording is off. The picture can still arrive then, but without any windows in it.
func blocked() bool {
	out, _ := exec.Command("osascript", "-l", "JavaScript", "-e", `ObjC.import("CoreGraphics");
		ObjC.bindFunction("CGPreflightScreenCaptureAccess", ["bool", []]);
		$.CGPreflightScreenCaptureAccess()`).Output()
	return strings.TrimSpace(string(out)) == "false"
}

// count gives screencapture more file names than needed; it fills one per display.
func (m *mac) count() int {
	files, err := toolFiles(8, ".jpg", "screencapture", "-x", "-t", "jpg")
	if err != nil {
		return 1
	}
	for _, f := range files {
		os.Remove(f)
	}
	return len(files)
}

func (m *mac) pace() time.Duration { return 500 * time.Millisecond }
