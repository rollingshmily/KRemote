package g9n9n

import (
	"bytes"
	"errors"
	"testing"
	"time"
)

func TestJieliBoundaryClosesBothMicsBeforeUpload(t *testing.T) {
	for _, failHostClose := range []bool{false, true} {
		var s *ATVVSession
		var closed []byte
		s = NewATVVSession(func(cmd []byte) error {
			if cmd[0] != 13 {
				t.Fatalf("unexpected command %x", cmd)
			}
			closed = append(closed, cmd[1])
			// A slow or reentrant transport can deliver stale data, a
			// second notification of the physical start, or a close ACK.
			s.HandleAudio(make([]byte, 128))
			s.HandleControl([]byte{4, 3, 2, 9})
			s.HandleControl([]byte{0})
			if failHostClose && cmd[1] == 0 {
				return errors.New("host write failed")
			}
			return nil
		}, t.Logf)
		s.Jieli011B = true
		s.MinDuration = time.Millisecond
		s.handsFreeReopened = true
		s.awaitingReopen = true
		s.HandleControl([]byte{4, 1, 2, 0})
		s.HandleAudio(make([]byte, 256))
		results := 0
		s.OnVoiceResult = func(_ []byte, dur time.Duration, handsFree bool) {
			results++
			if !handsFree || dur != 32*time.Millisecond || !bytes.Equal(closed, []byte{0, 9}) {
				t.Fatalf("duration %s, handsFree=%v, close writes %v", dur, handsFree, closed)
			}
		}
		s.HandleControl([]byte{4, 3, 2, 9})
		s.HandleControl([]byte{4, 3, 2, 0})
		s.HandleControl([]byte{4, 3, 2, 9})
		s.HandleAudio(make([]byte, 512))
		s.HandleControl([]byte{0})
		if results != 1 || s.streaming || len(closed) != 2 {
			t.Fatalf("late data resurrected recording, results=%d, closes=%v", results, closed)
		}
		s.Shutdown()
	}
}
