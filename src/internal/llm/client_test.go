package llm

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestNormalizeOpenAIEndpoint(t *testing.T) {
	cases := map[string]string{
		"https://api.siliconflow.cn":                         "https://api.siliconflow.cn/v1/chat/completions",
		"https://api.deepseek.com/v1":                        "https://api.deepseek.com/v1/chat/completions",
		"https://cpa.sinohunk.com/v1/chat/completions":       "https://cpa.sinohunk.com/v1/chat/completions",
		"https://open.bigmodel.cn/api/paas/v4":               "https://open.bigmodel.cn/api/paas/v4/chat/completions",
		"https://dashscope.aliyuncs.com/compatible-mode/v1/": "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
	}
	for in, want := range cases {
		if got := NormalizeOpenAIEndpoint(in); got != want {
			t.Fatalf("NormalizeOpenAIEndpoint(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestChatOpenAISSEStream(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer sk-test" {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"message":"bad key"}}`))
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		chunks := []string{"这段话", "运用了", "对比手法。"}
		for _, ch := range chunks {
			_, _ = fmt.Fprintf(w, "data: {\"choices\":[{\"delta\":{\"content\":%q}}]}\n\n", ch)
			if flusher != nil {
				flusher.Flush()
			}
		}
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	client := NewClient()
	var partials []string
	got, err := client.Chat(context.Background(), ChatRequest{
		Handler:  "openai",
		Endpoint: srv.URL + "/v1/chat/completions",
		APIKey:   "sk-test",
		Model:    "gemini-3.8-flash",
		Stream:   true,
		Messages: []Message{
			{Role: "system", Content: "你是读书助手"},
			{Role: "user", Content: "解释这段话"},
		},
	}, func(_, full string) {
		partials = append(partials, full)
	})
	if err != nil {
		t.Fatalf("Chat stream failed: %v", err)
	}
	if got != "这段话运用了对比手法。" {
		t.Fatalf("unexpected text: %q", got)
	}
	if len(partials) != 3 || partials[2] != "这段话运用了对比手法。" {
		t.Fatalf("unexpected streaming partials: %#v", partials)
	}
}

func TestChatOpenAIJSONFallbackWhenStreamRequested(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"  非流式代理返回正常  "}}]}`))
	}))
	defer srv.Close()

	client := NewClient()
	got, err := client.Chat(context.Background(), ChatRequest{
		Endpoint: srv.URL,
		Model:    "deepseek-v3",
		Stream:   true,
		Messages: []Message{{Role: "user", Content: "你好"}},
	}, nil)
	if err != nil {
		t.Fatalf("Chat JSON fallback failed: %v", err)
	}
	if !strings.Contains(got, "非流式代理返回正常") {
		t.Fatalf("got %q", got)
	}
}

func TestChatOpenAISSEStreamWithMisreportedContentTypeAndReasoning(t *testing.T) {
	// Many OpenAI-compatible proxies (CLIProxyAPI / NewAPI / CDN) stream SSE frames with
	// Content-Type: text/plain or application/octet-stream and emit reasoning_content before content.
	// Verify we stream-parse live (receiving deltas BEFORE the server releases the final chunk),
	// never blocking in io.ReadAll until EOF!
	firstDelivered := make(chan struct{})
	releaseSecond := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Accept-Encoding"); got != "identity" {
			t.Errorf("expected Accept-Encoding: identity for stream, got %q", got)
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		flusher, _ := w.(http.Flusher)

		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"先梳理全书脉络\"}}]}\n\n")
		if flusher != nil {
			flusher.Flush()
		}
		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"第一句，\"}}]}\n\n")
		if flusher != nil {
			flusher.Flush()
		}
		// Block until client actually receives the first content chunk live!
		<-releaseSecond
		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"第二句。\"}}]}\n\n")
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
		if flusher != nil {
			flusher.Flush()
		}
	}))
	defer srv.Close()

	client := NewClient()
	var reasoningSeen int
	var deltas []string
	got, err := client.Chat(context.Background(), ChatRequest{
		Handler:  "openai",
		Endpoint: srv.URL + "/v1/chat/completions",
		APIKey:   "sk-proxy",
		Model:    "gemini-3.8-flash",
		Stream:   true,
		Messages: []Message{{Role: "user", Content: "总结"}},
		OnReasoning: func(_ string, totalBytes int) {
			reasoningSeen = totalBytes
		},
	}, func(delta, full string) {
		deltas = append(deltas, delta)
		if len(deltas) == 1 {
			close(firstDelivered)
			close(releaseSecond)
		}
	})
	if err != nil {
		t.Fatalf("live SSE with text/plain failed: %v", err)
	}
	<-firstDelivered
	if reasoningSeen == 0 {
		t.Fatalf("expected reasoning_content callback to fire")
	}
	if len(deltas) != 2 || got != "第一句，第二句。" {
		t.Fatalf("unexpected live deltas=%#v got=%q", deltas, got)
	}
}

func TestChatSSEInterruptedStreamReturnsErrorAndPartialText(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hj, ok := w.(http.Hijacker)
		if !ok {
			t.Fatal("httptest server does not support Hijacker")
		}
		conn, bufrw, err := hj.Hijack()
		if err != nil {
			t.Fatal(err)
		}
		_, _ = bufrw.WriteString("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
		chunk := "data: {\"choices\":[{\"delta\":{\"content\":\"半截回答\"}}]}\n\n"
		_, _ = fmt.Fprintf(bufrw, "%x\r\n%s\r\n", len(chunk), chunk)
		_ = bufrw.Flush()
		// Abruptly drop TCP connection without sending terminating 0\r\n\r\n chunk!
		_ = conn.Close()
	}))
	defer srv.Close()

	client := NewClient()
	got, err := client.Chat(context.Background(), ChatRequest{
		Handler:  "openai",
		Endpoint: srv.URL + "/v1/chat/completions",
		APIKey:   "sk-test",
		Model:    "deepseek-chat",
		Stream:   true,
		Messages: []Message{{Role: "user", Content: "分析"}},
	}, nil)
	if err == nil {
		t.Fatalf("expected non-nil error on abruptly dropped SSE stream, got nil (text=%q)", got)
	}
	if got != "半截回答" {
		t.Fatalf("expected partial text preserved alongside error, got %q", got)
	}
}

func TestChatGeminiErrorRedactsAPIKey(t *testing.T) {
	secret := "AIzaSySuperSecretKey987654321"
	client := NewClient()
	_, err := client.Chat(context.Background(), ChatRequest{
		Handler:  "gemini",
		Endpoint: "http://127.0.0.1:1/v1beta/models/gemini-2.5-flash:generateContent",
		APIKey:   secret,
		Model:    "gemini-2.5-flash",
		Stream:   true,
		Messages: []Message{{Role: "user", Content: "你好"}},
	}, nil)
	if err == nil {
		t.Fatal("expected connection error to closed port")
	}
	if strings.Contains(err.Error(), secret) {
		t.Fatalf("Gemini error leaked plaintext API key: %v", err)
	}
}
