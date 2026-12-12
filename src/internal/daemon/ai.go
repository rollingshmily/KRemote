package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"kremote/internal/llm"
)

// AIStatusSnapshot reports the current or last async AI conversation turn.
type AIStatusSnapshot struct {
	RequestID      string `json:"request_id,omitempty"`
	State          string `json:"state"` // "idle", "streaming", "done", "error", "cancelled"
	Model          string `json:"model,omitempty"`
	Content        string `json:"content,omitempty"`
	ReasoningBytes int    `json:"reasoning_bytes,omitempty"`
	Error          string `json:"error,omitempty"`
	ElapsedMS      int64  `json:"elapsed_ms"`
}

// AIChatHTTPRequest is sent by KOReader Lua to POST /ai/chat.
type AIChatHTTPRequest struct {
	RequestID   string        `json:"request_id"`
	Handler     string        `json:"handler"`
	Endpoint    string        `json:"endpoint"`
	APIKey      string        `json:"api_key"`
	Model       string        `json:"model"`
	ProxyURL    string        `json:"proxy_url"`
	Temperature float64       `json:"temperature"`
	MaxTokens   int           `json:"max_tokens"`
	Stream      *bool         `json:"stream,omitempty"`
	Messages    []llm.Message `json:"messages"`
}

func (d *Daemon) GetAIStatus() AIStatusSnapshot {
	d.aiMu.Lock()
	defer d.aiMu.Unlock()
	return d.aiStatus
}

func (d *Daemon) CancelAIChat() {
	d.aiMu.Lock()
	cancel := d.aiCancel
	d.aiCancel = nil
	if d.aiStatus.State == "streaming" {
		d.aiStatus.State = "cancelled"
	}
	reqID := d.aiStatus.RequestID
	content := d.aiStatus.Content
	model := d.aiStatus.Model
	d.aiMu.Unlock()

	if cancel != nil {
		cancel()
		d.enqueueKO(func() {
			ctx, c := context.WithTimeout(context.Background(), 1200*time.Millisecond)
			defer c()
			_ = d.koClient().SendAIEvent(ctx, map[string]any{
				"request_id": reqID,
				"state":      "cancelled",
				"model":      model,
				"content":    content,
			})
		})
	}
}

func prepareChat(in AIChatHTTPRequest, cfg Config) (llm.ChatRequest, error) {
	if len(in.Messages) == 0 {
		return llm.ChatRequest{}, errors.New("messages is required")
	}

	chatReq := llm.ChatRequest{
		Handler:     strings.TrimSpace(in.Handler),
		Endpoint:    strings.TrimSpace(in.Endpoint),
		APIKey:      strings.TrimSpace(in.APIKey),
		Model:       strings.TrimSpace(in.Model),
		ProxyURL:    strings.TrimSpace(in.ProxyURL),
		Temperature: in.Temperature,
		MaxTokens:   in.MaxTokens,
		Stream:      cfg.AI.Stream,
		Messages:    in.Messages,
	}
	if in.Stream != nil {
		chatReq.Stream = *in.Stream
	}
	if chatReq.Handler == "" {
		chatReq.Handler = cfg.AI.Handler
	}
	if chatReq.Endpoint == "" {
		chatReq.Endpoint = cfg.AI.Endpoint
	}
	if chatReq.Model == "" {
		chatReq.Model = cfg.AI.Model
	}
	if chatReq.APIKey == "" {
		chatReq.APIKey = strings.TrimSpace(cfg.AI.APIKey)
	}
	// Automatic SiliconFlow API key reuse when AI endpoint targets SiliconFlow and no separate AI key was set.
	if chatReq.APIKey == "" && strings.Contains(strings.ToLower(chatReq.Endpoint), "siliconflow") {
		chatReq.APIKey = strings.TrimSpace(cfg.ASR.APIKey)
	}
	if chatReq.ProxyURL == "" {
		chatReq.ProxyURL = strings.TrimSpace(cfg.AI.ProxyURL)
	}
	if chatReq.ProxyURL == "" {
		chatReq.ProxyURL = strings.TrimSpace(cfg.ASR.ProxyURL)
	}
	if chatReq.Temperature <= 0 {
		chatReq.Temperature = cfg.AI.Temperature
	}
	if chatReq.MaxTokens <= 0 {
		chatReq.MaxTokens = cfg.AI.MaxTokens
	}
	if chatReq.Endpoint == "" {
		return llm.ChatRequest{}, errors.New("未配置 AI 接口地址（请在 KRemote「AI 对话」面板配置）")
	}
	if chatReq.APIKey == "" && !strings.HasPrefix(strings.ToLower(chatReq.Endpoint), "http://127.") && !strings.HasPrefix(strings.ToLower(chatReq.Endpoint), "http://192.168.") && !strings.HasPrefix(strings.ToLower(chatReq.Endpoint), "http://10.") {
		return llm.ChatRequest{}, errors.New("未配置 AI API Key（请在 KRemote「AI 对话」填写密钥）")
	}

	return chatReq, nil
}

func (d *Daemon) StartAIChat(in AIChatHTTPRequest) (string, error) {
	chatReq, err := prepareChat(in, d.GetConfig())
	if err != nil {
		return "", err
	}
	d.aiMu.Lock()
	if d.aiCancel != nil {
		d.aiCancel()
		d.aiCancel = nil
	}
	d.aiSeq++
	reqID := strings.TrimSpace(in.RequestID)
	if reqID == "" {
		reqID = fmt.Sprintf("ai-%d", d.aiSeq)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 125*time.Second)
	d.aiCancel = cancel
	d.aiStatus = AIStatusSnapshot{
		RequestID: reqID,
		State:     "streaming",
		Model:     chatReq.Model,
		Content:   "",
	}
	mySeq := d.aiSeq
	d.aiMu.Unlock()

	d.logger.Logf("[AI] Query start id=%s model=%s stream=%v msgs=%d", reqID, chatReq.Model, chatReq.Stream, len(chatReq.Messages))

	go func() {
		defer cancel()
		started := time.Now()
		var lastPush time.Time
		pushedFirstReasoning := false
		pushedFirstChunk := false
		streamingPushPending := false
		pushCount := 0

		pushEvent := func(state, text string, reasoningBytes int, errStr string, force bool) {
			elapsed := time.Since(started).Milliseconds()
			d.aiMu.Lock()
			if d.aiSeq != mySeq {
				d.aiMu.Unlock()
				return
			}
			d.aiStatus.State = state
			d.aiStatus.Content = text
			if reasoningBytes > d.aiStatus.ReasoningBytes {
				d.aiStatus.ReasoningBytes = reasoningBytes
			}
			curReasoning := d.aiStatus.ReasoningBytes
			d.aiStatus.Error = errStr
			d.aiStatus.ElapsedMS = elapsed
			if state != "streaming" {
				d.aiCancel = nil
			}

			if state == "streaming" {
				if !pushedFirstChunk && strings.TrimSpace(text) != "" {
					pushedFirstChunk = true
					force = true
					d.logger.Logf("[AI] First token id=%s (%dms)", reqID, elapsed)
				} else if !pushedFirstReasoning && text == "" && curReasoning > 0 {
					pushedFirstReasoning = true
					force = true
					d.logger.Logf("[AI] First reasoning token id=%s (%dms)", reqID, elapsed)
				}
				// Fast 260ms cadence while filling Page 1 (<1500 bytes) for visible live typing on E-Ink;
				// relax to 700ms once Page 1 is full (or 1200ms during pure reasoning).
				minGap := 260 * time.Millisecond
				if text == "" {
					minGap = 1200 * time.Millisecond
				} else if len(text) >= 1500 {
					minGap = 700 * time.Millisecond
				}
				if !force && time.Since(lastPush) < minGap {
					d.aiMu.Unlock()
					return
				}
				if streamingPushPending {
					// Coalesce: the queued worker will read the freshest d.aiStatus snapshot.
					d.aiMu.Unlock()
					return
				}
				streamingPushPending = true
				lastPush = time.Now()
				pushCount++
				d.aiMu.Unlock()

				d.enqueueKO(func() {
					d.aiMu.Lock()
					streamingPushPending = false
					if d.aiSeq != mySeq || d.aiStatus.State != "streaming" {
						d.aiMu.Unlock()
						return
					}
					snap := d.aiStatus
					d.aiMu.Unlock()

					payload := map[string]any{
						"request_id":      snap.RequestID,
						"state":           "streaming",
						"model":           snap.Model,
						"content":         snap.Content,
						"reasoning_bytes": snap.ReasoningBytes,
						"elapsed_ms":      snap.ElapsedMS,
					}
					koCtx, koCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
					defer koCancel()
					_ = d.koClient().SendAIEvent(koCtx, payload)
				})
				return
			}

			lastPush = time.Now()
			pushCount++
			d.aiMu.Unlock()

			payload := map[string]any{
				"request_id":      reqID,
				"state":           state,
				"model":           chatReq.Model,
				"content":         text,
				"reasoning_bytes": curReasoning,
				"error":           errStr,
				"elapsed_ms":      elapsed,
			}
			d.enqueueKO(func() {
				koCtx, koCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
				defer koCancel()
				_ = d.koClient().SendAIEvent(koCtx, payload)
			})
		}

		chatReq.OnReasoning = func(_ string, totalBytes int) {
			pushEvent("streaming", "", totalBytes, "", false)
		}

		if d.LLMClient == nil {
			d.LLMClient = llm.NewClient()
		}
		reply, err := d.LLMClient.Chat(ctx, chatReq, func(_, full string) {
			pushEvent("streaming", full, 0, "", false)
		})
		if errors.Is(ctx.Err(), context.Canceled) {
			d.logger.Logf("[AI] Cancelled id=%s", reqID)
			return
		}
		if err != nil {
			d.logger.Logf("[AI] Error id=%s (%dms): %v", reqID, time.Since(started).Milliseconds(), err)
			pushEvent("error", reply, 0, err.Error(), true)
			return
		}
		d.logger.Logf("[AI] Done id=%s (%dms, %d bytes, pushes=%d)", reqID, time.Since(started).Milliseconds(), len(reply), pushCount)
		pushEvent("done", reply, 0, "", true)
	}()

	return reqID, nil
}

func (d *Daemon) handleAIChat(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req AIChatHTTPRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	reqID, err := d.StartAIChat(req)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "request_id": reqID})
}

func (d *Daemon) handleAICancel(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	d.CancelAIChat()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (d *Daemon) handleAIStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	writeJSON(w, http.StatusOK, d.GetAIStatus())
}

func (d *Daemon) TestAI(ctx context.Context) (string, string, int64, error) {
	cfg := d.GetConfig()
	ep := strings.TrimSpace(cfg.AI.Endpoint)
	key := strings.TrimSpace(cfg.AI.APIKey)
	if key == "" && strings.Contains(strings.ToLower(ep), "siliconflow") {
		key = strings.TrimSpace(cfg.ASR.APIKey)
	}
	proxy := strings.TrimSpace(cfg.AI.ProxyURL)
	if proxy == "" {
		proxy = strings.TrimSpace(cfg.ASR.ProxyURL)
	}
	req := llm.ChatRequest{
		Handler:     cfg.AI.Handler,
		Endpoint:    ep,
		APIKey:      key,
		Model:       cfg.AI.Model,
		ProxyURL:    proxy,
		Temperature: 0.2,
		MaxTokens:   32,
		Stream:      false,
		Messages: []llm.Message{
			{Role: "user", Content: "请只回复“OK”两个字母。"},
		},
	}
	if d.LLMClient == nil {
		d.LLMClient = llm.NewClient()
	}
	start := time.Now()
	reply, err := d.LLMClient.Chat(ctx, req, nil)
	elapsed := time.Since(start).Milliseconds()
	return reply, cfg.AI.Model, elapsed, err
}

func (d *Daemon) handleTestAI(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	if isAsyncReq(r) {
		seq, ok := d.tryBeginAsyncTask("test_ai", "正在测试 KRemote AI 对话接口连通性...")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 22*time.Second)
			defer cancel()
			_, model, elapsedMS, err := d.TestAI(ctx)
			if err != nil {
				d.finishAsyncTask(seq, false, "AI 接口测试失败: "+err.Error())
				return
			}
			d.finishAsyncTask(seq, true, fmt.Sprintf("AI 接口连通正常 (%s) · 耗时 %d ms", model, elapsedMS))
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 22*time.Second)
	defer cancel()
	reply, model, elapsedMS, err := d.TestAI(ctx)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error(), "elapsed_ms": elapsedMS})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "reply": reply, "model": model, "elapsed_ms": elapsedMS})
}
