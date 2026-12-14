package daemon

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"kremote/internal/llm"
)

func TestAIChatAsyncStreamAndDispatcherPush(t *testing.T) {
	llmSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		for _, piece := range []string{"核心观点：", "自由与秩序。"} {
			_, _ = fmt.Fprintf(w, "data: {\"choices\":[{\"delta\":{\"content\":%q}}]}\n\n", piece)
			if flusher != nil {
				flusher.Flush()
			}
		}
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer llmSrv.Close()

	koEvents := make(chan string, 16)
	koSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(r.Body)
		select {
		case koEvents <- r.Method + " " + r.URL.Path + " " + buf.String():
		default:
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("OK"))
	}))
	defer koSrv.Close()

	koAddr := strings.TrimPrefix(koSrv.URL, "http://")
	cfg := DefaultConfig(t.TempDir())
	cfg.KOReaderAddr = koAddr
	cfg.KeyMap["ok:long"] = `DispatcherJSON:{"ai_xray":true}`
	d := NewDaemon("v0.2.0-test", "", cfg)
	go d.koWorker()
	defer close(d.stopReconnCh)

	apiSrv := httptest.NewServer(d.buildHTTPHandler())
	defer apiSrv.Close()

	// 1. Verify Dispatcher spec uses POST /koreader/dispatcher without slash-splitting corruption
	if err := d.TriggerMappedAction("ok", "long"); err != nil {
		t.Fatalf("TriggerMappedAction DispatcherJSON failed: %v", err)
	}
	select {
	case ev := <-koEvents:
		if !strings.HasPrefix(ev, "POST /koreader/dispatcher ") || !strings.Contains(ev, `ai_xray`) {
			t.Fatalf("unexpected dispatcher packet: %s", ev)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for dispatcher packet")
	}

	// 2. Verify POST /ai/chat returns immediately and pushes final done event to KOReader
	reqBody, _ := json.Marshal(AIChatHTTPRequest{
		RequestID: "req-42",
		Endpoint:  llmSrv.URL,
		APIKey:    "sk-test",
		Model:     "gemini-3.8-flash",
		Messages:  []llm.Message{{Role: "user", Content: "总结本章"}},
	})
	resp, err := http.Post(apiSrv.URL+"/ai/chat", "application/json", bytes.NewReader(reqBody))
	if err != nil {
		t.Fatalf("POST /ai/chat failed: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", resp.StatusCode)
	}

	deadline := time.Now().Add(3 * time.Second)
	var sawDonePush bool
	for time.Now().Before(deadline) {
		select {
		case ev := <-koEvents:
			if strings.HasPrefix(ev, "POST /koreader/ai/event ") && strings.Contains(ev, `"state":"done"`) && strings.Contains(ev, "核心观点：自由与秩序。") {
				sawDonePush = true
			}
		case <-time.After(40 * time.Millisecond):
		}
		if sawDonePush && d.GetAIStatus().State == "done" {
			break
		}
	}
	if !sawDonePush || d.GetAIStatus().Content != "核心观点：自由与秩序。" {
		t.Fatalf("AI chat did not complete cleanly: sawDone=%v status=%+v", sawDonePush, d.GetAIStatus())
	}
}

func TestConfigV2KeyMapMigration(t *testing.T) {
	legacyJSON := `{
		"key_map": {
			"down:click": "GotoViewRel/1",
			"up:click": "GotoViewRel/-1",
			"mute:click": "FullRefresh",
			"input:click": "KRemoteVoicePrompt"
		}
	}`
	var cfg Config
	if err := json.Unmarshal([]byte(legacyJSON), &cfg); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	cfg = cfg.WithDefaults(t.TempDir())
	if cfg.KeyMap["input:click"] != "KRemoteToggleCursor" || cfg.KeyMap["mute:click"] != "KRemoteNextHighlight" || cfg.KeyMap["mute:long"] != "KRemotePrevHighlight" || cfg.KeyMap["down:click"] != "KRemoteNextHighlight" || cfg.KeyMap["up:click"] != "KRemotePrevHighlight" || cfg.KeyMapVersion != 5 {
		t.Fatalf("v1->v5 migration failed: %+v (ver=%d)", cfg.KeyMap, cfg.KeyMapVersion)
	}

	// v2 -> v5: old defaults upgrade cleanly to KRemoteNextHighlight / KRemotePrevHighlight
	v2JSON := `{
		"key_map_version": 2,
		"key_map": {
			"down:click": "GotoViewRel/1",
			"up:click": "GotoViewRel/-1",
			"mute:click": "KRemoteNextHighlight",
			"mute:long": "KRemoteInspectHighlight"
		}
	}`
	var cfgV2 Config
	if err := json.Unmarshal([]byte(v2JSON), &cfgV2); err != nil {
		t.Fatalf("unmarshal v2: %v", err)
	}
	cfgV2 = cfgV2.WithDefaults(t.TempDir())
	if cfgV2.KeyMap["mute:long"] != "KRemotePrevHighlight" || cfgV2.KeyMap["down:click"] != "KRemoteNextHighlight" || cfgV2.KeyMap["up:click"] != "KRemotePrevHighlight" || cfgV2.KeyMapVersion != 5 {
		t.Fatalf("v2->v5 migration failed: %+v (ver=%d)", cfgV2.KeyMap, cfgV2.KeyMapVersion)
	}

	// v3 -> v5: custom user bindings on down:click / mute:long must NEVER be overwritten
	customV3JSON := `{
		"key_map_version": 3,
		"key_map": {
			"down:click": "ShowToc",
			"up:click": "GotoViewRel/-1",
			"mute:click": "KRemoteNextHighlight",
			"mute:long": "FullRefresh"
		}
	}`
	var cfgCustom Config
	if err := json.Unmarshal([]byte(customV3JSON), &cfgCustom); err != nil {
		t.Fatalf("unmarshal custom v3: %v", err)
	}
	cfgCustom = cfgCustom.WithDefaults(t.TempDir())
	if cfgCustom.KeyMap["down:click"] != "ShowToc" || cfgCustom.KeyMap["up:click"] != "KRemotePrevHighlight" || cfgCustom.KeyMap["mute:long"] != "FullRefresh" || cfgCustom.KeyMapVersion != 5 {
		t.Fatalf("custom down:click/mute:long must be preserved while default up:click upgrades: %+v (ver=%d)", cfgCustom.KeyMap, cfgCustom.KeyMapVersion)
	}

	// v4 -> v5: unmodified default input:click ("Dispatcher:toggle_bookmark") upgrades to KRemoteToggleCursor
	v4DefaultJSON := `{"key_map_version":4,"key_map":{"input:click":"Dispatcher:toggle_bookmark","input:long":"Screenshot"}}`
	var cfgV4 Config
	if err := json.Unmarshal([]byte(v4DefaultJSON), &cfgV4); err != nil {
		t.Fatalf("unmarshal v4: %v", err)
	}
	cfgV4 = cfgV4.WithDefaults(t.TempDir())
	if cfgV4.KeyMap["input:click"] != "KRemoteToggleCursor" || cfgV4.KeyMap["input:long"] != "Screenshot" || cfgV4.KeyMapVersion != 5 {
		t.Fatalf("v4->v5 input:click migration failed: %+v (ver=%d)", cfgV4.KeyMap, cfgV4.KeyMapVersion)
	}

	// Verify AI ProfileList tolerates Lua rapidjson "{}" empty table and never marshals nil as "null"
	luaCfgJSON := `{"ai":{"preset":"siliconflow","profiles":{}}}`
	var cfg2 Config
	if err := json.Unmarshal([]byte(luaCfgJSON), &cfg2); err != nil {
		t.Fatalf("unmarshal Lua empty table profiles failed: %v", err)
	}
	rawOut, err := json.Marshal(cfg2.WithDefaults(t.TempDir()))
	if err != nil || !strings.Contains(string(rawOut), `"profiles":[]`) {
		t.Fatalf("expected profiles:[], got %s (err=%v)", string(rawOut), err)
	}
}

func TestReadingChatWithoutDaemon(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Messages []llm.Message `json:"messages"`
		}
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil || len(in.Messages) != 3 || in.Messages[2].Content != "再说说" {
			t.Errorf("wrong conversation: %+v, %v", in, err)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"第一句\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"。\"}}]}\n\ndata: [DONE]\n\n")
	}))
	defer srv.Close()
	stream := true
	input, _ := json.Marshal(AIChatHTTPRequest{RequestID: "r1", Endpoint: srv.URL, Handler: "openai", Model: "demo", Stream: &stream,
		Messages: []llm.Message{{Role: "user", Content: "开头"}, {Role: "assistant", Content: "回答"}, {Role: "user", Content: "再说说"}}})
	var output bytes.Buffer
	RunReadingChat(bytes.NewReader(input), &output)
	dec := json.NewDecoder(&output)
	var first, final AIStatusSnapshot
	if dec.Decode(&first) != nil || first.State != "streaming" || first.RequestID != "r1" {
		t.Fatalf("first: %+v", first)
	}
	if dec.Decode(&final) != nil || final.State != "done" || final.Content != "第一句。" {
		t.Fatalf("final: %+v", final)
	}
}

func TestReadingChatFailsWithoutConfiguration(t *testing.T) {
	for _, input := range []string{"{", "{}", `{"messages":[{"role":"user","content":"private-book"}],"endpoint":"https://example.invalid"}`} {
		var output bytes.Buffer
		RunReadingChat(strings.NewReader(input), &output)
		var event AIStatusSnapshot
		if json.Unmarshal(output.Bytes(), &event) != nil || event.State != "error" || event.Error == "" || strings.Contains(output.String(), "private-book") {
			t.Fatalf("unexpected failure event: %q", output.String())
		}
	}
}

func TestReadingAINeverBorrowsSpeechSettings(t *testing.T) {
	cfg := DefaultConfig(t.TempDir())
	cfg.ASR.APIKey = "speech-secret"
	cfg.ASR.ProxyURL = "http://127.0.0.1:7890"
	in := AIChatHTTPRequest{Messages: []llm.Message{{Role: "user", Content: "test"}}}
	if _, err := prepareChat(in, cfg); err == nil || !strings.Contains(err.Error(), "API Key") {
		t.Fatal("missing AI key must not fall back to ASR", err)
	}
	cfg.AI.APIKey = "reading-secret"
	r, err := prepareChat(in, cfg)
	if err != nil || r.APIKey != "reading-secret" || r.ProxyURL != "" || r.Endpoint != cfg.AI.Endpoint || r.Model != cfg.AI.Model {
		t.Fatal("speech config contaminated reading AI")
	}
	cfg.AI.ProxyURL = "http://127.0.0.1:9898"
	r, err = prepareChat(in, cfg)
	if err != nil || r.ProxyURL != cfg.AI.ProxyURL {
		t.Fatal("independent AI proxy ignored")
	}
}
