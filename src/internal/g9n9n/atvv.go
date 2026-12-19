package g9n9n

import (
	"encoding/binary"
	"fmt"
	"sync"
	"time"
)

const (
	ATVVServiceUUID  = "AB5E0001-5A21-4F05-BC7D-AF01F617B664"
	ATVVTransmitUUID = "AB5E0002-5A21-4F05-BC7D-AF01F617B664"
	ATVVAudioUUID    = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"
	ATVVControlUUID  = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"
)

// VoiceMode configures how the remote's voice button behaves.
type VoiceMode string

const (
	VoiceModeSmartToggle VoiceMode = "smart_toggle" // tap = hands-free (tap again to stop); hold >0.7s = release to stop
	VoiceModeHold        VoiceMode = "hold"         // hold to talk, release to stop
	VoiceModeToggle      VoiceMode = "toggle"       // click to start, click to stop
)

// ATVVCapabilities represents the negotiated response to GET_CAPS (0x0B).
type ATVVCapabilities struct {
	Version       uint16 `json:"version"`
	Codecs        uint8  `json:"codecs"`
	Interaction   uint8  `json:"interaction"`
	FrameSize     int    `json:"frame_size"`
	SelectedCodec uint8  `json:"selected_codec"`
	SampleRate    int    `json:"sample_rate"`
}

func ParseATVVCapabilities(data []byte) (ATVVCapabilities, bool) {
	var c ATVVCapabilities
	if len(data) < 7 || data[0] != 0x0B {
		return c, false
	}
	ver := binary.BigEndian.Uint16(data[1:3])
	var codecs, interaction uint8
	if ver >= 0x0100 {
		codecs = data[3]
		interaction = data[4]
		if codecs == 0 && len(data) >= 9 && (data[4]&0x03) != 0 {
			codecs = data[4]
			interaction = 0x03
		}
	} else {
		if len(data) < 9 {
			return c, false
		}
		codecs = data[4]
	}
	frameSize := int(binary.BigEndian.Uint16(data[5:7]))
	if frameSize <= 0 {
		frameSize = 120
	}
	selected := uint8(0x01)
	if codecs&0x02 != 0 {
		selected = 0x02
	}
	sr := 8000
	if selected == 0x02 {
		sr = 16000
	}
	return ATVVCapabilities{
		Version:       ver,
		Codecs:        codecs,
		Interaction:   interaction,
		FrameSize:     frameSize,
		SelectedCodec: selected,
		SampleRate:    sr,
	}, true
}

func CommandGetCaps() []byte {
	return []byte{0x0A, 0x01, 0x00, 0x00, 0x03, 0x03}
}

func CommandMicOpen(version uint16, codec uint8) []byte {
	if version >= 0x0100 {
		return []byte{0x0C, 0x00}
	}
	return []byte{0x0C, 0x00, codec}
}

func CommandMicClose(version uint16, sessionID uint8) []byte {
	if version >= 0x0100 {
		return []byte{0x0D, sessionID}
	}
	return []byte{0x0D}
}

func CommandMicExtend(version uint16, sessionID uint8) ([]byte, bool) {
	if version < 0x0100 {
		return nil, false
	}
	return []byte{0x0E, sessionID}, true
}

const (
	defaultPCMPrealloc = 16000 / 2
	maxATVVPcmSamples  = 16000 * 130
)

// VoiceCapture is scoped to one utterance, including any hands-free reopen.
// A non-nil Push consumes borrowed PCM synchronously. In this mode Complete
// receives nil for WAV. Only file recognition keeps the full utterance.
// BeginCapture, Push and Abort run on the audio path and must not block.
type VoiceCapture struct {
	Push     func([]int16)
	Abort    func()
	Complete func(wav []byte, dur time.Duration, handsFree bool)
}

// ATVVSession manages the G9N9N / Android TV Voice protocol state machine.
type ATVVSession struct {
	BeginCapture     func(rate int) *VoiceCapture
	capture          *VoiceCapture
	sampleCount      int
	WriteControl     func([]byte) error
	OnVoicePreparing func()
	OnVoiceCancelled func()
	OnVoiceStart     func(handsFree bool)
	OnVoiceResult    func(wavData []byte, duration time.Duration, handsFree bool)
	OnVoiceError     func(reason string)
	Logf             func(string, ...any)

	Jieli011B                bool
	CompatHoldOnly           bool
	Mode                     VoiceMode
	MinDuration              time.Duration
	MaxDuration              time.Duration
	KeepalivePeriod          time.Duration
	StallTimeout             time.Duration
	HoldThreshold            time.Duration
	ReopenSettleDelay        time.Duration
	CaptureOpenFallbackDelay time.Duration
	HostOpenAnswerWindow     time.Duration

	mu                    sync.Mutex
	caps                  ATVVCapabilities
	capsConfirmed         bool
	capsCh                chan ATVVCapabilities
	micOpened             bool
	streaming             bool
	handsFreeReopened     bool
	awaitingReopen        bool
	captureRequested      bool
	playbackFallbackTried bool
	prefersCaptureMode    bool
	micOpenRejected       bool
	hostOpenSentAt          time.Time
	hostOpenedStream        bool
	physicalStartedDirectly bool
	searchPressedAt         time.Time
	cancelUntil           time.Time
	draining              bool
	drainTimer            *time.Timer
	reopenDelayTimer      *time.Timer
	waitPhysicalStart     bool
	closingBoundary       bool
	mappedMic             bool
	mappedCancelUntil     time.Time
	shutdown              bool
	closingSID            uint8
	closingAt             time.Time
	audioReceived         bool
	pktCount              int
	lastPacketAt          time.Time
	maxPacketGap          time.Duration
	gapsOver40ms          int
	sessionID             uint8
	startedAt             time.Time
	voiceKeyDown          bool
	voiceKeyDownAt        time.Time
	decoder               ATVVAudioDecoder
	pcmBuf                []int16
	keepaliveTimer        *time.Timer
	stallTimer            *time.Timer
	maxTimer              *time.Timer
	reopenTimer           *time.Timer
}

func NewATVVSession(writeControl func([]byte) error, logf func(string, ...any)) *ATVVSession {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	return &ATVVSession{
		WriteControl:             writeControl,
		Logf:                     logf,
		Mode:                     VoiceModeSmartToggle,
		MinDuration:              300 * time.Millisecond,
		MaxDuration:              120 * time.Second,
		KeepalivePeriod:          10 * time.Second,
		StallTimeout:             2000 * time.Millisecond,
		HoldThreshold:            700 * time.Millisecond,
		ReopenSettleDelay:        120 * time.Millisecond,
		CaptureOpenFallbackDelay: 1000 * time.Millisecond,
		HostOpenAnswerWindow:     1500 * time.Millisecond,
		caps: ATVVCapabilities{
			Version:       0x0100,
			Codecs:        0x02,
			Interaction:   0x03,
			FrameSize:     120,
			SelectedCodec: 0x02,
			SampleRate:    16000,
		},
		capsCh: make(chan ATVVCapabilities, 1),
	}
}

func (s *ATVVSession) Capabilities() (ATVVCapabilities, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.caps, s.capsConfirmed
}

func (s *ATVVSession) SetMode(mode VoiceMode) {
	s.mu.Lock()
	s.Mode = mode
	s.mu.Unlock()
}

func (s *ATVVSession) SetGainDB(db float64) {
	s.mu.Lock()
	s.decoder.GainDB = db
	s.mu.Unlock()
}

func (s *ATVVSession) RequestCapabilities(timeout time.Duration) (ATVVCapabilities, error) {
	if err := s.WriteControl(CommandGetCaps()); err != nil {
		return ATVVCapabilities{}, err
	}
	select {
	case caps := <-s.capsCh:
		return caps, nil
	case <-time.After(timeout):
		return ATVVCapabilities{}, fmt.Errorf("ATVV GET_CAPS timed out")
	}
}

func (s *ATVVSession) isCompatHoldOnlyLocked() bool {
	return s.CompatHoldOnly || s.Jieli011B
}

func (s *ATVVSession) effectiveModeLocked() VoiceMode {
	if s.isCompatHoldOnlyLocked() {
		return VoiceModeHold
	}
	return s.Mode
}

// commandSessionIDLocked returns the stream ID for MIC_CLOSE and MIC_EXTEND.
// Per ATVV v1.0 spec (and verified on G9N9N A3 / FW 26.5), streams opened by host
// MIC_OPEN must be addressed as 0x00 even when AUDIO_START reported a non-zero ID.
func (s *ATVVSession) commandSessionIDLocked() uint8 {
	if s.hostOpenedStream && s.caps.Version >= 0x0100 {
		return 0x00
	}
	return s.sessionID
}

func (s *ATVVSession) isAnswerToHostOpenLocked(interaction uint8) bool {
	if !s.awaitingReopen || s.reopenDelayTimer != nil {
		return false
	}
	if interaction != 0x03 {
		return true
	}
	win := s.HostOpenAnswerWindow
	if win <= 0 {
		win = 1500 * time.Millisecond
	}
	return s.captureRequested && !s.hostOpenSentAt.IsZero() && time.Since(s.hostOpenSentAt) <= win
}

// NotifyVoiceKeyEdge informs ATVV about the physical HID voice key press/release for smart toggle detection.
func (s *ATVVSession) NotifyVoiceKeyEdge(pressed bool) {
	s.mu.Lock()
	if pressed {
		s.voiceKeyDown = true
		s.voiceKeyDownAt = time.Now()
		s.mu.Unlock()
		return
	}
	if !s.voiceKeyDown {
		s.mu.Unlock()
		return
	}
	held := time.Since(s.voiceKeyDownAt)
	s.voiceKeyDown = false
	shouldClose := false
	mode := s.effectiveModeLocked()
	if s.streaming || s.micOpened {
		if mode == VoiceModeHold || (mode == VoiceModeSmartToggle && held >= s.HoldThreshold) {
			shouldClose = true
		}
	}
	s.mu.Unlock()

	if shouldClose {
		s.CloseMicrophone("hold_release")
	}
}

// ToggleMappedMicrophone opens the mic directly from an ordinary HID button on genuine ATVV v1.0 remotes.
// Compatible/clone remotes (0x011B / ZTKA-IR57) only support physical hold-to-talk.
func (s *ATVVSession) ToggleMappedMicrophone() error {
	s.mu.Lock()
	if s.isCompatHoldOnlyLocked() {
		s.mu.Unlock()
		return fmt.Errorf("当前遥控器批次不支持单点免提，请按住语音键说话")
	}
	if s.shutdown || !s.capsConfirmed || s.caps.Version < 0x0100 {
		s.mu.Unlock()
		return fmt.Errorf("当前遥控器未就绪或不支持普通键免提")
	}
	if s.closingBoundary || s.draining || time.Now().Before(s.mappedCancelUntil) {
		s.mu.Unlock()
		return fmt.Errorf("上一段录音正在结束")
	}
	if s.mappedMic {
		if s.streaming && s.audioReceived {
			s.closeHandsFreeLocked(0)
			return nil
		}
		// Stop even if AUDIO_START or the first packet has not arrived.
		s.stopTimersLocked()
		s.mappedMic, s.awaitingReopen, s.handsFreeReopened = false, false, false
		s.micOpened, s.streaming, s.captureRequested = false, false, false
		s.hostOpenSentAt, s.hostOpenedStream, s.micOpenRejected = time.Time{}, false, false
		s.waitPhysicalStart, s.closingBoundary = true, true
		s.closingSID, s.closingAt = 0, time.Now()
		s.mappedCancelUntil = s.closingAt.Add(800 * time.Millisecond)
		s.searchPressedAt = time.Time{}
		ver := s.caps.Version
		s.mu.Unlock()
		err := s.WriteControl(CommandMicClose(ver, 0))
		s.mu.Lock()
		s.closingBoundary = false
		s.mu.Unlock()
		if s.OnVoiceCancelled != nil {
			s.OnVoiceCancelled()
		}
		return err
	}
	if s.streaming || s.micOpened || s.awaitingReopen || s.voiceKeyDown {
		s.mu.Unlock()
		return fmt.Errorf("麦克风正在使用")
	}
	started := time.Now()
	caps := s.caps
	useCapture := s.prefersCaptureMode
	s.searchPressedAt = started
	s.sessionID = 0
	s.mappedMic, s.micOpened, s.handsFreeReopened, s.awaitingReopen = true, true, true, true
	s.playbackFallbackTried = false
	s.micOpenRejected = false
	s.hostOpenSentAt = time.Time{}
	s.hostOpenedStream = false
	s.audioReceived, s.waitPhysicalStart = false, false
	s.cancelUntil = time.Time{}
	s.decoder.Reset()
	s.decoder.SampleRate = s.caps.SampleRate
	s.abortCaptureLocked()
	s.mu.Unlock()
	if s.OnVoicePreparing != nil {
		s.OnVoicePreparing()
	}
	s.sendHandsFreeOpen(caps, started, useCapture)
	return nil
}

func (s *ATVVSession) HandleControl(data []byte) {
	if len(data) == 0 {
		return
	}
	op := data[0]
	switch op {
	case 0x0B: // CAPS_RESP
		caps, ok := ParseATVVCapabilities(data)
		if !ok {
			s.Logf("[ATVV] invalid CAPS_RESP: %x", data)
			return
		}
		s.mu.Lock()
		s.caps = caps
		s.capsConfirmed = true
		s.mu.Unlock()
		select {
		case s.capsCh <- caps:
		default:
		}
		s.Logf("[ATVV] capabilities: ver=0x%04X codec=%d sr=%dHz frame=%d", caps.Version, caps.SelectedCodec, caps.SampleRate, caps.FrameSize)

	case 0x08: // START_SEARCH (voice key pressed on remote)
		s.mu.Lock()
		if s.draining || s.closingBoundary {
			s.mu.Unlock()
			return
		}
		s.waitPhysicalStart = false
		if s.Jieli011B && s.handsFreeReopened && s.streaming {
			s.closeHandsFreeLocked(s.sessionID)
			return
		}
		if s.streaming || s.micOpened || s.awaitingReopen {
			// Genuine Google G9N9N (e.g. A0 / FW 26.2) sends AUDIO_START (0x04, interaction=0x03)
			// immediately on physical voice-key press, followed 1–50ms later by a companion START_SEARCH (0x08)
			// for the same press. Ignore that companion 0x08 so it never cancels the active press as a second press.
			if s.streaming && !s.handsFreeReopened && !s.awaitingReopen && !s.hostOpenedStream &&
				s.physicalStartedDirectly && time.Since(s.startedAt) < 500*time.Millisecond {
				s.physicalStartedDirectly = false
				s.mu.Unlock()
				return
			}
			// Second press in toggle / smart_toggle mode closes the mic.
			// If MIC_OPEN is still waiting inside the 120ms settle window, cancel cleanly without transmitting.
			if s.awaitingReopen && s.reopenDelayTimer != nil && !s.streaming {
				s.stopTimersLocked()
				s.micOpened, s.awaitingReopen, s.handsFreeReopened, s.mappedMic = false, false, false, false
				s.hostOpenSentAt, s.hostOpenedStream, s.micOpenRejected = time.Time{}, false, false
				s.searchPressedAt = time.Time{}
				s.abortCaptureLocked()
				s.mu.Unlock()
				if s.OnVoiceCancelled != nil {
					s.OnVoiceCancelled()
				}
				return
			}
			s.awaitingReopen = false
			if !s.streaming {
				s.handsFreeReopened = false
			}
			s.mu.Unlock()
			s.CloseMicrophone("toggle_second_press")
			return
		}
		s.capsConfirmed = true
		s.micOpened = true
		s.handsFreeReopened = false
		s.awaitingReopen = false
		s.hostOpenSentAt = time.Time{}
		s.hostOpenedStream = false
		s.physicalStartedDirectly = false
		s.searchPressedAt = time.Now()
		s.cancelUntil = time.Time{}
		caps := s.caps
		s.mu.Unlock()

		if err := s.WriteControl(CommandMicOpen(caps.Version, caps.SelectedCodec)); err != nil {
			s.mu.Lock()
			s.micOpened = false
			s.mu.Unlock()
			s.Logf("[ATVV] MIC_OPEN write failed: %v", err)
			return
		}
		s.Logf("[ATVV] MIC_OPEN sent")

	case 0x04: // AUDIO_START (either in response to MIC_OPEN or remote-initiated directly by 0x011B!)
		s.mu.Lock()
		if s.closingBoundary {
			s.mu.Unlock()
			return
		}
		s.capsConfirmed = true
		var incomingInteraction uint8
		incomingSID := s.sessionID
		if len(data) >= 2 {
			incomingInteraction = data[1]
		}
		if len(data) >= 4 {
			incomingSID = data[3]
		}
		// A fresh physical stream has its own ADPCM predictor. Packets after
		// this boundary must never be appended to the host-opened recording.
		// This remote uses session 0 for a host-opened mic. A capture
		// acknowledgement can have the same reason as a physical button.
		answersHostOpen := s.isAnswerToHostOpenLocked(incomingInteraction)
		hostAck := answersHostOpen && len(data) >= 4 && incomingSID == 0
		if s.Jieli011B && s.handsFreeReopened && !hostAck && (incomingInteraction == 0x03 ||
			(s.streaming && !s.awaitingReopen && len(data) >= 4 && incomingSID != s.sessionID)) {
			sid := incomingSID
			version := s.caps.Version
			s.closingSID, s.closingAt = sid, time.Now()
			s.waitPhysicalStart, s.closingBoundary = true, true
			s.finishStreamBeforeResultLocked("physical_stream_boundary", func() {
				// ATVV v1 reserves SID 0 for the host-opened microphone.
				// A second press can start another mic with a physical SID.
				// Stop both before handing the frozen clip to the uploader.
				s.closeBoundaryMic(version, 0)
				if sid != 0 {
					s.closeBoundaryMic(version, sid)
				}
				s.mu.Lock()
				s.closingAt = time.Now()
				s.closingBoundary = false
				s.mu.Unlock()
			})
			return
		}
		// If a physical second press (interaction=0x03) arrives during the 120ms settle window
		// or while awaiting a Playback (0C 00) answer, cancel the pending hands-free reopen.
		if s.awaitingReopen && !answersHostOpen {
			hadDispatch := s.reopenDelayTimer == nil
			ver := s.caps.Version
			sid := incomingSID
			s.stopTimersLocked()
			s.awaitingReopen, s.handsFreeReopened, s.micOpened, s.mappedMic = false, false, false, false
			s.captureRequested, s.hostOpenedStream, s.micOpenRejected = false, false, false
			s.hostOpenSentAt, s.searchPressedAt = time.Time{}, time.Time{}
			s.closingSID, s.closingAt = sid, time.Now()
			s.waitPhysicalStart = true
			s.cancelUntil = s.closingAt.Add(800 * time.Millisecond)
			s.abortCaptureLocked()
			s.mu.Unlock()
			if hadDispatch {
				_ = s.WriteControl(CommandMicClose(ver, 0))
			}
			if !hadDispatch || sid != 0 {
				_ = s.WriteControl(CommandMicClose(ver, sid))
			}
			if s.OnVoiceCancelled != nil {
				s.OnVoiceCancelled()
			}
			return
		}
		if s.draining || (s.waitPhysicalStart && (incomingInteraction != 0x03 ||
			((incomingSID == s.closingSID || incomingSID == 0) && time.Since(s.closingAt) < 800*time.Millisecond))) {
			s.mu.Unlock()
			return
		}
		s.waitPhysicalStart = false
		if !s.cancelUntil.IsZero() && time.Now().Before(s.cancelUntil) {
			s.cancelUntil = time.Time{}
			ver := s.caps.Version
			s.mu.Unlock()
			if answersHostOpen && ver >= 0x0100 {
				_ = s.WriteControl(CommandMicClose(ver, 0))
			} else {
				_ = s.WriteControl(CommandMicClose(ver, incomingSID))
			}
			return
		}
		// In hands-free smart-toggle mode, firmwares like A3/26.5, A3/26.0, and 0x011B emit a new
		// AUDIO_START (interaction=0x03 or new sessionID) on the second voice-button press instead
		// of START_SEARCH (0x08). Close both the host stream (0x00) and the new physical SID,
		// guard against trailing packets from the stop press, and transcribe.
		if s.handsFreeReopened && s.streaming && !s.awaitingReopen &&
			(incomingInteraction == 0x03 || (len(data) >= 4 && incomingSID != s.sessionID)) {

			ver := s.caps.Version
			sid := incomingSID
			wasHostOpened := s.hostOpenedStream
			s.closingSID, s.closingAt = sid, time.Now()
			s.waitPhysicalStart, s.closingBoundary = true, true
			s.finishStreamBeforeResultLocked("toggle_second_audio_start", func() {
				if wasHostOpened && ver >= 0x0100 {
					s.closeBoundaryMic(ver, 0)
				}
				if !wasHostOpened || sid != 0 {
					s.closeBoundaryMic(ver, sid)
				}
				s.mu.Lock()
				s.closingAt = time.Now()
				s.closingBoundary = false
				s.mu.Unlock()
			})
			return
		}
		// If remote initiated AUDIO_START directly without a prior 0x08 START_SEARCH, record press timestamp now!
		if !s.awaitingReopen && !s.handsFreeReopened && s.searchPressedAt.IsZero() {
			if !s.voiceKeyDownAt.IsZero() && time.Since(s.voiceKeyDownAt) < 2*time.Second {
				s.searchPressedAt = s.voiceKeyDownAt
			} else {
				s.searchPressedAt = time.Now()
			}
		}
		wasReopen := s.awaitingReopen
		if answersHostOpen {
			if s.captureRequested && s.playbackFallbackTried && !s.prefersCaptureMode {
				s.prefersCaptureMode = true
				s.Logf("[ATVV] capture mode (0x01) preferred for subsequent host opens")
			}
			s.hostOpenedStream = true
			s.physicalStartedDirectly = false
		} else if !alreadyStreamingOrReopen(s.streaming, wasReopen) {
			s.hostOpenedStream = false
			s.physicalStartedDirectly = !s.micOpened && incomingInteraction == 0x03
		}
		s.hostOpenSentAt = time.Time{}
		s.micOpenRejected = false
		s.cancelUntil = time.Time{}
		s.awaitingReopen = false
		if s.reopenTimer != nil {
			s.reopenTimer.Stop()
			s.reopenTimer = nil
		}
		if len(data) >= 3 && (data[2] == 0x01 || data[2] == 0x02) {
			s.caps.SelectedCodec = data[2]
			if data[2] == 0x02 {
				s.caps.SampleRate = 16000
			} else {
				s.caps.SampleRate = 8000
			}
		}
		if len(data) >= 4 {
			s.sessionID = data[3]
		}
		alreadyStreaming := s.streaming
		if !alreadyStreaming {
			s.beginStreamLocked()
		}
		prepare := s.mappedMic || s.Jieli011B
		handsFree := s.handsFreeReopened
		s.mu.Unlock()
		s.Logf("[ATVV] AUDIO_START accepted (interaction=0x%02X sid=%d reopen=%v)", incomingInteraction, incomingSID, wasReopen)
		if prepare {
			if !alreadyStreaming && !wasReopen && s.OnVoicePreparing != nil {
				s.OnVoicePreparing()
			}
		} else if !alreadyStreaming && s.OnVoiceStart != nil {
			s.OnVoiceStart(handsFree)
		}

	case 0x00: // AUDIO_STOP
		s.mu.Lock()
		s.mappedCancelUntil = time.Time{}
		s.mu.Unlock()
		if s.tryReopenHandsFreeOnShortTap() {
			return
		}
		reason := "remote_stop"
		if len(data) >= 2 {
			reason = fmt.Sprintf("remote_stop/0x%02X", data[1])
		}
		s.finishStream(reason)

	case 0x0C: // MIC_OPEN_ERROR
		s.mu.Lock()
		if s.reopenDelayTimer != nil {
			s.mu.Unlock()
			return
		}
		if s.handsFreeReopened && !s.draining && (!s.streaming || !s.audioReceived) {
			s.micOpenRejected = true
			s.streaming = false
			s.awaitingReopen = true
			started := s.searchPressedAt
			wasCap := s.captureRequested
			s.mu.Unlock()
			s.failHandsFreeOpen(started, wasCap, "remote rejected open")
			return
		}
		if s.draining {
			s.finishStreamLocked("toggle_close")
			return
		}
		if s.waitPhysicalStart || (!s.streaming && !s.micOpened && !s.awaitingReopen) {
			s.mu.Unlock()
			return
		}
		s.awaitingReopen = false
		s.handsFreeReopened = false
		s.hostOpenSentAt = time.Time{}
		s.hostOpenedStream = false
		s.micOpenRejected = false
		s.searchPressedAt = time.Time{}
		s.micOpened = false
		s.streaming = false
		if s.mappedMic {
			s.waitPhysicalStart = true
			s.mappedMic = false
		}
		s.stopTimersLocked()
		s.decoder.Reset()
		s.decoder.SampleRate = s.caps.SampleRate
		s.abortCaptureLocked()
		s.mu.Unlock()
		if s.OnVoiceError != nil {
			s.OnVoiceError("遥控器拒绝打开麦克风")
		}

	case 0x0A: // AUDIO_SYNC
		if len(data) < 7 {
			return
		}
		pred := int(int16(binary.BigEndian.Uint16(data[4:6])))
		stepIdx := int(data[6])
		s.mu.Lock()
		s.decoder.Synchronize(pred, stepIdx)
		s.mu.Unlock()
	}
}

func (s *ATVVSession) HandleAudio(data []byte) {
	if len(data) == 0 {
		return
	}
	s.mu.Lock()
	if s.reopenDelayTimer != nil || s.waitPhysicalStart || (!s.cancelUntil.IsZero() && time.Now().Before(s.cancelUntil)) {
		s.mu.Unlock()
		return
	}
	implicitStart := false
	if !s.streaming {
		// Accept remote-pushed audio stream even if 0x04 arrived slightly out-of-order or remote skipped 0x08.
		if !s.micOpened && !s.capsConfirmed {
			s.capsConfirmed = true
		}
		if s.searchPressedAt.IsZero() {
			s.searchPressedAt = time.Now()
		}
		s.beginStreamLocked()
		implicitStart = true
	}
	// Auto-adapt if a compatible remote reported frameSize=247 (full ATT MTU) while each ATT notification carries 244 bytes (MTU-3).
	frameSz := s.caps.FrameSize
	if frameSz <= 0 || frameSz > 512 {
		frameSz = len(data)
	}
	nowPkt := time.Now()
	if s.pktCount > 0 && !s.lastPacketAt.IsZero() {
		gap := nowPkt.Sub(s.lastPacketAt)
		if gap > s.maxPacketGap {
			s.maxPacketGap = gap
		}
		if gap > 40*time.Millisecond {
			s.gapsOver40ms++
		}
	}
	s.pktCount++
	s.lastPacketAt = nowPkt
	s.resetStallTimerLocked()
	s.addSamplesLocked(s.decoder.Append(data, frameSz))
	notifyStart := implicitStart || (!s.audioReceived && (s.mappedMic || s.Jieli011B))
	if !s.audioReceived && s.Jieli011B {
		s.Logf("[ATVV] first audio session=%d after %v", s.sessionID, time.Since(s.searchPressedAt).Round(time.Millisecond))
	}
	s.audioReceived = true
	if !s.awaitingReopen {
		s.captureRequested = false
	}
	handsFree := s.handsFreeReopened
	s.mu.Unlock()

	if notifyStart && s.OnVoiceStart != nil {
		s.OnVoiceStart(handsFree)
	}
}

// tryReopenHandsFreeOnShortTap implements SmartToggle hands-free reopen exclusively for genuine remotes:
// Compatible/clone firmwares (0x011B / ZTKA-IR57) are locked to hold-to-talk only.
// On genuine Google G9N9N (0x0110), a short tap (< HoldThreshold with < MinDuration audio) issues
// MIC_OPEN (0x0C 0x00, automatically falling back to 0x0C 0x01 Capture for A3/26.5 batches if needed).
func (s *ATVVSession) tryReopenHandsFreeOnShortTap() bool {
	s.mu.Lock()
	mode := s.effectiveModeLocked()
	if s.draining || (mode != VoiceModeSmartToggle && mode != VoiceModeToggle) || s.handsFreeReopened || s.searchPressedAt.IsZero() || (!s.streaming && !s.micOpened) {
		s.mu.Unlock()
		return false
	}
	elapsed := time.Since(s.searchPressedAt)
	sr := s.caps.SampleRate
	if sr <= 0 {
		sr = 16000
	}
	sampleCount := s.sampleCount
	// Also count any buffered bytes not yet flushed as ~2 samples/byte
	totalSamples := sampleCount + len(s.decoder.pending)*2
	audioDur := time.Duration(totalSamples) * time.Second / time.Duration(sr)
	isShortTap := (elapsed < s.HoldThreshold && audioDur < s.MinDuration) ||
		(audioDur < 120*time.Millisecond && elapsed <= 1700*time.Millisecond)
	if !isShortTap {
		s.mu.Unlock()
		return false
	}

	useCapture := s.prefersCaptureMode
	s.handsFreeReopened = true
	s.awaitingReopen = true
	s.playbackFallbackTried = false
	s.micOpenRejected = false
	s.hostOpenSentAt = time.Time{}
	s.hostOpenedStream = false
	s.streaming = false
	s.micOpened = true
	s.stopTimersLocked()
	s.addSamplesLocked(s.decoder.Flush(s.caps.FrameSize))
	s.decoder.Reset()
	s.decoder.SampleRate = s.caps.SampleRate
	caps := s.caps
	reopenStarted := s.searchPressedAt
	s.captureRequested = false
	delay := s.ReopenSettleDelay
	if delay > 0 {
		var delayTimer *time.Timer
		delayTimer = time.AfterFunc(delay, func() {
			s.mu.Lock()
			if s.reopenDelayTimer != delayTimer || !s.awaitingReopen || s.searchPressedAt != reopenStarted || s.streaming {
				s.mu.Unlock()
				return
			}
			s.reopenDelayTimer = nil
			s.mu.Unlock()
			s.sendHandsFreeOpen(caps, reopenStarted, useCapture)
		})
		s.reopenDelayTimer = delayTimer
		s.mu.Unlock()
		s.Logf("[ATVV] short tap (%v, samples=%d); scheduling hands-free MIC_OPEN after %v", elapsed.Round(time.Millisecond), sampleCount, delay)
		return true
	}
	s.mu.Unlock()
	s.sendHandsFreeOpen(caps, reopenStarted, useCapture)
	s.Logf("[ATVV] short tap (%v, samples=%d); switching to hands-free", elapsed.Round(time.Millisecond), sampleCount)
	return true
}

func alreadyStreamingOrReopen(streaming, wasReopen bool) bool {
	return streaming || wasReopen
}

func (s *ATVVSession) sendHandsFreeOpen(caps ATVVCapabilities, started time.Time, capture bool) {
	s.mu.Lock()
	if !s.awaitingReopen || s.searchPressedAt != started || s.streaming {
		s.mu.Unlock()
		return
	}
	s.captureRequested = capture
	s.hostOpenSentAt = time.Now()
	cmd := CommandMicOpen(caps.Version, caps.SelectedCodec)
	canFallbackCapture := !capture && !s.playbackFallbackTried && caps.Version >= 0x0100 && caps.Interaction&0x02 != 0
	fallbackDelay := s.CaptureOpenFallbackDelay
	if fallbackDelay <= 0 {
		fallbackDelay = 1000 * time.Millisecond
	}
	timeout := 4 * time.Second
	if capture {
		cmd[1] = 0x01 // ATVV v1 Capture (e.g. genuine Google 0x0110 A3 / FW 26.5 fallback)
		timeout = 3500 * time.Millisecond
	} else if canFallbackCapture {
		timeout = fallbackDelay
	}
	var timer *time.Timer
	timer = time.AfterFunc(timeout, func() {
		s.mu.Lock()
		if s.reopenTimer != timer {
			s.mu.Unlock()
			return
		}
		s.mu.Unlock()
		s.failHandsFreeOpen(started, capture, "response timeout")
	})
	s.reopenTimer = timer
	s.mu.Unlock()

	s.Logf("[ATVV] hands-free MIC_OPEN mode=0x%02X", cmd[1])
	if err := s.WriteControl(cmd); err != nil {
		s.failHandsFreeOpen(started, capture, err.Error())
	}
}

func (s *ATVVSession) failHandsFreeOpen(started time.Time, capture bool, reason string) {
	s.mu.Lock()
	if !s.awaitingReopen || s.searchPressedAt != started || s.streaming || s.captureRequested != capture {
		s.mu.Unlock()
		return
	}
	s.stopTimersLocked()
	s.captureRequested = false
	if capture && s.prefersCaptureMode {
		s.prefersCaptureMode = false
	}
	if !capture && !s.playbackFallbackTried && s.caps.Version >= 0x0100 && s.caps.Interaction&0x02 != 0 {
		s.playbackFallbackTried = true
		s.micOpenRejected = false
		caps := s.caps
		s.mu.Unlock()
		s.Logf("[ATVV] playback open failed (%s), retrying ATVV v1 capture 0x01", reason)
		s.sendHandsFreeOpen(caps, started, true)
		return
	}
	rejectedByFirmware := s.micOpenRejected && (capture || s.caps.Interaction&0x02 == 0)
	s.awaitingReopen = false
	s.handsFreeReopened = false
	s.playbackFallbackTried = false
	s.micOpenRejected = false
	s.hostOpenSentAt = time.Time{}
	s.hostOpenedStream = false
	s.micOpened = false
	s.waitPhysicalStart = s.Jieli011B
	s.abortCaptureLocked()
	s.mappedMic = false
	s.mu.Unlock()
	s.Logf("[ATVV] hands-free open failed: %s", reason)
	if s.OnVoiceError != nil {
		if rejectedByFirmware {
			s.OnVoiceError("当前遥控器固件拒绝免提开麦，请改用「按住语音键」说话")
		} else {
			s.OnVoiceError("免提麦克风未响应，请再点一次或改用按住说话")
		}
	}
}

// The stop press on 0x011B opens a physical session while the previous mic
// still has audio in flight. Drain that tail until STOP (or a bounded timeout).
// Called with mu held; releases it before writing to the transport.
func (s *ATVVSession) closeHandsFreeLocked(sid uint8) {
	ver := s.caps.Version
	started := s.startedAt
	s.draining = true
	s.closingSID = sid
	s.closingAt = time.Now()
	s.drainTimer = time.AfterFunc(250*time.Millisecond, func() {
		s.mu.Lock()
		if !s.draining || s.startedAt != started {
			s.mu.Unlock()
			return
		}
		s.finishStreamLocked("toggle_tail_timeout")
	})
	s.mu.Unlock()
	if err := s.WriteControl(CommandMicClose(ver, sid)); err != nil {
		s.Logf("[ATVV] hands-free MIC_CLOSE failed: %v", err)
	}
}

func (s *ATVVSession) CloseMicrophone(reason string) {
	s.mu.Lock()
	if !s.micOpened && !s.streaming && !s.awaitingReopen {
		s.mu.Unlock()
		return
	}
	s.micOpened = false
	s.awaitingReopen = false
	if !s.streaming {
		s.handsFreeReopened = false
	}
	s.searchPressedAt = time.Time{}
	if s.reopenDelayTimer != nil {
		s.reopenDelayTimer.Stop()
		s.reopenDelayTimer = nil
	}
	if s.reopenTimer != nil {
		s.reopenTimer.Stop()
		s.reopenTimer = nil
	}
	ver := s.caps.Version
	sid := s.commandSessionIDLocked()
	wasStreaming := s.streaming
	s.hostOpenSentAt = time.Time{}
	if !wasStreaming {
		s.hostOpenedStream = false
		s.abortCaptureLocked()
		s.cancelUntil = time.Now().Add(800 * time.Millisecond)
	} else {
		s.cancelUntil = time.Time{}
	}
	s.mu.Unlock()

	if err := s.WriteControl(CommandMicClose(ver, sid)); err != nil {
		s.Logf("[ATVV] MIC_CLOSE (%s) write failed: %v", reason, err)
	} else {
		s.Logf("[ATVV] MIC_CLOSE (%s) session=%d", reason, sid)
	}
	if wasStreaming {
		s.finishStream(reason)
	}
}

func (s *ATVVSession) abortCaptureLocked() {
	if s.capture != nil && s.capture.Abort != nil {
		s.capture.Abort()
	}
	s.capture = nil
	s.sampleCount = 0
	s.pcmBuf = nil
}

// Buffer the first syllable until the minimum duration. Once live recognition
// starts, only the sample counter grows, including the final decoder tail.
func (s *ATVVSession) addSamplesLocked(samples []int16) {
	samples = samples[:min(len(samples), maxATVVPcmSamples-s.sampleCount)]
	if len(samples) == 0 {
		return
	}
	s.sampleCount += len(samples)
	if s.capture != nil && s.capture.Push != nil {
		s.capture.Push(samples)
		return
	}
	// Double up to the recording limit instead of repeatedly copying long clips.
	if s.sampleCount > cap(s.pcmBuf) {
		size := min(maxATVVPcmSamples, max(defaultPCMPrealloc, s.sampleCount, 2*cap(s.pcmBuf)))
		buf := make([]int16, len(s.pcmBuf), size)
		copy(buf, s.pcmBuf)
		s.pcmBuf = buf
	}
	s.pcmBuf = append(s.pcmBuf, samples...)
	if s.capture != nil || s.BeginCapture == nil {
		return
	}
	rate := s.caps.SampleRate
	if rate <= 0 {
		rate = 16000
	}
	if time.Duration(s.sampleCount)*time.Second/time.Duration(rate) < s.MinDuration {
		return
	}
	s.capture = s.BeginCapture(rate)
	if s.capture != nil && s.capture.Push != nil {
		s.capture.Push(s.pcmBuf)
		s.pcmBuf = nil
	}
}

func (s *ATVVSession) Shutdown() {
	s.mu.Lock()
	s.shutdown = true
	s.mappedMic = false
	s.stopTimersLocked()
	s.draining = false
	s.awaitingReopen = false
	s.handsFreeReopened = false
	s.hostOpenSentAt = time.Time{}
	s.hostOpenedStream = false
	s.physicalStartedDirectly = false
	s.prefersCaptureMode = false
	s.micOpenRejected = false
	s.micOpened = false
	s.streaming = false
	s.cancelUntil = time.Time{}
	s.abortCaptureLocked()
	s.decoder.Reset()
	s.decoder.SampleRate = s.caps.SampleRate
	s.mu.Unlock()
}

func (s *ATVVSession) beginStreamLocked() {
	s.streaming = true
	s.micOpened = true
	s.cancelUntil = time.Time{}
	s.startedAt = time.Now()
	s.audioReceived = false
	if !s.handsFreeReopened || s.sampleCount == 0 {
		s.pktCount = 0
		s.lastPacketAt = time.Time{}
		s.maxPacketGap = 0
		s.gapsOver40ms = 0
	}
	if !s.handsFreeReopened {
		s.abortCaptureLocked()
	}
	s.decoder.Reset()
	s.decoder.SampleRate = s.caps.SampleRate
	s.stopTimersLocked()

	if s.KeepalivePeriod > 0 {
		streamSID := s.sessionID
		cmdSID := s.commandSessionIDLocked()
		ver := s.caps.Version
		s.keepaliveTimer = time.AfterFunc(s.KeepalivePeriod, func() {
			s.sendKeepalive(ver, streamSID, cmdSID)
		})
	}
	if s.MaxDuration > 0 {
		s.maxTimer = time.AfterFunc(s.MaxDuration, func() {
			s.CloseMicrophone("max_duration")
		})
	}
	s.resetStallTimerLocked()
	s.Logf("[ATVV] STREAM_START session=%d sr=%dHz frame=%d", s.sessionID, s.caps.SampleRate, s.caps.FrameSize)
}

func (s *ATVVSession) resetStallTimerLocked() {
	if s.StallTimeout <= 0 {
		return
	}
	// Reuse the per-recording timer on the hot path. If its callback has
	// already started, replace it so the identity check rejects that callback.
	if s.stallTimer != nil && s.stallTimer.Stop() {
		s.stallTimer.Reset(s.StallTimeout)
		return
	}
	var timer *time.Timer
	timer = time.AfterFunc(s.StallTimeout, func() {
		s.mu.Lock()
		if !s.streaming || s.stallTimer != timer {
			s.mu.Unlock()
			return
		}
		// Some firmware acknowledges playback open without delivering any PCM.
		// Fall back to ATVV v1 capture only when nothing has been recorded yet.
		if s.handsFreeReopened && !s.playbackFallbackTried && !s.captureRequested && !s.audioReceived && !s.draining {
			s.streaming = false
			s.awaitingReopen = true
			started := s.searchPressedAt
			s.mu.Unlock()
			s.failHandsFreeOpen(started, false, "playback acknowledged without audio")
			return
		}
		s.finishStreamLocked("stall_timeout")
	})
	s.stallTimer = timer
}

func (s *ATVVSession) sendKeepalive(ver uint16, streamSID, cmdSID uint8) {
	s.mu.Lock()
	if !s.streaming || s.sessionID != streamSID {
		s.mu.Unlock()
		return
	}
	if cmd, ok := CommandMicExtend(ver, cmdSID); ok {
		s.mu.Unlock()
		if err := s.WriteControl(cmd); err != nil {
			s.Logf("[ATVV] MIC_EXTEND failed: %v", err)
		}
		s.mu.Lock()
		if s.streaming && s.sessionID == streamSID && s.KeepalivePeriod > 0 {
			nextCmdSID := s.commandSessionIDLocked()
			s.keepaliveTimer = time.AfterFunc(s.KeepalivePeriod, func() {
				s.sendKeepalive(ver, streamSID, nextCmdSID)
			})
		}
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()
}

func (s *ATVVSession) stopTimersLocked() {
	if s.reopenDelayTimer != nil {
		s.reopenDelayTimer.Stop()
		s.reopenDelayTimer = nil
	}
	if s.drainTimer != nil {
		s.drainTimer.Stop()
		s.drainTimer = nil
	}
	if s.keepaliveTimer != nil {
		s.keepaliveTimer.Stop()
		s.keepaliveTimer = nil
	}
	if s.stallTimer != nil {
		s.stallTimer.Stop()
		s.stallTimer = nil
	}
	if s.maxTimer != nil {
		s.maxTimer.Stop()
		s.maxTimer = nil
	}
	if s.reopenTimer != nil {
		s.reopenTimer.Stop()
		s.reopenTimer = nil
	}
}

func (s *ATVVSession) closeBoundaryMic(version uint16, sid uint8) {
	if err := s.WriteControl(CommandMicClose(version, sid)); err != nil {
		s.Logf("[ATVV] MIC_CLOSE boundary sid=%d failed: %v", sid, err)
	} else {
		s.Logf("[ATVV] MIC_CLOSE boundary sid=%d sent", sid)
	}
}

func (s *ATVVSession) finishStream(reason string) {
	s.mu.Lock()
	s.finishStreamLocked(reason)
}

// Called with mu held. Delivers callbacks after releasing the lock.
func (s *ATVVSession) finishStreamLocked(reason string) {
	s.finishStreamBeforeResultLocked(reason, nil)
}

// Freeze the stream under the session lock, then perform optional transport
// teardown outside the lock before either the error or WAV is delivered.
func (s *ATVVSession) finishStreamBeforeResultLocked(reason string, beforeResult func()) {
	handsFree := s.handsFreeReopened
	if s.mappedMic {
		s.mappedMic = false
		s.waitPhysicalStart = true
		if reason == "stall_timeout" {
			version := s.caps.Version
			s.closingBoundary = true
			beforeResult = func() {
				s.closeBoundaryMic(version, 0)
				s.mu.Lock()
				s.closingBoundary = false
				s.mu.Unlock()
			}
		}
	}
	if s.draining {
		s.waitPhysicalStart = true
		s.draining = false
	}
	s.awaitingReopen = false
	s.handsFreeReopened = false
	s.hostOpenSentAt = time.Time{}
	s.hostOpenedStream = false
	s.physicalStartedDirectly = false
	s.micOpenRejected = false
	s.searchPressedAt = time.Time{}
	if !s.streaming {
		s.micOpened = false
		s.cancelUntil = time.Time{}
		s.stopTimersLocked()
		s.mu.Unlock()
		if beforeResult != nil {
			beforeResult()
		}
		if handsFree && reason == "physical_stream_boundary" && s.OnVoiceError != nil {
			s.OnVoiceError("收音开始前已结束，请再按语音键重试")
		}
		return
	}
	s.streaming = false
	s.micOpened = false
	s.cancelUntil = time.Time{}
	s.stopTimersLocked()

	s.addSamplesLocked(s.decoder.Flush(s.caps.FrameSize))
	// Detach the file buffer before unlocking. A new recording can start
	// while this one is being packaged without copying its entire PCM.
	capture, pcm, count := s.capture, s.pcmBuf, s.sampleCount
	s.capture, s.pcmBuf, s.sampleCount = nil, nil, 0
	sr := s.caps.SampleRate
	if sr <= 0 {
		sr = 16000
	}
	dur := time.Duration(count) * time.Second / time.Duration(sr)
	minDur := s.MinDuration
	pkts, maxGap, slowGaps := s.pktCount, s.maxPacketGap, s.gapsOver40ms
	s.mu.Unlock()
	if beforeResult != nil {
		beforeResult()
	}

	s.Logf("[ATVV] STREAM_STOP (%s): samples=%d duration=%v pkts=%d max_gap=%dms gaps_gt40ms=%d",
		reason, count, dur, pkts, maxGap.Milliseconds(), slowGaps)
	if dur < minDur || count == 0 {
		if capture != nil && capture.Abort != nil {
			capture.Abort()
		}
		if s.OnVoiceError != nil {
			if s.CompatHoldOnly || s.Jieli011B {
				s.OnVoiceError("当前遥控器批次不支持单点录音，请「按住语音键」说话，松手即识别")
			} else if dur == 0 && handsFree {
				s.OnVoiceError("未收到音频，请等“正在录音”出现后说话")
			} else {
				s.OnVoiceError(fmt.Sprintf("收到 %.2f 秒录音，最短需要 %.2f 秒", dur.Seconds(), minDur.Seconds()))
			}
		}
		return
	}
	var wav []byte
	if capture == nil || capture.Push == nil {
		wav = EncodeWAV(TrimSilence(pcm, sr), sr)
	}
	if capture != nil && capture.Complete != nil {
		capture.Complete(wav, dur, handsFree)
	} else if s.OnVoiceResult != nil {
		s.OnVoiceResult(wav, dur, handsFree)
	}
}
