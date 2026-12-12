package g9n9n

import (
	"sync"
	"time"
)

// Gesture identifies a button trigger gesture.
type Gesture string

const (
	GestureClick  Gesture = "click"
	GestureDouble Gesture = "double"
	GestureLong   Gesture = "long"
)

type btnState struct {
	pressed        bool
	pressSeq       uint64
	consumedAsLong bool
	pendingClicks  int
	longTimer      *time.Timer
	doubleTimer    *time.Timer
}

// GestureRecognizer converts raw press/release edges into click, double, and long gestures.
// When a button has no double-click or long-press mapping, click fires immediately on press for zero-latency page turns.
type GestureRecognizer struct {
	LongThreshold time.Duration
	DoubleWindow  time.Duration
	HasBinding    func(btn Button, g Gesture) bool
	OnGesture     func(btn Button, g Gesture)

	mu     sync.Mutex
	states map[Button]*btnState
}

func NewGestureRecognizer(hasBinding func(Button, Gesture) bool, onGesture func(Button, Gesture)) *GestureRecognizer {
	return &GestureRecognizer{
		LongThreshold: 500 * time.Millisecond,
		DoubleWindow:  280 * time.Millisecond,
		HasBinding:    hasBinding,
		OnGesture:     onGesture,
		states:        make(map[Button]*btnState),
	}
}

func (gr *GestureRecognizer) has(btn Button, g Gesture) bool {
	if gr.HasBinding == nil {
		return g == GestureClick
	}
	return gr.HasBinding(btn, g)
}

func (gr *GestureRecognizer) emit(btn Button, g Gesture) {
	if gr.OnGesture != nil {
		gr.OnGesture(btn, g)
	}
}

func (gr *GestureRecognizer) Handle(ev ButtonEvent) {
	gr.mu.Lock()
	st, ok := gr.states[ev.Button]
	if !ok {
		st = &btnState{}
		gr.states[ev.Button] = st
	}

	hasDouble := gr.has(ev.Button, GestureDouble)
	hasLong := gr.has(ev.Button, GestureLong)

	if ev.Pressed {
		if st.pressed {
			gr.mu.Unlock()
			return
		}
		st.pressed = true
		st.pressSeq++
		st.consumedAsLong = false
		if st.doubleTimer != nil {
			st.doubleTimer.Stop()
			st.doubleTimer = nil
		}

		// Zero-latency path: only click is configured -> trigger immediately on press.
		if !hasDouble && !hasLong {
			gr.mu.Unlock()
			gr.emit(ev.Button, GestureClick)
			return
		}

		if hasLong {
			seq := st.pressSeq
			btn := ev.Button
			if st.longTimer != nil {
				st.longTimer.Stop()
			}
			st.longTimer = time.AfterFunc(gr.LongThreshold, func() {
				gr.onLongTimeout(btn, seq)
			})
		}
		gr.mu.Unlock()
		return
	}

	// Released
	if !st.pressed {
		gr.mu.Unlock()
		return
	}
	st.pressed = false
	if st.longTimer != nil {
		st.longTimer.Stop()
		st.longTimer = nil
	}

	if st.consumedAsLong {
		st.consumedAsLong = false
		st.pendingClicks = 0
		gr.mu.Unlock()
		return
	}

	if !hasDouble && !hasLong {
		// Already emitted on press.
		gr.mu.Unlock()
		return
	}

	if !hasDouble {
		// Only click + long possible, and long didn't fire.
		gr.mu.Unlock()
		gr.emit(ev.Button, GestureClick)
		return
	}

	// Double click enabled
	st.pendingClicks++
	if st.pendingClicks >= 2 {
		st.pendingClicks = 0
		gr.mu.Unlock()
		gr.emit(ev.Button, GestureDouble)
		return
	}

	seq := st.pressSeq
	btn := ev.Button
	st.doubleTimer = time.AfterFunc(gr.DoubleWindow, func() {
		gr.onDoubleTimeout(btn, seq)
	})
	gr.mu.Unlock()
}

func (gr *GestureRecognizer) onLongTimeout(btn Button, seq uint64) {
	gr.mu.Lock()
	st := gr.states[btn]
	if st == nil || !st.pressed || st.pressSeq != seq {
		gr.mu.Unlock()
		return
	}
	st.consumedAsLong = true
	st.pendingClicks = 0
	st.longTimer = nil
	gr.mu.Unlock()
	gr.emit(btn, GestureLong)
}

func (gr *GestureRecognizer) onDoubleTimeout(btn Button, seq uint64) {
	gr.mu.Lock()
	st := gr.states[btn]
	if st == nil || st.pressed || st.pressSeq != seq || st.pendingClicks == 0 {
		gr.mu.Unlock()
		return
	}
	st.pendingClicks = 0
	st.doubleTimer = nil
	gr.mu.Unlock()
	gr.emit(btn, GestureClick)
}

func (gr *GestureRecognizer) Reset() {
	gr.mu.Lock()
	defer gr.mu.Unlock()
	for _, st := range gr.states {
		if st.longTimer != nil {
			st.longTimer.Stop()
		}
		if st.doubleTimer != nil {
			st.doubleTimer.Stop()
		}
	}
	gr.states = make(map[Button]*btnState)
}
