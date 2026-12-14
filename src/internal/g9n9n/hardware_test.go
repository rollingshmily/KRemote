package g9n9n

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

func TestClassifyRemoteHardwareVariants(t *testing.T) {
	// 1. Genuine Google G9N9N A0 / FW 26.2
	orig := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A0", "26.2", "PVT/MP", "Google Inc.", true)
	if orig.Tier != RemoteTierOriginal || !orig.HandsFreeSupported || orig.CompatHoldOnly || orig.IsJieli011B {
		t.Fatalf("unexpected profile for genuine 0x0110 26.2: %+v", orig)
	}
	if !strings.Contains(orig.Badge, "原装") || orig.PnPID != "18D1:9450" || orig.HIDVersion != "0x0110" {
		t.Fatalf("unexpected badge/ids for genuine 0x0110: %+v", orig)
	}

	// 2. Genuine Google G9N9N A3 / FW 26.5 (~15s hold cap, hands-free supported)
	a3 := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A3", "26.5", "CR PVT/MP", "Google Inc.", true)
	if a3.Tier != RemoteTierOriginal15s || !a3.HandsFreeSupported || a3.CompatHoldOnly {
		t.Fatalf("unexpected profile for genuine A3/26.5: %+v", a3)
	}

	// 3. Zhuhai Jieli 0x011B clone (hid_mouse / FW 0.0.1)
	jieli := ClassifyRemoteHardware(0x18D1, 0x9450, 0x011B, true, "hid_mouse", "0.0.1", "CR PVT/MP0.0.1", "zhuhai_jieli", true)
	if jieli.Tier != RemoteTierCompatHoldOnly || jieli.HandsFreeSupported || !jieli.CompatHoldOnly || !jieli.IsJieli011B {
		t.Fatalf("expected Jieli 0x011B to be hold-only compat: %+v", jieli)
	}
	if !strings.Contains(jieli.Badge, "兼容款") || !strings.Contains(jieli.Summary, "按住") {
		t.Fatalf("expected clear compat badge & hold-only summary: %+v", jieli)
	}

	// 4. Telink ZTKA-IR57 V3.4.2.1 (8kHz compat, hold-only) vs GY3LE 26.5 (no voice)
	ztka := ClassifyRemoteHardware(0x18D1, 0x9451, 0x0105, true, "ZTKA-IR57", "V3.4.2.1", "PVT", "", true)
	if ztka.Tier != RemoteTierCompatHoldOnly || ztka.HandsFreeSupported || !ztka.CompatHoldOnly {
		t.Fatalf("expected ZTKA-IR57 V3.4.2.1 to be hold-only compat: %+v", ztka)
	}
	gy3le := ClassifyRemoteHardware(0x18D1, 0x9451, 0x0105, true, "ZTKA-IR57", "26.5", "PVT", "Google Inc.", true)
	if gy3le.Tier != RemoteTierNoVoice || gy3le.HandsFreeSupported {
		t.Fatalf("expected ZTKA-IR57 26.5 GY3LE to be no_voice: %+v", gy3le)
	}
}

func TestJieli011BDisablesSingleTapHandsFreeAndPromptsHold(t *testing.T) {
	var cmds [][]byte
	s := NewATVVSession(func(b []byte) error {
		cmds = append(cmds, bytes.Clone(b))
		return nil
	}, t.Logf)
	defer s.Shutdown()
	s.Jieli011B = true
	s.CompatHoldOnly = true
	s.Mode = VoiceModeSmartToggle // even if user left SmartToggle selected!
	s.MinDuration = 300 * time.Millisecond
	s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xF7})

	var gotErr string
	s.OnVoiceError = func(reason string) { gotErr = reason }
	s.OnVoiceResult = func([]byte, time.Duration, bool) {
		t.Fatal("0-sample short tap on 0x011B must not emit voice result")
	}

	// Simulate 0x011B short tap: remote sends AUDIO_START (sid=1), 0 packets, then AUDIO_STOP after 1.3s
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x01})
	s.mu.Lock()
	s.searchPressedAt = time.Now().Add(-1300 * time.Millisecond)
	s.mu.Unlock()
	s.HandleControl([]byte{0x00})

	if len(cmds) != 0 {
		t.Fatalf("0x011B short tap must NOT issue hands-free MIC_OPEN, got commands: %x", cmds)
	}
	if !strings.Contains(gotErr, "按住语音键") {
		t.Fatalf("expected hold-to-talk guidance on 0x011B short tap, got %q", gotErr)
	}
}

func TestOriginal0110HandsFreePlaybackFallsBackToCapture0C01(t *testing.T) {
	cmds := make(chan []byte, 8)
	s := NewATVVSession(func(b []byte) error {
		cmds <- bytes.Clone(b)
		return nil
	}, t.Logf)
	defer s.Shutdown()
	s.Jieli011B = false
	s.CompatHoldOnly = false
	s.Mode = VoiceModeSmartToggle
	s.MinDuration = 20 * time.Millisecond
	// Genuine A3/26.5 advertises ATVV v1.0 with Interaction=0x03 (bit 1 Capture supported)
	s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xF0})

	// Short tap skipping 0x08 (like A3/26.0 & A3/26.5): 04 03 02 01 -> 00 02
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x01})
	s.HandleControl([]byte{0x00, 0x02})

	// First attempt must be standard Playback 0C 00
	wantMicCommand(t, cmds, 0x0C, 0x00)
	// Simulate remote rejecting 0C 00 (or timing out) -> session must automatically retry Capture 0C 01!
	s.HandleControl([]byte{0x0C, 0x01})
	wantMicCommand(t, cmds, 0x0C, 0x01)
}

func TestJieliLiveAndFileCapture(t *testing.T) {
	for _, live := range []bool{true, false} {
		s := NewATVVSession(nil, nil)
		s.Jieli011B, s.CompatHoldOnly = true, true
		s.MinDuration = 350 * time.Millisecond
		received, completed := 0, false
		s.BeginCapture = func(rate int) *VoiceCapture {
			capture := &VoiceCapture{}
			if live {
				capture.Push = func(p []int16) { received += len(p) }
			}
			capture.Complete = func(wav []byte, dur time.Duration, _ bool) {
				completed = true
				if dur != 120*time.Second {
					t.Fatal(dur)
				}
				if live {
					if received != 120*rate || wav != nil {
						t.Fatal("missing samples or redundant WAV")
					}
				} else if len(wav) != 44+120*rate*2 || string(wav[:4]) != "RIFF" {
					t.Fatalf("invalid file length %d", len(wav))
				}
			}
			return capture
		}
		s.streaming = true
		chunk := make([]int16, 320)
		for i := 0; i < 6000; i++ {
			s.addSamplesLocked(chunk)
			if live && i >= 17 && cap(s.pcmBuf) != 0 {
				t.Fatal("live PCM retained")
			}
		}
		s.finishStream("test")
		if !completed || s.sampleCount != 0 || s.pcmBuf != nil {
			t.Fatal("unfinished recording")
		}
	}
}
