package g9n9n

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

func TestClassifyRemoteHardwareVariants(t *testing.T) {
	// 1. Genuine Google G9N9N A0 / FW 26.2
	orig := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A0", "26.2", "26.2", "PVT/MP", "Google Inc.", true)
	if orig.Tier != RemoteTierOriginal || !orig.HandsFreeSupported || orig.CompatHoldOnly || orig.IsJieli011B {
		t.Fatalf("unexpected profile for genuine 0x0110 26.2: %+v", orig)
	}
	if !strings.Contains(orig.Badge, "原装") || orig.PnPID != "18D1:9450" || orig.HIDVersion != "0x0110" {
		t.Fatalf("unexpected badge/ids for genuine 0x0110: %+v", orig)
	}

	// 2. Genuine Google G9N9N A3 / FW 26.5 (~15s hold cap, hands-free supported via 0C 01)
	a3 := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A3", "26.5", "26.5-GLOBAL", "CR PVT/MP", "Google Inc.", true)
	if a3.Tier != RemoteTierOriginal15s || !a3.HandsFreeSupported || a3.CompatHoldOnly {
		t.Fatalf("unexpected profile for genuine A3/26.5: %+v", a3)
	}

	// 2b. Genuine Google G9N9N A0 / FW 26.6 / SW 26.6-GLOBAL (hands-free supported, audio frame-drop advisory)
	a0_266 := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A0", "26.6", "26.6-GLOBAL", "PVT/MP", "Google Inc.", true)
	if a0_266.Tier != RemoteTierOriginal266 || !a0_266.HandsFreeSupported || a0_266.CompatHoldOnly {
		t.Fatalf("unexpected profile for genuine A0/26.6-GLOBAL: %+v", a0_266)
	}

	// 2c. Genuine Google G9N9N A0 / FW 26.7 / SW 26.7-GLOBAL (rejects all host MIC_OPEN -> hold-only)
	//     vs A0 / FW 26.7 / SW 26.7-JP (verified working full original)
	a0_267g := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A0", "26.7", "26.7-GLOBAL", "PVT/MP", "Google Inc.", true)
	if a0_267g.Tier != RemoteTierOriginalHoldOnly || a0_267g.HandsFreeSupported || !a0_267g.CompatHoldOnly || a0_267g.IsJieli011B {
		t.Fatalf("expected A0/26.7-GLOBAL to be original_hold_only: %+v", a0_267g)
	}
	a0_267jp := ClassifyRemoteHardware(0x18D1, 0x9450, 0x0110, true, "A0", "26.7", "26.7-JP", "PVT/MP", "Google Inc.", true)
	if a0_267jp.Tier != RemoteTierOriginal || !a0_267jp.HandsFreeSupported || a0_267jp.CompatHoldOnly {
		t.Fatalf("expected A0/26.7-JP to remain full original: %+v", a0_267jp)
	}

	// 3. Zhuhai Jieli 0x011B clone (hid_mouse / FW 0.0.1)
	jieli := ClassifyRemoteHardware(0x18D1, 0x9450, 0x011B, true, "hid_mouse", "0.0.1", "0.0.1", "CR PVT/MP0.0.1", "zhuhai_jieli", true)
	if jieli.Tier != RemoteTierCompatHoldOnly || jieli.HandsFreeSupported || !jieli.CompatHoldOnly || !jieli.IsJieli011B {
		t.Fatalf("expected Jieli 0x011B to be hold-only compat: %+v", jieli)
	}
	if !strings.Contains(jieli.Badge, "兼容款") || !strings.Contains(jieli.Summary, "按住") {
		t.Fatalf("expected clear compat badge & hold-only summary: %+v", jieli)
	}

	// 4. Telink ZTKA-IR57 V3.4.2.1 (8kHz compat, hold-only) vs GY3LE 26.5 (no voice)
	ztka := ClassifyRemoteHardware(0x18D1, 0x9451, 0x0105, true, "ZTKA-IR57", "V3.4.2.1", "V1.04", "PVT", "", true)
	if ztka.Tier != RemoteTierCompatHoldOnly || ztka.HandsFreeSupported || !ztka.CompatHoldOnly {
		t.Fatalf("expected ZTKA-IR57 V3.4.2.1 to be hold-only compat: %+v", ztka)
	}
	gy3le := ClassifyRemoteHardware(0x18D1, 0x9451, 0x0105, true, "ZTKA-IR57", "26.5", "V1.02", "PVT", "Google Inc.", true)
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

func TestA3Firmware265CaptureFallbackStreamZeroAndPreference(t *testing.T) {
	cmds := make(chan []byte, 16)
	s := NewATVVSession(func(b []byte) error {
		cmds <- bytes.Clone(b)
		return nil
	}, t.Logf)
	defer s.Shutdown()
	s.Mode = VoiceModeSmartToggle
	s.MinDuration = 10 * time.Millisecond
	s.ReopenSettleDelay = 20 * time.Millisecond
	s.CaptureOpenFallbackDelay = 60 * time.Millisecond
	s.KeepalivePeriod = 45 * time.Millisecond
	s.StallTimeout = 0

	results := make(chan time.Duration, 2)
	s.OnVoiceResult = func(_ []byte, dur time.Duration, handsFree bool) {
		if !handsFree {
			t.Errorf("expected handsFree=true, got false")
		}
		results <- dur
	}

	// 10-byte CAPS_RESP observed on A3 / FW 26.5
	s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xF0, 0x01, 0x00, 0x1A})

	// 1) Short tap skipping 0x08: 04 03 02 37 -> 00 02
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x37})
	s.HandleControl([]byte{0x00, 0x02})

	// Playback 0C 00 goes unanswered -> falls back to Capture 0C 01
	wantMicCommand(t, cmds, 0x0C, 0x00)
	wantMicCommand(t, cmds, 0x0C, 0x01)

	// Delayed reason-0x03 answer (> old 250ms window, within 1.5s window) with non-zero SID 0x38
	time.Sleep(35 * time.Millisecond)
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x38})
	s.HandleAudio(make([]byte, 240)) // 30ms @ 16kHz

	// Keepalive on host-opened stream MUST address stream 0x00, not 0x38!
	wantMicCommand(t, cmds, 0x0E, 0x00)

	// Second physical press arrives as a new AUDIO_START (04 03 02 39) + trailing packet + release (00 02)
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x39})
	wantMicCommand(t, cmds, 0x0D, 0x00)
	wantMicCommand(t, cmds, 0x0D, 0x39)
	s.HandleAudio(make([]byte, 240)) // trailing packet from stop press must be ignored
	s.HandleControl([]byte{0x00, 0x02})

	select {
	case dur := <-results:
		if dur != 30*time.Millisecond {
			t.Fatalf("expected 30ms clip without trailing stop-press packets, got %v", dur)
		}
	case <-time.After(time.Second):
		t.Fatal("missing first hands-free result")
	}

	// 2) Subsequent short tap on the same connection must go straight to Capture 0C 01 without waiting for 0C 00 timeout!
	s.KeepalivePeriod = 0
	s.mu.Lock()
	s.waitPhysicalStart = false
	s.mu.Unlock()
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x3A})
	s.HandleControl([]byte{0x00, 0x02})
	wantMicCommand(t, cmds, 0x0C, 0x01)

	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x3B})
	s.HandleAudio(make([]byte, 240))
	s.CloseMicrophone("manual_stop")
	wantMicCommand(t, cmds, 0x0D, 0x00)

	select {
	case dur := <-results:
		if dur != 30*time.Millisecond {
			t.Fatalf("expected 30ms second hands-free clip, got %v", dur)
		}
	case <-time.After(time.Second):
		t.Fatal("missing second hands-free result")
	}
}

func TestShortTapSettleDelay120msAndCancelDuringWindow(t *testing.T) {
	cmds := make(chan []byte, 8)
	s := NewATVVSession(func(b []byte) error {
		cmds <- bytes.Clone(b)
		return nil
	}, t.Logf)
	defer s.Shutdown()
	if s.StallTimeout != 2000*time.Millisecond || s.ReopenSettleDelay != 120*time.Millisecond {
		t.Fatalf("unexpected defaults: stall=%v settle=%v", s.StallTimeout, s.ReopenSettleDelay)
	}
	cancelled := 0
	s.OnVoiceCancelled = func() { cancelled++ }
	s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xA0})

	// Short tap stops -> MIC_OPEN must remain deferred during 120ms settle window
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x0D})
	s.HandleControl([]byte{0x00, 0x02})
	select {
	case got := <-cmds:
		t.Fatalf("MIC_OPEN sent prematurely before 120ms settle window: %x", got)
	case <-time.After(45 * time.Millisecond):
	}

	// Second press 0x08 during settle window cancels deferred MIC_OPEN cleanly without transmitting
	s.HandleControl([]byte{0x08})
	if cancelled != 1 {
		t.Fatalf("expected OnVoiceCancelled during settle window, got %d", cancelled)
	}
	select {
	case got := <-cmds:
		t.Fatalf("cancelled settle timer still emitted command: %x", got)
	case <-time.After(120 * time.Millisecond):
	}
}

func TestFirmware267GlobalRuntimeRefusalSurfacesHoldGuidance(t *testing.T) {
	cmds := make(chan []byte, 8)
	s := NewATVVSession(func(b []byte) error {
		cmds <- bytes.Clone(b)
		return nil
	}, t.Logf)
	defer s.Shutdown()
	s.ReopenSettleDelay = 0
	var gotErr string
	s.OnVoiceError = func(reason string) { gotErr = reason }

	s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xA0})
	s.HandleControl([]byte{0x04, 0x03, 0x02, 0x01})
	s.HandleControl([]byte{0x00, 0x02})

	// A0 / 26.7-GLOBAL rejects both 0C 00 and 0C 01 with 0C 0F FF
	wantMicCommand(t, cmds, 0x0C, 0x00)
	s.HandleControl([]byte{0x0C, 0x0F, 0xFF})
	wantMicCommand(t, cmds, 0x0C, 0x01)
	s.HandleControl([]byte{0x0C, 0x0F, 0xFF})

	if !strings.Contains(gotErr, "拒绝免提开麦") {
		t.Fatalf("expected explicit firmware refusal guidance, got %q", gotErr)
	}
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
