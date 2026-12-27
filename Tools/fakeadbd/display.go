package main

import (
	"fmt"
	"log"
	"regexp"
	"time"
)

// Display 5 is another secondary display, for example DeX. The client must not use it.

var (
	putCommand    = regexp.MustCompile(`^echo ([0-9a-f]+) > /data/local/tmp/scrcpypad-display && settings put global overlay_display_devices (\d+x\d+/\d+)$`)
	removeCommand = regexp.MustCompile(`^trap '' HUP; cat .* = ([0-9a-f]+) \]; then settings delete global overlay_display_devices `)
)

func (d *device) setOverlay(value string) {
	d.overlay = value
	if value != "" {
		d.overlayID = max(d.overlayID, 6) + 1
	}
	log.Printf("overlay %q", value)
}

func (d *device) displayCommand(command string, emit func(byte, []byte) error) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	done := func(output string) bool {
		emit(1, []byte(output))
		emit(3, []byte{0})
		return true
	}
	if match := putCommand.FindStringSubmatch(command); match != nil {
		d.owner = match[1]
		d.setOverlay(match[2])
		return done("")
	}
	switch {
	case removeCommand.MatchString(command):
		return done("")
	case command == "settings get global overlay_display_devices":
		if d.overlay == "" {
			return done("null\n")
		}
		return done(d.overlay + "\n")
	case command == "settings delete global overlay_display_devices":
		d.setOverlay("")
		return done("Deleted 1 rows\n")
	case command == "control-log": // For tests: all control data.
		return done(fmt.Sprintf("%x", d.control))
	case command == "leave-overlay": // For tests: a display from an earlier session.
		d.setOverlay("800x600/160")
		return done("")
	}
	return false
}

// runRemover waits for the end of the input, then does the command.
func (d *device) runRemover(command string, read func() ([]byte, error)) {
	match := removeCommand.FindStringSubmatch(command)
	if match == nil {
		log.Printf("unexpected remover %q", command)
		return
	}
	for {
		if b, err := read(); err != nil || len(b) == 5 && b[0] == 4 {
			break
		}
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.owner == match[1] {
		d.owner = ""
		d.setOverlay("")
	}
}

func (d *device) displayList() string {
	time.Sleep(50 * time.Millisecond)
	d.mu.Lock()
	defer d.mu.Unlock()
	list := "List of displays:\n    --display-id=0    (1080x2340)\n    --display-id=5    (1920x1080)"
	if d.overlay != "" {
		list += fmt.Sprintf("\n    --display-id=%d    (%s)", d.overlayID, d.overlay)
	}
	return list
}
