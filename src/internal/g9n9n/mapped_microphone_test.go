package g9n9n

import (
	"bytes"
	"testing"
	"time"
)

func newMappedMic(t *testing.T) (*ATVVSession, chan []byte) {
	t.Helper()
	commands := make(chan []byte, 16)
	s := NewATVVSession(func(b []byte) error {
		commands <- append([]byte(nil), b...)
		return nil
	}, t.Logf)
	s.Jieli011B = false
	s.CompatHoldOnly = false
	s.Mode = VoiceModeHold // direct toggle is independent of the physical key preference on genuine remotes
	s.KeepalivePeriod = 0
	s.MinDuration = time.Millisecond
	s.HandleControl([]byte{11, 1, 0, 2, 3, 0, 247})
	t.Cleanup(s.Shutdown)
	return s, commands
}

func wantMicCommand(t *testing.T, cmds chan []byte, want ...byte) {
	t.Helper()
	select {
	case got := <-cmds:
		if !bytes.Equal(got, want) {
			t.Fatalf("command %x, want %x", got, want)
		}
	case <-time.After(time.Second):
		t.Fatalf("no command %x", want)
	}
}

func TestMappedMicTwoClipsAndPhysicalHold(t *testing.T) {
	s, cmds := newMappedMic(t)
	var starts, results []bool
	s.OnVoiceStart = func(h bool) { starts = append(starts, h) }
	s.OnVoiceResult = func(_ []byte, d time.Duration, h bool) {
		if d != 32*time.Millisecond {
			t.Fatal(d)
		}
		results = append(results, h)
	}
	for round := 0; round < 2; round++ {
		if err := s.ToggleMappedMicrophone(); err != nil {
			t.Fatal(err)
		}
		wantMicCommand(t, cmds, 12, 0)
		s.HandleControl([]byte{4, 1, 2, 0})
		if len(starts) != round {
			t.Fatal("listening before any packet")
		}
		s.HandleAudio(make([]byte, 128))
		if err := s.ToggleMappedMicrophone(); err != nil {
			t.Fatal(err)
		}
		wantMicCommand(t, cmds, 13, 0)
		s.HandleAudio(make([]byte, 128)) // final pre-STOP audio belongs to this stream
		s.HandleControl([]byte{0})
		s.HandleAudio(make([]byte, 128)) // post-STOP stale
		if len(starts) != round+1 || len(results) != round+1 || !starts[round] || !results[round] {
			t.Fatalf("lost or duplicated clip: %v %v", starts, results)
		}
	}
	s.HandleControl([]byte{4, 3, 2, 4})
	if err := s.ToggleMappedMicrophone(); err == nil {
		t.Fatal("stole a physical hold")
	}
	s.HandleAudio(make([]byte, 256))
	s.HandleControl([]byte{0, 2})
	if len(results) != 3 || results[2] || len(cmds) != 0 {
		t.Fatal("disrupted hold")
	}
}

func TestMappedMicCancelDuringOpen(t *testing.T) {
	s, cmds := newMappedMic(t)
	cancelled := 0
	s.OnVoiceCancelled = func() { cancelled++ }
	s.OnVoiceStart = func(bool) { t.Fatal("phantom start") }
	s.OnVoiceResult = func([]byte, time.Duration, bool) { t.Fatal("empty clip uploaded") }
	if err := s.ToggleMappedMicrophone(); err != nil {
		t.Fatal(err)
	}
	wantMicCommand(t, cmds, 12, 0)
	if err := s.ToggleMappedMicrophone(); err != nil {
		t.Fatal(err)
	}
	wantMicCommand(t, cmds, 13, 0)
	s.HandleControl([]byte{4, 1, 2, 0})
	s.HandleAudio(make([]byte, 128))
	if err := s.ToggleMappedMicrophone(); err == nil {
		t.Fatal("raced the previous cancellation")
	}
	s.HandleControl([]byte{0})
	if cancelled != 1 || s.streaming {
		t.Fatal("unexpected state after cancellation")
	}
	if err := s.ToggleMappedMicrophone(); err != nil {
		t.Fatal(err)
	}
	wantMicCommand(t, cmds, 12, 0)
}

func TestMappedMicStallClosesBeforeASR(t *testing.T) {
	s, cmds := newMappedMic(t)
	s.StallTimeout = 15 * time.Millisecond
	done := make(chan bool, 1)
	s.OnVoiceResult = func(_ []byte, d time.Duration, h bool) { done <- h && d == 16*time.Millisecond }
	if err := s.ToggleMappedMicrophone(); err != nil {
		t.Fatal(err)
	}
	wantMicCommand(t, cmds, 12, 0)
	s.HandleControl([]byte{4, 1, 2, 0})
	s.HandleAudio(make([]byte, 128))
	wantMicCommand(t, cmds, 13, 0)
	select {
	case ok := <-done:
		if !ok {
			t.Fatal("wrong stall result")
		}
	case <-time.After(time.Second):
		t.Fatal("no stall result")
	}
	s.HandleAudio(make([]byte, 128))
	if s.streaming {
		t.Fatal("stale packet restarted the mic")
	}
	s.Shutdown()
	if s.ToggleMappedMicrophone() == nil {
		t.Fatal("opened mic after disconnect")
	}
}

func TestCaptureForwardsBufferedHeadAndFinalTailOnce(t *testing.T) {
	s, _ := newMappedMic(t)
	s.MinDuration = 20 * time.Millisecond
	var received, completed, aborted int
	s.BeginCapture = func(rate int) *VoiceCapture {
		if rate != 16000 {
			t.Fatal(rate)
		}
		return &VoiceCapture{
			Push:  func(p []int16) { received += len(p) },
			Abort: func() { aborted++ },
			Complete: func(wav []byte, d time.Duration, _ bool) {
				if wav != nil {
					t.Fatal("live mode built a WAV")
				}
				if d != 48*time.Millisecond || received != 768 {
					t.Fatalf("audio %v: %d samples", d, received)
				}
				completed++
			},
		}
	}
	s.HandleControl([]byte{4, 3, 2, 4})
	s.HandleAudio(make([]byte, 128))
	if received != 0 {
		t.Fatal("too-short audio has left the device")
	}
	s.HandleAudio(make([]byte, 256))
	if s.pcmBuf != nil {
		t.Fatal("live stream retained its head")
	}
	if received == 0 {
		t.Fatal("no live audio")
	}
	s.HandleControl([]byte{0, 2})
	if completed != 1 || aborted != 0 {
		t.Fatal("unexpected completion")
	}
	s.HandleControl([]byte{4, 3, 2, 5})
	s.HandleAudio(make([]byte, 384))
	s.Shutdown()
	if completed != 1 || aborted != 1 {
		t.Fatal("disconnect did not abort unfinished stream")
	}
}
