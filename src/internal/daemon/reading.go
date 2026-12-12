// Copyright (c) 2026 rollingshmily
// SPDX-License-Identifier: AGPL-3.0-only

package daemon

import (
	"context"
	"encoding/json"
	"io"
	"time"

	"kremote/internal/llm"
)

// RunReadingChat handles one request without starting the Bluetooth daemon,
// opening a control port, reading pairing keys or persisting book content.
// KOReader passes the resolved provider and messages over a private pipe.
func RunReadingChat(input io.Reader, output io.Writer) {
	enc := json.NewEncoder(output)
	var in AIChatHTTPRequest
	if err := json.NewDecoder(input).Decode(&in); err != nil {
		_ = enc.Encode(AIStatusSnapshot{State: "error", Error: "无法读取提问内容"})
		return
	}
	snap := AIStatusSnapshot{RequestID: in.RequestID, Model: in.Model, State: "streaming"}
	req, err := prepareChat(in, Config{})
	if err != nil {
		snap.State, snap.Error = "error", err.Error()
		_ = enc.Encode(snap)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 125*time.Second)
	defer cancel()
	start := time.Now()
	var last time.Time
	emit := func() {
		snap.ElapsedMS = time.Since(start).Milliseconds()
		if enc.Encode(snap) != nil {
			cancel()
		}
		last = time.Now()
	}
	req.OnReasoning = func(_ string, n int) {
		snap.ReasoningBytes = n
		if time.Since(last) > time.Second {
			emit()
		}
	}
	answer, err := llm.NewClient().Chat(ctx, req, func(_, text string) {
		first := snap.Content == ""
		snap.Content = text
		if first || time.Since(last) >= 350*time.Millisecond {
			emit()
		}
	})
	snap.State = "done"
	if answer != "" {
		snap.Content = answer
	}
	if err != nil {
		snap.State, snap.Error = "error", err.Error()
	}
	emit()
}
