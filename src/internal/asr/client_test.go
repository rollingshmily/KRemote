package asr

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCleanTranscript(t *testing.T) {
	raw := "<|zh|><|NEUTRAL|><|Speech|><|withitn|>帮我解释一下这段话的核心观点。  "
	want := "帮我解释一下这段话的核心观点。"
	if got := CleanTranscript(raw); got != want {
		t.Fatalf("CleanTranscript = %q, want %q", got, want)
	}
}

func TestTranscribeMultipartAndAuth(t *testing.T) {
	var gotAuth, gotModel, gotLang, gotPrompt, gotFilename string
	var gotFileBytes []byte

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		mr, err := r.MultipartReader()
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		for {
			p, err := mr.NextPart()
			if err == io.EOF {
				break
			}
			if err != nil {
				http.Error(w, err.Error(), 400)
				return
			}
			b, _ := io.ReadAll(p)
			switch p.FormName() {
			case "file":
				gotFilename = p.FileName()
				gotFileBytes = b
			case "model":
				gotModel = string(b)
			case "language":
				gotLang = string(b)
			case "prompt":
				gotPrompt = string(b)
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"<|zh|><|NEUTRAL|><|Speech|>这是一条语音笔记"}`))
	}))
	defer srv.Close()

	client := NewClient()
	cfg := Config{
		Preset:   "custom",
		Endpoint: srv.URL,
		APIKey:   "sk-test-123",
		Model:    "FunAudioLLM/SenseVoiceSmall",
		Language: "zh",
		Prompt:   "读书笔记",
	}
	wav := []byte("RIFF\x00\x00\x00\x00WAVEfmt ")
	text, err := client.Transcribe(context.Background(), cfg, wav)
	if err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}
	if text != "这是一条语音笔记" {
		t.Fatalf("got %q", text)
	}
	if gotAuth != "Bearer sk-test-123" || gotModel != "FunAudioLLM/SenseVoiceSmall" || gotLang != "zh" || gotPrompt != "读书笔记" || gotFilename != "voice.wav" || string(gotFileBytes) != string(wav) {
		t.Fatalf("multipart mismatch: auth=%q model=%q lang=%q prompt=%q file=%q", gotAuth, gotModel, gotLang, gotPrompt, gotFilename)
	}
}

func TestTranscribeHTTPError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"message":"invalid api key"}}`))
	}))
	defer srv.Close()

	client := NewClient()
	_, err := client.Transcribe(context.Background(), Config{Endpoint: srv.URL}, []byte("RIFFWAVE"))
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("expected HTTP 401 error, got %v", err)
	}
}

func TestClientTransportReuseAndProxySwitch(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"ok"}`))
	}))
	defer srv.Close()

	client := NewClient()
	defer client.Close()

	cfg := Config{Endpoint: srv.URL}
	if _, err := client.Transcribe(context.Background(), cfg, []byte("RIFFWAVE")); err != nil {
		t.Fatalf("first Transcribe: %v", err)
	}
	client.trMu.Lock()
	firstTr := client.transport
	client.trMu.Unlock()
	if firstTr == nil {
		t.Fatalf("expected cached transport after first Transcribe")
	}

	if _, err := client.Transcribe(context.Background(), cfg, []byte("RIFFWAVE")); err != nil {
		t.Fatalf("second Transcribe: %v", err)
	}
	client.trMu.Lock()
	secondTr := client.transport
	client.trMu.Unlock()
	if secondTr != firstTr {
		t.Fatalf("expected transport pointer reuse, got different instance")
	}

	// Switch proxy URL -> creates new transport
	trProxy, err := client.getTransport("http://127.0.0.1:7890")
	if err != nil {
		t.Fatalf("getTransport with proxy: %v", err)
	}
	if trProxy == firstTr || trProxy.Proxy == nil {
		t.Fatalf("expected new transport with proxy configured")
	}
}

func TestTranscribeEmptyTextAndMissingField(t *testing.T) {
	for _, tc := range []struct {
		body  string
		valid bool
	}{
		{`{"text":""}`, true},
		{`{"text":"<|zh|><|NEUTRAL|>"}`, true},
		{`{"code":123}`, false},
		{`{"text":null}`, false},
		{`{"text":[]}`, false},
	} {
		t.Run(tc.body, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, tc.body) }))
			defer srv.Close()
			c := NewClient()
			defer c.Close()
			text, err := c.Transcribe(context.Background(), Config{Endpoint: srv.URL}, []byte("RIFFWAVE"))
			if text != "" || (err == nil) != tc.valid {
				t.Fatalf("text=%q err=%v", text, err)
			}
		})
	}
}

func TestTranscribeHonorsCallerEndToEndDeadline(t *testing.T) {
	var count atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		count.Add(1)
		io.Copy(io.Discard, r.Body)
		select {
		case <-r.Context().Done():
		case <-time.After(4 * time.Second):
		}
	}))
	defer srv.Close()
	c := NewClient()
	defer c.Close()
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_, err := c.Transcribe(ctx, Config{Endpoint: srv.URL, TimeoutS: 18}, make([]byte, 240<<10))
	if elapsed := time.Since(start); !errors.Is(err, context.DeadlineExceeded) || elapsed > 3*time.Second || count.Load() != 1 {
		t.Fatalf("elapsed=%v attempts=%d err=%v", elapsed, count.Load(), err)
	}
}

func TestTranscribeDoesNotReplayUploadedRequest(t *testing.T) {
	var count atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		count.Add(1)
		io.Copy(io.Discard, r.Body)
		conn, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		conn.Close()
	}))
	defer srv.Close()
	c := NewClient()
	defer c.Close()
	_, err := c.Transcribe(context.Background(), Config{Endpoint: srv.URL}, []byte("RIFFWAVE"))
	if err == nil || count.Load() != 1 {
		t.Fatalf("attempts=%d err=%v", count.Load(), err)
	}
}

func TestTranscribeRetriesConnectionFailure(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"text":"ok"}`)
	}))
	defer srv.Close()
	c := NewClient()
	defer c.Close()
	tr, err := c.getTransport("")
	if err != nil {
		t.Fatal(err)
	}
	var count atomic.Int32
	tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if count.Add(1) == 1 {
			return nil, errors.New("connection temporarily down")
		}
		return (&net.Dialer{}).DialContext(ctx, network, addr)
	}
	got, err := c.Transcribe(context.Background(), Config{Endpoint: srv.URL}, []byte("RIFFWAVE"))
	if err != nil || got != "ok" || count.Load() != 2 {
		t.Fatalf("text=%q attempts=%d err=%v", got, count.Load(), err)
	}
}

func TestTranscribePreservesLongDictationBudget(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		time.Sleep(1100 * time.Millisecond)
		io.WriteString(w, `{"text":"ok"}`)
	}))
	defer srv.Close()
	c := NewClient()
	defer c.Close()
	got, err := c.Transcribe(context.Background(), Config{Endpoint: srv.URL, TimeoutS: 1}, make([]byte, 240<<10))
	if err != nil || got != "ok" {
		t.Fatalf("text=%q err=%v", got, err)
	}
}

func TestTranscribeFilePreservesLongDictationBudget(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		time.Sleep(1150 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"output":{"text":"长录音识别成功"}}`)
	}))
	defer srv.Close()
	c := NewClient()
	defer c.Close()
	got, err := c.Transcribe(context.Background(), Config{
		Preset:   "qwen",
		Endpoint: srv.URL,
		APIKey:   "sk-qwen-test",
		Model:    "qwen-audio-3.1-asr-flash",
		TimeoutS: 1,
	}, make([]byte, 240<<10))
	if err != nil || got != "长录音识别成功" {
		t.Fatalf("file ASR long budget failed: text=%q err=%v", got, err)
	}
}

func TestWarmupPrewarmsIdleConnectionForTranscribe(t *testing.T) {
	var optionsHits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodOptions {
			optionsHits.Add(1)
			w.WriteHeader(http.StatusMethodNotAllowed)
			_, _ = w.Write([]byte(`{"detail":"Method Not Allowed"}`))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"热连接识别成功"}`))
	}))
	defer srv.Close()

	var logs []string
	c := NewClient()
	defer c.Close()
	c.Logf = func(format string, args ...any) {
		logs = append(logs, strings.TrimSpace(format))
	}
	var lastLine string
	c.Logf = func(format string, args ...any) {
		if strings.Contains(format, "reused=") && len(args) >= 2 {
			if reused, ok := args[1].(bool); ok && reused {
				lastLine = "reused=true"
			}
		}
	}

	cfg := Config{Endpoint: srv.URL}
	c.Warmup(context.Background(), cfg)
	// Second immediate Warmup should be throttled
	c.Warmup(context.Background(), cfg)
	if optionsHits.Load() != 1 {
		t.Fatalf("expected throttled Warmup to hit server once, got %d", optionsHits.Load())
	}

	got, err := c.Transcribe(context.Background(), cfg, []byte("RIFFWAVE"))
	if err != nil || got != "热连接识别成功" {
		t.Fatalf("Transcribe after Warmup failed: got=%q err=%v", got, err)
	}
	if lastLine != "reused=true" {
		t.Fatalf("expected Transcribe to reuse warmed connection, got %q", lastLine)
	}
}
