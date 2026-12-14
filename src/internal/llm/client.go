package llm

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

// Message represents a single chat turn.
type Message struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

// Profile represents a user-saved AI channel/model configuration inside KRemote's own config.json.
type Profile struct {
	Name     string `json:"name"`
	Handler  string `json:"handler,omitempty"` // "openai" (default), "anthropic", "gemini"
	Endpoint string `json:"endpoint"`
	APIKey   string `json:"api_key"`
	Model    string `json:"model"`
}

// ProfileList tolerates Lua empty tables encoded as "{}" or "null", and always marshals empty slices as "[]".
type ProfileList []Profile

func (l ProfileList) MarshalJSON() ([]byte, error) {
	if len(l) == 0 {
		return []byte("[]"), nil
	}
	return json.Marshal([]Profile(l))
}

func (l *ProfileList) UnmarshalJSON(b []byte) error {
	s := strings.TrimSpace(string(b))
	if s == "" || s == "null" || s == "{}" {
		*l = []Profile{}
		return nil
	}
	var out []Profile
	if err := json.Unmarshal(b, &out); err != nil {
		return err
	}
	if out == nil {
		out = []Profile{}
	}
	*l = out
	return nil
}

// Config holds standalone persistent AI chat settings in KRemote's config.json.
type Config struct {
	Preset       string      `json:"preset"`            // "siliconflow" (default), "deepseek", "openai", "anthropic", "gemini", "custom"
	Handler      string      `json:"handler,omitempty"` // "openai" (default), "anthropic", "gemini"
	Endpoint     string      `json:"endpoint"`
	APIKey       string      `json:"api_key"`
	Model        string      `json:"model"`
	ProxyURL     string      `json:"proxy_url"`
	Temperature  float64     `json:"temperature"`
	MaxTokens    int         `json:"max_tokens"`
	Stream       bool        `json:"stream"`
	SystemPrompt string      `json:"system_prompt,omitempty"`
	Profiles     ProfileList `json:"profiles"`
}

// ChatRequest is the runtime request sent to Client.Chat.
type ChatRequest struct {
	Handler     string                              `json:"handler"`
	Endpoint    string                              `json:"endpoint"`
	APIKey      string                              `json:"api_key"`
	Model       string                              `json:"model"`
	ProxyURL    string                              `json:"proxy_url"`
	Temperature float64                             `json:"temperature"`
	MaxTokens   int                                 `json:"max_tokens"`
	Stream      bool                                `json:"stream"`
	Messages    []Message                           `json:"messages"`
	OnReasoning func(delta string, totalBytes int) `json:"-"`
}

var certCandidatePaths = []string{
	"/etc/ssl/certs/ca-certificates.crt",
	"/etc/pki/tls/certs/ca-bundle.crt",
	"/etc/ssl/ca-bundle.pem",
	"/etc/ssl/cert.pem",
	"/mnt/us/koreader/data/ca-bundle.crt",
}

// Client performs streaming or non-streaming LLM queries without blocking KOReader's UI thread.
type Client struct {
	CertPaths []string

	caOnce sync.Once
	rootCA *x509.CertPool

	trMu      sync.Mutex
	trProxy   string
	transport *http.Transport
}

func NewClient() *Client {
	return &Client{
		CertPaths: certCandidatePaths,
	}
}

func (c *Client) getRootCAs() *x509.CertPool {
	c.caOnce.Do(func() {
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			pool = x509.NewCertPool()
		}
		for _, p := range c.CertPaths {
			pemData, err := os.ReadFile(p)
			if err == nil && len(pemData) > 0 {
				pool.AppendCertsFromPEM(pemData)
			}
		}
		c.rootCA = pool
	})
	return c.rootCA
}

func (c *Client) getTransport(proxyURL string) (*http.Transport, error) {
	proxyStr := strings.TrimSpace(proxyURL)
	var parsedProxy *url.URL
	if proxyStr != "" {
		var err error
		parsedProxy, err = url.Parse(proxyStr)
		if err != nil {
			return nil, fmt.Errorf("invalid proxy_url %q: %w", proxyStr, err)
		}
	}

	c.trMu.Lock()
	defer c.trMu.Unlock()
	if c.transport != nil && c.trProxy == proxyStr {
		return c.transport, nil
	}
	if c.transport != nil {
		c.transport.CloseIdleConnections()
	}
	tr := &http.Transport{
		TLSClientConfig: &tls.Config{
			RootCAs:    c.getRootCAs(),
			MinVersion: tls.VersionTLS12,
		},
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          4,
		MaxIdleConnsPerHost:   2,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
	if parsedProxy != nil {
		tr.Proxy = http.ProxyURL(parsedProxy)
	}
	c.transport = tr
	c.trProxy = proxyStr
	return tr, nil
}

// NormalizeOpenAIEndpoint appends /v1/chat/completions when a base domain or /v1 root is given.
func NormalizeOpenAIEndpoint(raw string) string {
	ep := strings.TrimSpace(raw)
	if ep == "" {
		return ""
	}
	u, err := url.Parse(ep)
	if err != nil {
		return ep
	}
	p := strings.TrimRight(u.Path, "/")
	switch p {
	case "":
		u.Path = "/v1/chat/completions"
	case "/v1", "/api/v1", "/api/paas/v4", "/compatible-mode/v1":
		u.Path = p + "/chat/completions"
	}
	return u.String()
}

// Chat executes a chat request and invokes onDelta (optional) as streaming chunks arrive, returning the full assistant text.
func (c *Client) Chat(ctx context.Context, req ChatRequest, onDelta func(delta, full string)) (string, error) {
	if len(req.Messages) == 0 {
		return "", errors.New("messages cannot be empty")
	}
	handler := strings.ToLower(strings.TrimSpace(req.Handler))
	if handler == "" {
		epLower := strings.ToLower(req.Endpoint)
		switch {
		case strings.Contains(epLower, "anthropic.com"):
			handler = "anthropic"
		case strings.Contains(epLower, "generativelanguage.googleapis.com") && !strings.Contains(epLower, "/openai"):
			handler = "gemini"
		default:
			handler = "openai"
		}
	}

	switch handler {
	case "anthropic":
		out, err := c.chatAnthropic(ctx, req, onDelta)
		return out, sanitizeLLMError(err, req.APIKey)
	case "gemini":
		out, err := c.chatGemini(ctx, req, onDelta)
		return out, sanitizeLLMError(err, req.APIKey)
	default:
		out, err := c.chatOpenAI(ctx, req, onDelta)
		return out, sanitizeLLMError(err, req.APIKey)
	}
}

func (c *Client) chatOpenAI(ctx context.Context, req ChatRequest, onDelta func(delta, full string)) (string, error) {
	endpoint := NormalizeOpenAIEndpoint(req.Endpoint)
	if endpoint == "" {
		return "", errors.New("AI endpoint is empty")
	}
	model := strings.TrimSpace(req.Model)
	if model == "" {
		return "", errors.New("AI model is empty")
	}

	temp := req.Temperature
	if temp <= 0 {
		temp = 0.7
	}
	maxTok := req.MaxTokens
	if maxTok <= 0 {
		maxTok = 4096
	}

	payload := map[string]any{
		"model":       model,
		"messages":    req.Messages,
		"temperature": temp,
		"max_tokens":  maxTok,
		"stream":      req.Stream,
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}

	tr, err := c.getTransport(req.ProxyURL)
	if err != nil {
		return "", err
	}
	hc := &http.Client{
		Transport: tr,
		Timeout:   120 * time.Second,
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	if req.Stream {
		httpReq.Header.Set("Accept", "text/event-stream, application/json")
		httpReq.Header.Set("Cache-Control", "no-cache")
		// Prevent intermediate proxies and Go's default gzip wrapper from buffering small SSE frames.
		httpReq.Header.Set("Accept-Encoding", "identity")
	}
	if key := strings.TrimSpace(req.APIKey); key != "" {
		httpReq.Header.Set("Authorization", "Bearer "+key)
	}

	resp, err := hc.Do(httpReq)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", fmt.Errorf("AI HTTP %d: %s", resp.StatusCode, summarizeErrorBody(errBytes))
	}

	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	if req.Stream {
		br := bufio.NewReaderSize(resp.Body, 16*1024)
		if isLiveSSEStream(ct, br) {
			return parseOpenAISSE(ctx, br, req.OnReasoning, onDelta)
		}
		// Upstream ignored stream=true and returned a plain JSON object ({...}).
		respBytes, err := io.ReadAll(io.LimitReader(br, 4<<20))
		if err != nil {
			return "", err
		}
		trimmed := bytes.TrimSpace(respBytes)
		text, err := parseOpenAIJSON(trimmed)
		if err != nil {
			return "", err
		}
		if onDelta != nil && text != "" {
			onDelta(text, text)
		}
		return text, nil
	}

	// Non-streaming JSON request.
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return "", err
	}
	trimmed := bytes.TrimSpace(respBytes)
	if bytes.HasPrefix(trimmed, []byte("data:")) {
		return parseOpenAISSE(ctx, bytes.NewReader(trimmed), req.OnReasoning, onDelta)
	}
	text, err := parseOpenAIJSON(trimmed)
	if err != nil {
		return "", err
	}
	if onDelta != nil && text != "" {
		onDelta(text, text)
	}
	return text, nil
}

// isLiveSSEStream detects SSE streams immediately upon the first non-whitespace byte without waiting for EOF,
// even when reverse proxies omit or misreport Content-Type (e.g. text/plain or application/octet-stream).
func isLiveSSEStream(contentType string, br *bufio.Reader) bool {
	if strings.Contains(contentType, "text/event-stream") {
		return true
	}
	for {
		b, err := br.ReadByte()
		if err != nil {
			return false
		}
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			continue
		}
		_ = br.UnreadByte()
		// Plain JSON responses begin with '{' (or '['); SSE streams begin with 'data:', 'event:', 'id:', or ':'.
		return b != '{' && b != '['
	}
}

func parseOpenAIJSON(raw []byte) (string, error) {
	var parsed struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
			Delta struct {
				Content string `json:"content"`
			} `json:"delta"`
			Text string `json:"text"`
		} `json:"choices"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error,omitempty"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", fmt.Errorf("decode AI response: %w", err)
	}
	if parsed.Error != nil && parsed.Error.Message != "" {
		return "", fmt.Errorf("AI error: %s", parsed.Error.Message)
	}
	if len(parsed.Choices) == 0 {
		return "", errors.New("AI returned no choices")
	}
	ch := parsed.Choices[0]
	out := ch.Message.Content
	if out == "" {
		out = ch.Delta.Content
	}
	if out == "" {
		out = ch.Text
	}
	return strings.TrimSpace(out), nil
}

func parseOpenAISSE(
	ctx context.Context,
	r io.Reader,
	onReasoning func(delta string, totalBytes int),
	onDelta func(delta, full string),
) (string, error) {
	br, ok := r.(*bufio.Reader)
	if !ok {
		br = bufio.NewReaderSize(r, 16*1024)
	}

	var full strings.Builder
	reasoningBytes := 0
	for {
		if err := ctx.Err(); err != nil {
			return full.String(), err
		}
		rawLine, readErr := br.ReadString('\n')
		if len(rawLine) > 0 {
			line := strings.TrimSpace(rawLine)
			if line != "" && !strings.HasPrefix(line, ":") && strings.HasPrefix(line, "data:") {
				data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
				if data == "[DONE]" {
					break
				}
				var chunk struct {
					Choices []struct {
						Delta struct {
							Content          string `json:"content"`
							ReasoningContent string `json:"reasoning_content"`
							Reasoning        string `json:"reasoning"`
						} `json:"delta"`
						Message struct {
							Content string `json:"content"`
						} `json:"message"`
					} `json:"choices"`
					Error *struct {
						Message string `json:"message"`
					} `json:"error,omitempty"`
				}
				if err := json.Unmarshal([]byte(data), &chunk); err == nil {
					if chunk.Error != nil && chunk.Error.Message != "" {
						return full.String(), fmt.Errorf("AI stream error: %s", chunk.Error.Message)
					}
					if len(chunk.Choices) > 0 {
						ch := chunk.Choices[0]
						rPiece := ch.Delta.ReasoningContent
						if rPiece == "" {
							rPiece = ch.Delta.Reasoning
						}
						if rPiece != "" {
							reasoningBytes += len(rPiece)
							if onReasoning != nil && full.Len() == 0 {
								onReasoning(rPiece, reasoningBytes)
							}
						}
						piece := ch.Delta.Content
						if piece == "" {
							piece = ch.Message.Content
						}
						if piece != "" {
							full.WriteString(piece)
							if onDelta != nil {
								onDelta(piece, full.String())
							}
						}
					}
				}
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			return strings.TrimSpace(full.String()), readErr
		}
	}
	return strings.TrimSpace(full.String()), nil
}

func (c *Client) chatAnthropic(ctx context.Context, req ChatRequest, onDelta func(delta, full string)) (string, error) {
	endpoint := strings.TrimSpace(req.Endpoint)
	if endpoint == "" {
		endpoint = "https://api.anthropic.com/v1/messages"
	} else if !strings.Contains(endpoint, "/messages") {
		endpoint = strings.TrimRight(endpoint, "/") + "/v1/messages"
	}
	var sysParts []string
	var msgs []Message
	for _, m := range req.Messages {
		if m.Role == "system" {
			if strings.TrimSpace(m.Content) != "" {
				sysParts = append(sysParts, m.Content)
			}
		} else {
			msgs = append(msgs, m)
		}
	}
	maxTok := req.MaxTokens
	if maxTok <= 0 {
		maxTok = 4096
	}
	payload := map[string]any{
		"model":      req.Model,
		"max_tokens": maxTok,
		"messages":   msgs,
		"stream":     req.Stream,
	}
	if len(sysParts) > 0 {
		payload["system"] = strings.Join(sysParts, "\n\n")
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	tr, err := c.getTransport(req.ProxyURL)
	if err != nil {
		return "", err
	}
	hc := &http.Client{Transport: tr, Timeout: 120 * time.Second}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("anthropic-version", "2023-06-01")
	if req.Stream {
		httpReq.Header.Set("Accept", "text/event-stream, application/json")
		httpReq.Header.Set("Cache-Control", "no-cache")
		httpReq.Header.Set("Accept-Encoding", "identity")
	}
	if key := strings.TrimSpace(req.APIKey); key != "" {
		httpReq.Header.Set("x-api-key", key)
	}
	resp, err := hc.Do(httpReq)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", fmt.Errorf("Anthropic HTTP %d: %s", resp.StatusCode, summarizeErrorBody(errBytes))
	}
	if req.Stream {
		br := bufio.NewReaderSize(resp.Body, 16*1024)
		if isLiveSSEStream(strings.ToLower(resp.Header.Get("Content-Type")), br) {
			return parseAnthropicSSE(ctx, br, req.OnReasoning, onDelta)
		}
		respBytes, err := io.ReadAll(io.LimitReader(br, 4<<20))
		if err != nil {
			return "", err
		}
		return parseAnthropicJSON(respBytes, onDelta)
	}
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return "", err
	}
	return parseAnthropicJSON(respBytes, onDelta)
}

func parseAnthropicJSON(respBytes []byte, onDelta func(delta, full string)) (string, error) {
	var parsed struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
	}
	if err := json.Unmarshal(respBytes, &parsed); err != nil {
		return "", err
	}
	var sb strings.Builder
	for _, blk := range parsed.Content {
		if blk.Text != "" {
			sb.WriteString(blk.Text)
		}
	}
	out := strings.TrimSpace(sb.String())
	if onDelta != nil && out != "" {
		onDelta(out, out)
	}
	return out, nil
}

func parseAnthropicSSE(
	ctx context.Context,
	br *bufio.Reader,
	onReasoning func(delta string, totalBytes int),
	onDelta func(delta, full string),
) (string, error) {
	var full strings.Builder
	thinkingBytes := 0
	for {
		if err := ctx.Err(); err != nil {
			return full.String(), err
		}
		rawLine, readErr := br.ReadString('\n')
		if len(rawLine) > 0 {
			line := strings.TrimSpace(rawLine)
			if strings.HasPrefix(line, "data:") {
				data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
				if data == "[DONE]" {
					break
				}
				var ev struct {
					Type  string `json:"type"`
					Delta struct {
						Type     string `json:"type"`
						Text     string `json:"text"`
						Thinking string `json:"thinking"`
					} `json:"delta"`
					Error *struct {
						Message string `json:"message"`
					} `json:"error,omitempty"`
				}
				if json.Unmarshal([]byte(data), &ev) == nil {
					if ev.Error != nil && ev.Error.Message != "" {
						return full.String(), fmt.Errorf("Anthropic stream error: %s", ev.Error.Message)
					}
					if ev.Delta.Thinking != "" {
						thinkingBytes += len(ev.Delta.Thinking)
						if onReasoning != nil && full.Len() == 0 {
							onReasoning(ev.Delta.Thinking, thinkingBytes)
						}
					}
					if ev.Delta.Text != "" {
						full.WriteString(ev.Delta.Text)
						if onDelta != nil {
							onDelta(ev.Delta.Text, full.String())
						}
					}
				}
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			return strings.TrimSpace(full.String()), readErr
		}
	}
	return strings.TrimSpace(full.String()), nil
}

func (c *Client) chatGemini(ctx context.Context, req ChatRequest, onDelta func(delta, full string)) (string, error) {
	model := strings.TrimSpace(req.Model)
	if model == "" {
		model = "gemini-2.5-flash"
	}
	endpoint := strings.TrimSpace(req.Endpoint)
	action := ":generateContent"
	if req.Stream {
		action = ":streamGenerateContent"
	}
	if endpoint == "" || (!strings.Contains(endpoint, ":generateContent") && !strings.Contains(endpoint, ":streamGenerateContent")) {
		base := "https://generativelanguage.googleapis.com/v1beta/models/" + url.PathEscape(model) + action
		if endpoint != "" && strings.HasPrefix(endpoint, "http") && strings.Contains(endpoint, "/models/") {
			base = endpoint
		}
		endpoint = base
	} else if req.Stream && strings.Contains(endpoint, ":generateContent") {
		endpoint = strings.Replace(endpoint, ":generateContent", ":streamGenerateContent", 1)
	}
	if req.Stream && !strings.Contains(endpoint, "alt=sse") {
		sep := "?"
		if strings.Contains(endpoint, "?") {
			sep = "&"
		}
		endpoint = endpoint + sep + "alt=sse"
	}
	if key := strings.TrimSpace(req.APIKey); key != "" && !strings.Contains(endpoint, "key=") {
		sep := "?"
		if strings.Contains(endpoint, "?") {
			sep = "&"
		}
		endpoint = endpoint + sep + "key=" + url.QueryEscape(key)
	}
	var sysParts []string
	var contents []map[string]any
	for _, m := range req.Messages {
		if m.Role == "system" {
			if strings.TrimSpace(m.Content) != "" {
				sysParts = append(sysParts, m.Content)
			}
			continue
		}
		role := "user"
		if m.Role == "assistant" || m.Role == "model" {
			role = "model"
		}
		contents = append(contents, map[string]any{
			"role":  role,
			"parts": []map[string]string{{"text": m.Content}},
		})
	}
	payload := map[string]any{"contents": contents}
	if len(sysParts) > 0 {
		payload["systemInstruction"] = map[string]any{
			"parts": []map[string]string{{"text": strings.Join(sysParts, "\n\n")}},
		}
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	tr, err := c.getTransport(req.ProxyURL)
	if err != nil {
		return "", err
	}
	hc := &http.Client{Transport: tr, Timeout: 120 * time.Second}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	if req.Stream {
		httpReq.Header.Set("Accept", "text/event-stream, application/json")
		httpReq.Header.Set("Cache-Control", "no-cache")
		httpReq.Header.Set("Accept-Encoding", "identity")
	}
	resp, err := hc.Do(httpReq)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", fmt.Errorf("Gemini HTTP %d: %s", resp.StatusCode, summarizeErrorBody(errBytes))
	}
	if req.Stream {
		br := bufio.NewReaderSize(resp.Body, 16*1024)
		if isLiveSSEStream(strings.ToLower(resp.Header.Get("Content-Type")), br) {
			return parseGeminiSSE(ctx, br, req.OnReasoning, onDelta)
		}
		respBytes, err := io.ReadAll(io.LimitReader(br, 4<<20))
		if err != nil {
			return "", err
		}
		return parseGeminiJSON(respBytes, onDelta)
	}
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return "", err
	}
	return parseGeminiJSON(respBytes, onDelta)
}

func parseGeminiJSON(respBytes []byte, onDelta func(delta, full string)) (string, error) {
	var parsed struct {
		Candidates []struct {
			Content struct {
				Parts []struct {
					Text    string `json:"text"`
					Thought bool   `json:"thought,omitempty"`
				} `json:"parts"`
			} `json:"content"`
		} `json:"candidates"`
	}
	if err := json.Unmarshal(respBytes, &parsed); err != nil {
		return "", err
	}
	var sb strings.Builder
	if len(parsed.Candidates) > 0 {
		for _, pt := range parsed.Candidates[0].Content.Parts {
			if !pt.Thought {
				sb.WriteString(pt.Text)
			}
		}
	}
	out := strings.TrimSpace(sb.String())
	if onDelta != nil && out != "" {
		onDelta(out, out)
	}
	return out, nil
}

func parseGeminiSSE(
	ctx context.Context,
	br *bufio.Reader,
	onReasoning func(delta string, totalBytes int),
	onDelta func(delta, full string),
) (string, error) {
	var full strings.Builder
	thoughtBytes := 0
	for {
		if err := ctx.Err(); err != nil {
			return full.String(), err
		}
		rawLine, readErr := br.ReadString('\n')
		if len(rawLine) > 0 {
			line := strings.TrimSpace(rawLine)
			if strings.HasPrefix(line, "data:") {
				data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
				if data == "[DONE]" {
					break
				}
				var chunk struct {
					Candidates []struct {
						Content struct {
							Parts []struct {
								Text    string `json:"text"`
								Thought bool   `json:"thought,omitempty"`
							} `json:"parts"`
						} `json:"content"`
					} `json:"candidates"`
				}
				if json.Unmarshal([]byte(data), &chunk) == nil && len(chunk.Candidates) > 0 {
					for _, pt := range chunk.Candidates[0].Content.Parts {
						if pt.Text == "" {
							continue
						}
						if pt.Thought {
							thoughtBytes += len(pt.Text)
							if onReasoning != nil && full.Len() == 0 {
								onReasoning(pt.Text, thoughtBytes)
							}
							continue
						}
						full.WriteString(pt.Text)
						if onDelta != nil {
							onDelta(pt.Text, full.String())
						}
					}
				}
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			return strings.TrimSpace(full.String()), readErr
		}
	}
	return strings.TrimSpace(full.String()), nil
}

func sanitizeLLMError(err error, apiKey string) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	var uerr *url.Error
	if errors.As(err, &uerr) && uerr.Err != nil {
		err = uerr.Err
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return err
		}
	}
	key := strings.TrimSpace(apiKey)
	msg := err.Error()
	if key != "" && strings.Contains(msg, key) {
		return errors.New(strings.ReplaceAll(msg, key, "***"))
	}
	return err
}

func summarizeErrorBody(raw []byte) string {
	var parsed struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal(raw, &parsed) == nil && parsed.Error.Message != "" {
		return parsed.Error.Message
	}
	msg := strings.TrimSpace(string(raw))
	if len(msg) > 220 {
		msg = msg[:220] + "..."
	}
	return msg
}
