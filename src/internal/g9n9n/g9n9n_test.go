package g9n9n

import (
	"encoding/binary"
	"sync"
	"testing"
	"time"
)

func TestHIDParserAllBatches(t *testing.T) {
	// 1) G9N9N 0x0110 / 26.2 (2-byte payload) and 26.7 (1-byte short payload)
	p := NewHIDParser(IndexedConsumerDescriptor)
	if !p.indexedLayout {
		t.Fatalf("expected IndexedConsumerLayout to be detected")
	}

	// Index 4 in indexedConsumerUsages is 0x0043 -> BtnDown
	evs, ok := p.ParseReport(1, []byte{0x04}) // 26.7 1-byte short report
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnDown, Pressed: true}) {
		t.Fatalf("unexpected 1-byte short report events: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = p.ParseReport(1, []byte{0x00}) // release
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnDown, Pressed: false}) {
		t.Fatalf("unexpected release events: ok=%v evs=%+v", ok, evs)
	}

	// 2-byte combo press (OK=index 7, Back=index 11)
	evs, ok = p.ParseReport(1, []byte{0x07, 0x0B})
	if !ok || len(evs) != 2 {
		t.Fatalf("unexpected 2-byte combo press: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = p.ParseReport(1, []byte{0x00, 0x00})
	if !ok || len(evs) != 2 {
		t.Fatalf("unexpected 2-byte combo release: ok=%v evs=%+v", ok, evs)
	}

	// 2) G9N9N 0x011B (Jieli hid_mouse FW 0.0.1 compatible):
	//    Must decode 2-byte LE Consumer Usages regardless of whether characteristic ReportRef reported ID 0, 1, 2, or 3,
	//    AND decode compliant 3-byte [lo, hi, 0x00] and ReportId-prefixed [0x02, lo, hi] / [0x02, lo, hi, 0x00]!
	pJieli := NewHIDParser(nil)
	pJieli.SetDeviceIdentity("hid_mouse", HIDVersionJieliCompat)

	for _, rid := range []uint8{0, 1, 2, 3} {
		evs, ok = pJieli.ParseReport(rid, []byte{0x42, 0x00}) // 0x0042 = BtnUp
		if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnUp, Pressed: true}) {
			t.Fatalf("Jieli 0x011B 2-byte failed on rid=%d: ok=%v evs=%+v", rid, ok, evs)
		}
		evs, ok = pJieli.ParseReport(rid, []byte{0x00, 0x00})
		if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnUp, Pressed: false}) {
			t.Fatalf("Jieli 0x011B 2-byte release failed on rid=%d: ok=%v evs=%+v", rid, ok, evs)
		}
	}

	for _, usage := range []uint16{0x019E, 0x0030, 0x0032, 0x0034} {
		for _, down := range []bool{true, false} {
			var report [2]byte
			if down {
				binary.LittleEndian.PutUint16(report[:], usage)
			}
			events, ok := pJieli.ParseReport(2, report[:])
			if !ok || len(events) != 1 || events[0] != (ButtonEvent{Button: BtnPower, Pressed: down}) {
				t.Fatalf("power usage %#x down=%v: %v", usage, down, events)
			}
		}
	}

	// 0x011B Back (0x0224 = 24 02) & 3-byte compliant payload [43, 00, 00] -> BtnDown
	evs, ok = pJieli.ParseReport(1, []byte{0x24, 0x02})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnBack, Pressed: true}) {
		t.Fatalf("Jieli 0x011B Back 2402 failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = pJieli.ParseReport(1, []byte{0x43, 0x00, 0x00})
	if !ok || len(evs) != 2 { // release Back + press Down
		t.Fatalf("Jieli 0x011B 3-byte [43,00,00] failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = pJieli.ParseReport(1, []byte{0x00, 0x00, 0x00})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnDown, Pressed: false}) {
		t.Fatalf("Jieli 0x011B 3-byte release failed: ok=%v evs=%+v", ok, evs)
	}

	// 0x011B TV Input / Source usages (0x0089, 0x01BB, 0x0087), Keyboard8Byte [0,0,0x3A,0..], and Report2 NumericPad [0,0,1]
	for _, u := range []uint16{0x0089, 0x01BB, 0x0087, 0x022A} {
		var buf [2]byte
		binary.LittleEndian.PutUint16(buf[:], u)
		evs, ok = pJieli.ParseReport(2, buf[:])
		if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnInput, Pressed: true}) {
			t.Fatalf("Input usage 0x%04X failed: ok=%v evs=%+v", u, ok, evs)
		}
		_, _ = pJieli.ParseReport(2, []byte{0x00, 0x00})
	}
	evs, ok = pJieli.ParseReport(1, []byte{0x00, 0x00, 0x3A, 0, 0, 0, 0, 0})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnInput, Pressed: true}) {
		t.Fatalf("Keyboard8Byte F1->BtnInput failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = pJieli.ParseReport(1, []byte{0, 0, 0, 0, 0, 0, 0, 0})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnInput, Pressed: false}) {
		t.Fatalf("Keyboard8Byte release failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = pJieli.ParseReport(2, []byte{0x00, 0x00, 0x01})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnInput, Pressed: true}) {
		t.Fatalf("ConsumerPad3Byte -> BtnInput failed: ok=%v evs=%+v", ok, evs)
	}
	_, _ = pJieli.ParseReport(2, []byte{0x00, 0x00, 0x00})

	// 3) 8-byte indexed batch (0x0029): [0x07, 0, 0, 0, 0, 0, 0, 0] -> BtnOK
	p8 := NewHIDParser(nil)
	evs, ok = p8.ParseReport(0, []byte{0x07, 0, 0, 0, 0, 0, 0, 0})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnOK, Pressed: true}) {
		t.Fatalf("Indexed8Byte press failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = p8.ParseReport(0, []byte{0, 0, 0, 0, 0, 0, 0, 0})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnOK, Pressed: false}) {
		t.Fatalf("Indexed8Byte release failed: ok=%v evs=%+v", ok, evs)
	}

	// 4) ZTKA-IR57 Telink compact compatible remote
	pZtka := NewHIDParser(nil)
	pZtka.SetDeviceIdentity("ZTKA-IR57", 0x0110)
	evs, ok = pZtka.ParseReport(2, []byte{0x02, 0x00}) // 0x0002 = BtnDown on ZTKA
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnDown, Pressed: true}) {
		t.Fatalf("ZTKA compact press failed: ok=%v evs=%+v", ok, evs)
	}
	evs, ok = pZtka.ParseReport(2, []byte{0x00, 0x00})
	if !ok || len(evs) != 1 || evs[0] != (ButtonEvent{Button: BtnDown, Pressed: false}) {
		t.Fatalf("ZTKA compact release failed: ok=%v evs=%+v", ok, evs)
	}
}

func TestATVV0x011BDelayedShortTapHandsFreeReopen(t *testing.T) {
	var mu sync.Mutex
	var cmds [][]byte
	done := make(chan []byte, 1)

	sess := NewATVVSession(func(b []byte) error {
		mu.Lock()
		cmds = append(cmds, append([]byte(nil), b...))
		mu.Unlock()
		return nil
	}, t.Logf)
	sess.Mode = VoiceModeSmartToggle
	sess.MinDuration = 20 * time.Millisecond
	sess.KeepalivePeriod = 0
	sess.StallTimeout = 0
	sess.OnVoiceResult = func(wav []byte, _ time.Duration, _ bool) {
		done <- wav
	}

	// 0x011B reports frameSize=247 in CAPS_RESP
	sess.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xF7})
	caps, ok := sess.Capabilities()
	if !ok || caps.FrameSize != 247 {
		t.Fatalf("expected frameSize=247, got %+v", caps)
	}

	// User taps voice button -> START_SEARCH (0x08) -> MIC_OPEN #1 -> AUDIO_START -> 0 audio packets -> AUDIO_STOP
	sess.HandleControl([]byte{0x08})
	sess.HandleControl([]byte{0x04, 0x01, 0x02, 0x21})
	// Simulate 0x011B delayed zero-audio short tap (1.28s elapsed, 0 samples)
	sess.mu.Lock()
	sess.searchPressedAt = time.Now().Add(-1280 * time.Millisecond)
	sess.mu.Unlock()
	sess.HandleControl([]byte{0x00}) // remote stops initial tap -> host must auto-reopen MIC_OPEN #2 after 120ms settle delay!

	deadline := time.Now().Add(400 * time.Millisecond)
	for {
		mu.Lock()
		n := len(cmds)
		mu.Unlock()
		if n >= 2 || time.Now().After(deadline) {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	mu.Lock()
	if len(cmds) != 2 || cmds[0][0] != 0x0C || cmds[1][0] != 0x0C {
		t.Fatalf("expected 2 MIC_OPEN commands (initial + hands-free reopen), got %x", cmds)
	}
	mu.Unlock()

	// Remote starts hands-free stream (session 0x22) and sends 247-byte ADPCM frame (~30.8ms > 20ms min)
	sess.HandleControl([]byte{0x04, 0x00, 0x02, 0x22})
	frame := make([]byte, 247)
	for i := range frame {
		frame[i] = 0x24
	}
	sess.HandleAudio(frame)

	// User taps voice button again to finish hands-free
	sess.HandleControl([]byte{0x08})
	select {
	case wav := <-done:
		if len(wav) <= 44 {
			t.Fatalf("expected valid WAV from hands-free session, got %d bytes", len(wav))
		}
	case <-time.After(time.Second):
		t.Fatalf("timed out waiting for hands-free WAV")
	}
}

func TestGestureRecognizer(t *testing.T) {
	var mu sync.Mutex
	var got []string
	rec := func(btn Button, g Gesture) {
		mu.Lock()
		got = append(got, string(btn)+":"+string(g))
		mu.Unlock()
	}

	gr := NewGestureRecognizer(func(btn Button, g Gesture) bool {
		if btn == BtnDown {
			return g == GestureClick // zero-latency page turn
		}
		if btn == BtnOK {
			return true // click + double + long
		}
		return false
	}, rec)
	gr.LongThreshold = 60 * time.Millisecond
	gr.DoubleWindow = 50 * time.Millisecond
	defer gr.Reset()

	// Zero-latency click fires immediately on press without waiting for release
	gr.Handle(ButtonEvent{Button: BtnDown, Pressed: true})
	mu.Lock()
	if len(got) != 1 || got[0] != "down:click" {
		t.Fatalf("expected immediate down:click on press, got %v", got)
	}
	got = nil
	mu.Unlock()
	gr.Handle(ButtonEvent{Button: BtnDown, Pressed: false})

	// Double click on BtnOK
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: true})
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: false})
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: true})
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: false})
	mu.Lock()
	if len(got) != 1 || got[0] != "ok:double" {
		t.Fatalf("expected ok:double, got %v", got)
	}
	got = nil
	mu.Unlock()

	// Long press on BtnOK
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: true})
	time.Sleep(90 * time.Millisecond)
	gr.Handle(ButtonEvent{Button: BtnOK, Pressed: false})
	mu.Lock()
	if len(got) != 1 || got[0] != "ok:long" {
		t.Fatalf("expected ok:long, got %v", got)
	}
	mu.Unlock()
}

func TestATVVSessionAndADPCMToWAV(t *testing.T) {
	var cmds [][]byte
	var mu sync.Mutex
	var wavOut []byte
	done := make(chan struct{}, 1)
	started := false

	sess := NewATVVSession(func(b []byte) error {
		mu.Lock()
		cmds = append(cmds, append([]byte(nil), b...))
		mu.Unlock()
		return nil
	}, t.Logf)
	sess.MinDuration = 10 * time.Millisecond
	sess.KeepalivePeriod = 0
	sess.StallTimeout = 0
	sess.OnVoiceStart = func(_ bool) {
		started = true
	}
	sess.OnVoiceResult = func(wav []byte, dur time.Duration, _ bool) {
		wavOut = wav
		select {
		case done <- struct{}{}:
		default:
		}
	}

	// Simulate CAPS_RESP: version 0x0100, codecs=0x02 (16kHz), interaction=0x03, frameSize=20
	sess.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x14})
	caps, ok := sess.Capabilities()
	if !ok || caps.SampleRate != 16000 || caps.FrameSize != 20 {
		t.Fatalf("unexpected caps: ok=%v %+v", ok, caps)
	}

	// Remote sends START_SEARCH (0x08) -> host sends MIC_OPEN (0x0C 0x00)
	sess.HandleControl([]byte{0x08})
	mu.Lock()
	if len(cmds) != 1 || cmds[0][0] != 0x0C {
		t.Fatalf("expected MIC_OPEN, got %x", cmds)
	}
	mu.Unlock()

	// Remote sends AUDIO_START (0x04) with sessionID=7
	sess.HandleControl([]byte{0x04, 0x01, 0x02, 0x07})
	if !started {
		t.Fatalf("expected OnVoiceStart to fire")
	}

	// Stream 200 bytes of ADPCM (400 samples @ 16kHz = 25ms > 10ms min)
	audioChunk := make([]byte, 200)
	for i := range audioChunk {
		audioChunk[i] = 0x17
	}
	sess.HandleAudio(audioChunk)

	// Send AUDIO_SYNC (0x0A) and another chunk
	sess.HandleControl([]byte{0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x05})
	sess.HandleAudio(audioChunk[:40])

	// Second press in SmartToggle sends MIC_CLOSE (0x0D 0x07) and produces WAV
	sess.HandleControl([]byte{0x08})
	<-done

	if len(wavOut) <= 44 || string(wavOut[0:4]) != "RIFF" || string(wavOut[8:12]) != "WAVE" {
		t.Fatalf("invalid WAV output length=%d", len(wavOut))
	}
	sampleRate := binary.LittleEndian.Uint32(wavOut[24:28])
	if sampleRate != 16000 {
		t.Fatalf("unexpected WAV sampleRate: %d", sampleRate)
	}
	dataSize := binary.LittleEndian.Uint32(wavOut[40:44])
	if int(dataSize) != 480*2 || len(wavOut) != 44+int(dataSize) {
		t.Fatalf("unexpected WAV dataSize=%d total=%d", dataSize, len(wavOut))
	}
}

func TestATVVCloseBeforeAudioStartDoesNotStick(t *testing.T) {
	var cmds [][]byte
	var mu sync.Mutex
	done := make(chan []byte, 2)

	sess := NewATVVSession(func(b []byte) error {
		mu.Lock()
		cmds = append(cmds, append([]byte(nil), b...))
		mu.Unlock()
		return nil
	}, t.Logf)
	sess.MinDuration = 10 * time.Millisecond
	sess.KeepalivePeriod = 0
	sess.StallTimeout = 0
	sess.Mode = VoiceModeHold
	sess.OnVoiceResult = func(wav []byte, _ time.Duration, _ bool) {
		done <- wav
	}

	sess.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x14})

	// Hold key press -> START_SEARCH -> release BEFORE AUDIO_START arrives
	sess.NotifyVoiceKeyEdge(true)
	sess.HandleControl([]byte{0x08})
	sess.HoldThreshold = 0
	sess.NotifyVoiceKeyEdge(false)

	// Late AUDIO_START (0x04) from first session should be closed cleanly and clear cancelUntil
	sess.HandleControl([]byte{0x04, 0x01, 0x02, 0x05})
	mu.Lock()
	if len(cmds) < 3 || cmds[len(cmds)-1][0] != 0x0D {
		t.Fatalf("expected MIC_CLOSE after late AUDIO_START, got %x", cmds)
	}
	mu.Unlock()

	// Next session starting directly with 0x04 (without 0x08) must NOT stay stuck closing
	sess.HandleControl([]byte{0x04, 0x01, 0x02, 0x06})
	audioChunk := make([]byte, 200)
	for i := range audioChunk {
		audioChunk[i] = 0x24
	}
	sess.HandleAudio(audioChunk)
	sess.HandleControl([]byte{0x00})

	select {
	case wav := <-done:
		if len(wav) <= 44 {
			t.Fatalf("expected valid WAV from subsequent session, got %d bytes", len(wav))
		}
	case <-time.After(time.Second):
		t.Fatalf("timed out waiting for subsequent session WAV")
	}
}

func TestJieli011BConsecutiveHoldsAfterShortTapRejection(t *testing.T) {
	var commands []byte
	s := NewATVVSession(func(b []byte) error {
		commands = append(commands, b[0])
		return nil
	}, t.Logf)
	defer s.Shutdown()
	s.Jieli011B = true
	s.CompatHoldOnly = true
	s.Mode = VoiceModeSmartToggle
	s.MinDuration = 10 * time.Millisecond

	var starts, preparing, errors int
	results := make(chan time.Duration, 3)
	s.OnVoicePreparing = func() { preparing++ }
	s.OnVoiceStart = func(_ bool) { starts++ }
	s.OnVoiceError = func(string) { errors++ }
	s.OnVoiceResult = func(_ []byte, dur time.Duration, handsFree bool) {
		if handsFree {
			t.Fatal("0x011B must never emit a hands-free result")
		}
		results <- dur
	}

	// 1. Short tap with 0 audio packets -> rejected without host MIC_OPEN
	s.HandleControl([]byte{4, 3, 2, 1})
	if preparing != 1 || starts != 0 {
		t.Fatal("reported listening before audio")
	}
	s.searchPressedAt = time.Now().Add(-1305 * time.Millisecond)
	s.HandleControl([]byte{0})
	if len(commands) != 0 || errors != 1 {
		t.Fatalf("expected 0 host commands and 1 hold-guidance error, got cmds=%v errors=%d", commands, errors)
	}

	// 2. Two consecutive physical holds succeed cleanly
	for sid := byte(2); sid <= 3; sid++ {
		s.HandleControl([]byte{4, 3, 2, sid})
		s.HandleAudio(make([]byte, 320)) // 640 samples = 40ms @ 16kHz
		s.HandleControl([]byte{0})
		select {
		case dur := <-results:
			if dur != 40*time.Millisecond {
				t.Fatalf("unexpected hold duration %v", dur)
			}
		case <-time.After(time.Second):
			t.Fatal("missing hold result")
		}
	}
	if starts != 2 || len(commands) != 0 {
		t.Fatalf("expected 2 hold starts and 0 host commands, got starts=%d cmds=%v", starts, commands)
	}
}

func TestOriginal0110HandsFreeOpenAndCaptureFallback(t *testing.T) {
	for _, path := range []string{"playback", "rejected_to_capture", "ignored_to_capture", "ack_without_audio", "cancelled"} {
		t.Run(path, func(t *testing.T) {
			commands := make(chan []byte, 8)
			s := NewATVVSession(func(b []byte) error {
				commands <- append([]byte(nil), b...)
				return nil
			}, t.Logf)
			defer s.Shutdown()
			s.Jieli011B = false
			s.CompatHoldOnly = false
			s.Mode = VoiceModeSmartToggle
			s.MinDuration = time.Millisecond
			s.StallTimeout = 0
			if path == "ack_without_audio" {
				s.StallTimeout = 50 * time.Millisecond
			}
			readOpen := func(mode byte) {
				t.Helper()
				select {
				case cmd := <-commands:
					if len(cmd) != 2 || cmd[0] != 0x0C || cmd[1] != mode {
						t.Fatalf("want MIC_OPEN mode %d, got %x", mode, cmd)
					}
				case <-time.After(2200 * time.Millisecond):
					t.Fatal("missing MIC_OPEN")
				}
			}
			var received time.Duration
			s.OnVoiceResult = func(_ []byte, d time.Duration, handsFree bool) {
				if !handsFree || received != 0 {
					t.Fatal("wrong or duplicate recording")
				}
				received = d
			}
			s.HandleControl([]byte{11, 1, 0, 2, 3, 0, 240})
			s.HandleControl([]byte{4, 3, 2, 1})
			s.HandleControl([]byte{0})
			readOpen(0) // genuine 0x0110 always tries standard Playback 0C 00 first

			switch path {
			case "cancelled":
				s.CloseMicrophone("test_cancel")
				<-commands // MIC_CLOSE
				s.HandleControl([]byte{12})
				if len(commands) != 0 {
					t.Fatal("cancelled open retried")
				}
				return
			case "rejected_to_capture":
				s.HandleControl([]byte{12})
				readOpen(1)
			case "ignored_to_capture":
				readOpen(1)
			case "ack_without_audio":
				s.HandleControl([]byte{4, 0, 2, 0})
				readOpen(1)
			}
			s.HandleControl([]byte{4, 1, 2, 0})
			s.HandleAudio(make([]byte, 240))
			s.HandleControl([]byte{8}) // second press stops hands-free on 0x0110
			if received != 30*time.Millisecond {
				t.Fatalf("got %s of hands-free audio, want 30ms", received)
			}
		})
	}
}

func TestOriginalFW262CompanionStartSearchAndToggleMode(t *testing.T) {
	for _, mode := range []VoiceMode{VoiceModeSmartToggle, VoiceModeToggle} {
		t.Run(string(mode), func(t *testing.T) {
			commands := make(chan []byte, 8)
			s := NewATVVSession(func(b []byte) error {
				commands <- append([]byte(nil), b...)
				return nil
			}, t.Logf)
			defer s.Shutdown()
			s.Mode = mode
			s.MinDuration = 10 * time.Millisecond
			s.ReopenSettleDelay = 10 * time.Millisecond
			s.KeepalivePeriod = 0
			s.StallTimeout = 0

			var gotErr string
			s.OnVoiceError = func(reason string) { gotErr = reason }
			done := make(chan time.Duration, 1)
			s.OnVoiceResult = func(_ []byte, d time.Duration, handsFree bool) {
				if !handsFree {
					t.Errorf("expected handsFree=true")
				}
				done <- d
			}

			s.HandleControl([]byte{0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0xA0})
			// Genuine A0 / FW 26.2 sends AUDIO_START (0x04, interaction=0x03) first,
			// followed shortly by companion START_SEARCH (0x08) for the same press.
			s.HandleControl([]byte{0x04, 0x03, 0x02, 0x10})
			s.HandleControl([]byte{0x08})
			if len(commands) != 0 {
				t.Fatalf("companion 0x08 must not trigger MIC_CLOSE, got %x", <-commands)
			}
			if gotErr != "" {
				t.Fatalf("unexpected voice error on companion 0x08: %s", gotErr)
			}

			// Short tap release emits AUDIO_STOP -> must reopen hands-free via MIC_OPEN 0C 00
			s.HandleControl([]byte{0x00, 0x02})
			select {
			case cmd := <-commands:
				if len(cmd) != 2 || cmd[0] != 0x0C || cmd[1] != 0x00 {
					t.Fatalf("expected MIC_OPEN 0C 00, got %x", cmd)
				}
			case <-time.After(500 * time.Millisecond):
				t.Fatal("timed out waiting for hands-free MIC_OPEN")
			}

			// Remote opens host stream and streams audio; second press (0x08) closes cleanly
			s.HandleControl([]byte{0x04, 0x00, 0x02, 0x00})
			s.HandleAudio(make([]byte, 160))
			s.HandleControl([]byte{0x08})
			select {
			case dur := <-done:
				if dur != 20*time.Millisecond {
					t.Fatalf("got %v, want 20ms", dur)
				}
			case <-time.After(time.Second):
				t.Fatal("timed out waiting for hands-free result")
			}
		})
	}
}
