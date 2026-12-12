package daemon

import (
	"bytes"
	"path/filepath"
	"testing"

	"kremote/internal/g9n9n"
)

func TestMappedRecordingActionOpensMicOnDaemon(t *testing.T) {
	root := t.TempDir()
	cfg := DefaultConfig(root)
	cfg.KeyMap["power:click"] = "KRemoteToggleMicrophone"
	d := NewDaemon("test", filepath.Join(root, "config.json"), cfg)
	if err := d.TriggerMappedAction(g9n9n.BtnPower, g9n9n.GestureClick); err == nil {
		t.Fatal("disconnected remote accepted a recording action")
	}
	var command []byte
	session := g9n9n.NewATVVSession(func(b []byte) error {
		command = bytes.Clone(b)
		return nil
	}, t.Logf)
	defer session.Shutdown()
	session.Jieli011B = false
	session.HandleControl([]byte{11, 1, 0, 2, 3, 0, 247})
	d.activeATVV, d.voiceReady = session, true
	if err := d.TriggerMappedAction(g9n9n.BtnPower, g9n9n.GestureClick); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(command, []byte{12, 0}) {
		t.Fatalf("mapped key did not open the host mic: %x", command)
	}

	// Compatible 0x011B clone must reject mapped single-tap mic
	session.Shutdown()
	compatSess := g9n9n.NewATVVSession(func(b []byte) error { return nil }, t.Logf)
	defer compatSess.Shutdown()
	compatSess.Jieli011B = true
	compatSess.CompatHoldOnly = true
	compatSess.HandleControl([]byte{11, 1, 0, 2, 3, 0, 247})
	d.activeATVV = compatSess
	if err := d.TriggerMappedAction(g9n9n.BtnPower, g9n9n.GestureClick); err == nil {
		t.Fatal("compatible 0x011B remote should reject single-tap mapped microphone")
	}
}
