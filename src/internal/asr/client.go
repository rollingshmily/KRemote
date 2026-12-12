package asr

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Preset identifies a preconfigured OpenAI-compatible ASR endpoint.
type Preset struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Endpoint string `json:"endpoint"`
	Model    string `json:"model"`
}

var Presets = []Preset{
	{
		ID:       "siliconflow",
		Name:     "硅基流动 SiliconFlow (SenseVoiceSmall)",
		Endpoint: "https://api.siliconflow.cn/v1/audio/transcriptions",
		Model:    "FunAudioLLM/SenseVoiceSmall",
	},
	{
		ID:       "groq",
		Name:     "Groq (Whisper Large v3 Turbo)",
		Endpoint: "https://api.groq.com/openai/v1/audio/transcriptions",
		Model:    "whisper-large-v3-turbo",
	},
	{
		ID:       "openai",
		Name:     "OpenAI (gpt-4o-mini-transcribe)",
		Endpoint: "https://api.openai.com/v1/audio/transcriptions",
		Model:    "gpt-4o-mini-transcribe",
	},
	{
		ID:       "custom",
		Name:     "自定义 / 局域网 Whisper / FunASR",
		Endpoint: "http://192.168.1.100:8080/v1/audio/transcriptions",
		Model:    "whisper-1",
	},
}

func FindPreset(id string) (Preset, bool) {
	for _, p := range Presets {
		if p.ID == id {
			return p, true
		}
	}
	return Preset{}, false
}

// Config configures the speech-to-text HTTP client.
type Config struct {
	Preset   string `json:"preset"`
	Endpoint string `json:"endpoint"`
	APIKey   string `json:"api_key"`
	Model    string `json:"model"`
	Language string `json:"language"`
	Prompt   string `json:"prompt"`
	ProxyURL string `json:"proxy_url"`
	TimeoutS int    `json:"timeout_s"`
}

// Client sends WAV audio clips to an OpenAI-compatible transcription API.
type Client struct {
	Logf         func(string, ...any)
	extraCAPaths []string

	caOnce  sync.Once
	rootCAs *x509.CertPool

	trMu       sync.Mutex
	transport  *http.Transport
	trProxy    string
	warmMu     sync.Mutex
	lastWarmAt time.Time
	lastWarmEP string
}

func NewClient() *Client {
	return &Client{
		extraCAPaths: []string{
			"/mnt/us/koreader/data/ca-bundle.crt",
			"/mnt/us/koreader/data/curl-ca-bundle.crt",
			"/etc/ssl/certs/ca-certificates.crt",
		},
	}
}

func (c *Client) Close() {
	c.trMu.Lock()
	tr := c.transport
	c.transport = nil
	c.trProxy = ""
	c.trMu.Unlock()
	if tr != nil {
		tr.CloseIdleConnections()
	}
}

func (c *Client) getRootCAs() *x509.CertPool {
	c.caOnce.Do(func() {
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			pool = x509.NewCertPool()
		}
		for _, p := range c.extraCAPaths {
			if pemData, err := os.ReadFile(p); err == nil {
				pool.AppendCertsFromPEM(pemData)
			}
		}
		c.rootCAs = pool
	})
	return c.rootCAs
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
		DialContext: (&net.Dialer{
			Timeout:   4 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		TLSClientConfig: &tls.Config{
			RootCAs:    c.getRootCAs(),
			MinVersion: tls.VersionTLS12,
		},
		// HTTP/1.1 only: a stale/half-dead HTTP/2 connection on Kindle Wi-Fi (power-save / BT coexistence)
		// can hang a large voice upload until "awaiting headers" timeout.
		ForceAttemptHTTP2:     false,
		ResponseHeaderTimeout: 0,
		MaxIdleConns:          4,
		MaxIdleConnsPerHost:   2,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   6 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
	if parsedProxy != nil {
		tr.Proxy = http.ProxyURL(parsedProxy)
	}
	c.transport = tr
	c.trProxy = proxyStr
	return tr, nil
}

var senseVoiceTagRe = regexp.MustCompile(`<\|[^|>]+\|>`)

// CleanTranscript strips SenseVoice metadata tags (e.g. <|zh|><|NEUTRAL|><|Speech|>) and extra whitespace.
func CleanTranscript(s string) string {
	cleaned := senseVoiceTagRe.ReplaceAllString(s, "")
	return strings.TrimSpace(cleaned)
}

func resolveEndpointAndModel(cfg Config) (endpoint, model string) {
	endpoint = strings.TrimSpace(cfg.Endpoint)
	model = strings.TrimSpace(cfg.Model)
	if p, ok := FindPreset(cfg.Preset); ok {
		if endpoint == "" {
			endpoint = p.Endpoint
		}
		if model == "" {
			model = p.Model
		}
	}
	return endpoint, model
}

// Warmup pre-establishes an idle HTTP/1.1 TCP+TLS connection to the configured ASR host while the user
// is still speaking. When recording finishes, WAV upload reuses the warm connection immediately instead
// of performing cold DNS/SYN/TLS handshakes amid 2.4 GHz Bluetooth teardown traffic.
func (c *Client) Warmup(ctx context.Context, cfg Config) {
	endpoint, _ := resolveEndpointAndModel(cfg)
	if endpoint == "" {
		return
	}
	c.warmMu.Lock()
	if c.lastWarmEP == endpoint && time.Since(c.lastWarmAt) < 25*time.Second {
		c.warmMu.Unlock()
		return
	}
	c.lastWarmEP = endpoint
	c.lastWarmAt = time.Now()
	c.warmMu.Unlock()

	tr, err := c.getTransport(cfg.ProxyURL)
	if err != nil {
		return
	}
	wctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(wctx, http.MethodOptions, endpoint, nil)
	if err != nil {
		return
	}
	hc := &http.Client{Transport: tr, Timeout: 5 * time.Second}
	resp, err := hc.Do(req)
	if err != nil || resp == nil {
		return
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	_ = resp.Body.Close()
}

func (c *Client) Transcribe(ctx context.Context, cfg Config, wavData []byte) (string, error) {
	endpoint, model := resolveEndpointAndModel(cfg)
	if endpoint == "" {
		return "", errors.New("ASR endpoint is empty")
	}
	if len(wavData) == 0 {
		return "", errors.New("WAV audio data is empty")
	}

	var body bytes.Buffer
	writer := multipart.NewWriter(&body)

	part, err := writer.CreateFormFile("file", "voice.wav")
	if err != nil {
		return "", err
	}
	if _, err := part.Write(wavData); err != nil {
		return "", err
	}
	if model != "" {
		_ = writer.WriteField("model", model)
	}
	isSiliconFlow := strings.EqualFold(cfg.Preset, "siliconflow") || strings.Contains(strings.ToLower(endpoint), "siliconflow")
	if !isSiliconFlow {
		if lang := strings.TrimSpace(cfg.Language); lang != "" && !strings.EqualFold(lang, "auto") {
			_ = writer.WriteField("language", lang)
		}
		if prompt := strings.TrimSpace(cfg.Prompt); prompt != "" {
			_ = writer.WriteField("prompt", prompt)
		}
		_ = writer.WriteField("response_format", "json")
	}
	if err := writer.Close(); err != nil {
		return "", err
	}

	payload := body.Bytes()
	tr, err := c.getTransport(cfg.ProxyURL)
	if err != nil {
		return "", err
	}

	var resp *http.Response
	// The caller can set a shorter overall deadline for interactive input.
	// Keep the size-dependent upload allowance for long dictation on Kindle Wi-Fi.
	timeout := time.Duration(cfg.TimeoutS) * time.Second
	if timeout <= 0 {
		timeout = 18 * time.Second
	}
	if adaptive := 15*time.Second + time.Duration(len(payload)/6000)*time.Second; adaptive > timeout {
		timeout = adaptive
	}
	if timeout > 90*time.Second {
		timeout = 90 * time.Second
	}
	hc := &http.Client{Transport: tr, Timeout: timeout}
	for attempt := 1; attempt <= 2; attempt++ {
		if attempt > 1 {
			tr.CloseIdleConnections()
		}
		// HTTP tracing callbacks can run concurrently, including after Do returns.
		start := time.Now()
		var mu sync.Mutex
		var connAt, sentAt, firstByteAt time.Time
		var wroteHeaders, reused bool
		trace := &httptrace.ClientTrace{
			GotConn: func(info httptrace.GotConnInfo) {
				mu.Lock()
				connAt = time.Now()
				reused = info.Reused
				mu.Unlock()
			},
			WroteHeaders: func() {
				mu.Lock()
				wroteHeaders = true
				mu.Unlock()
			},
			WroteRequest: func(info httptrace.WroteRequestInfo) {
				if info.Err == nil {
					mu.Lock()
					sentAt = time.Now()
					mu.Unlock()
				}
			},
			GotFirstResponseByte: func() {
				mu.Lock()
				firstByteAt = time.Now()
				mu.Unlock()
			},
		}
		attemptCtx := httptrace.WithClientTrace(ctx, trace)
		req, rerr := http.NewRequestWithContext(attemptCtx, http.MethodPost, endpoint, bytes.NewReader(payload))
		if rerr != nil {
			return "", rerr
		}
		req.Header.Set("Content-Type", writer.FormDataContentType())
		if key := strings.TrimSpace(cfg.APIKey); key != "" {
			req.Header.Set("Authorization", "Bearer "+key)
		}
		resp, err = hc.Do(req)
		mu.Lock()
		connected, uploaded, firstByte, attemptedPost, reusedConn := connAt, sentAt, firstByteAt, wroteHeaders, reused
		mu.Unlock()
		if c.Logf != nil {
			c.Logf("[ASR] attempt=%d reused=%t connect_ms=%d upload_ms=%d response_wait_ms=%d elapsed_ms=%d",
				attempt, reusedConn, phaseMilliseconds(start, connected), phaseMilliseconds(connected, uploaded), phaseMilliseconds(uploaded, firstByte), time.Since(start).Milliseconds())
		}
		// Once headers have gone out, an interrupted POST might already be under
		// recognition. Only retry failures establishing the connection.
		if err == nil || attemptedPost || ctx.Err() != nil {
			break
		}
	}
	if err != nil {
		return "", err
	}
	if resp == nil {
		return "", errors.New("ASR request failed")
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := strings.TrimSpace(string(respBytes))
		if len(msg) > 200 {
			msg = msg[:200] + "..."
		}
		return "", fmt.Errorf("ASR HTTP %d: %s", resp.StatusCode, msg)
	}

	var parsed struct {
		Text  *string `json:"text"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error,omitempty"`
	}
	if err := json.Unmarshal(respBytes, &parsed); err == nil {
		if parsed.Error != nil && parsed.Error.Message != "" {
			return "", fmt.Errorf("ASR API error: %s", parsed.Error.Message)
		}
		if parsed.Text == nil {
			return "", errors.New("语音识别接口响应缺少 text 字段")
		}
		return CleanTranscript(*parsed.Text), nil
	}

	if strings.HasPrefix(strings.ToLower(resp.Header.Get("Content-Type")), "application/json") || bytes.HasPrefix(bytes.TrimSpace(respBytes), []byte("{")) {
		return "", errors.New("语音识别接口返回了不支持的 JSON 格式")
	}

	// Fallback if local Whisper server returns plain text
	return CleanTranscript(string(respBytes)), nil
}

// -1 denotes a phase that did not finish (or an early response during upload).
func phaseMilliseconds(start, end time.Time) int64 {
	if start.IsZero() || end.IsZero() || end.Before(start) {
		return -1
	}
	return end.Sub(start).Milliseconds()
}
