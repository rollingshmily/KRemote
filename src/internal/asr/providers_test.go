package asr

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"kremote/internal/g9n9n"
)

func TestPresetsMatchPlugin(t *testing.T) {
	if len(Presets) != 6 {
		t.Fatalf("unexpected preset count: %d", len(Presets))
	}
	for _, id := range []string{"groq", "openai", "tencent_flash", "tencent_live", "qwen_live", "qwen3", "qwen3_live", "paraformer", "wechat", "doubao_file"} {
		if _, ok := FindPreset(id); ok {
			t.Fatalf("removed speech preset %q still available", id)
		}
	}
	b, err := os.ReadFile("../../../koreader/kremote.koplugin/kremote_lib/asr_profiles.lua")
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range append(append([]Preset{}, Presets...), extraRoutes...) {
		endpoint, model := resolveEndpointAndModel(Config{Preset: p.ID})
		if endpoint != p.Endpoint || model != p.Model {
			t.Errorf("missing route defaults for %s", p.ID)
		}
		row := fmt.Sprintf(`key = "%s", full = "%s", endpoint = "%s", model = "%s"`, p.ID, p.Name, p.Endpoint, p.Model)
		if !bytes.Contains(b, []byte(row)) {
			t.Errorf("missing preset %s", p.ID)
		}
	}
}

func TestConfigSwitch(t *testing.T) {
	cfg := Config{Preset: "siliconflow", APIKey: "private", Endpoint: "old", Profiles: map[string]Config{"tencent": {APIKey: "previous"}}}
	if err := json.Unmarshal([]byte(`{"preset":"qwen","profiles":{"siliconflow":{"api_key":"private"}}}`), &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.APIKey != "" || cfg.Endpoint != "" || cfg.Profiles["siliconflow"].APIKey != "private" || len(cfg.Profiles) != 1 {
		t.Fatal("merged credentials")
	}
	if err := json.Unmarshal([]byte(`{"model":"new","profiles":{"tencent":{"app_id":"a"}}}`), &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Model != "new" || cfg.Preset != "qwen" || len(cfg.Profiles) != 1 || cfg.Profiles["tencent"].AppID != "a" {
		t.Fatal("replacement profiles not saved")
	}
}

func TestFileProtocols(t *testing.T) {
	wav := g9n9n.EncodeWAV(make([]int16, 8000), 16000)
	for _, id := range []string{"custom", "tencent", "tencent_flash", "qwen", "qwen3", "wechat", "doubao_file"} {
		t.Run(id, func(t *testing.T) {
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "POST" {
					t.Errorf("method %s", r.Method)
				}
				switch id {
				case "custom":
					f, _, err := r.FormFile("file")
					if err != nil {
						t.Error(err)
						return
					}
					defer f.Close()
					if r.URL.Path != "/v1/audio/transcriptions" || r.FormValue("model") != "whisper-1" || r.FormValue("prompt") != "提示" || r.Header.Get("Authorization") != "Bearer key" {
						t.Error("wrong custom transcript request")
					}
					fmt.Fprint(w, `{"text":"好"}`)
				case "qwen3":
					var req struct {
						Model    string
						Messages []struct {
							Role    string
							Content json.RawMessage
						}
						Options struct{ Language string } `json:"asr_options"`
					}
					if json.NewDecoder(r.Body).Decode(&req) != nil || req.Model != "qwen3-asr-flash" || req.Options.Language != "zh" || r.Header.Get("Authorization") != "Bearer key" ||
						len(req.Messages) != 2 || req.Messages[0].Role != "system" || string(req.Messages[0].Content) != `"书名"` || req.Messages[1].Role != "user" || !bytes.Contains(req.Messages[1].Content, []byte("data:audio/wav;base64,"+b64(wav))) {
						t.Error("invalid Qwen 3 upload")
					}
					fmt.Fprint(w, `{"choices":[{"message":{"content":"好"}}]}`)
				case "qwen":
					var req struct {
						Model string
						Input struct {
							Messages []struct {
								Role    string
								Content []struct {
									Type, Text string
									Audio      struct{ Data string } `json:"input_audio"`
								}
							}
						}
						Parameters struct {
							Format string
							Rate   string   `json:"sample_rate"`
							Hints  []string `json:"language_hints"`
						}
					}
					if json.NewDecoder(r.Body).Decode(&req) != nil || req.Model != "qwen-audio-3.1-asr-flash" || req.Parameters.Format != "wav" || req.Parameters.Rate != "16000" || strings.Join(req.Parameters.Hints, ",") != "zh" || r.Header.Get("Authorization") != "Bearer key" {
						t.Error("invalid Qwen 3.1 parameters")
					}
					msg := req.Input.Messages
					if len(msg) != 2 || len(msg[0].Content) != 1 || msg[0].Content[0].Type != "input_text" || msg[0].Content[0].Text != "书名" || len(msg[1].Content) != 1 || msg[1].Content[0].Audio.Data != "data:audio/wav;base64,"+b64(wav) {
						t.Error("qwen input")
					}
					fmt.Fprint(w, `{"output":{"sentence":{"text":"好"},"text":"好"}}`)
				case "tencent":
					var req struct {
						Data           []byte
						DataLen        int
						EngSerViceType string
					}
					if !strings.HasPrefix(r.Header.Get("Authorization"), "TC3-HMAC-SHA256 Credential=id/") || r.Header.Get("X-TC-Action") != "SentenceRecognition" || json.NewDecoder(r.Body).Decode(&req) != nil || req.EngSerViceType != "16k_zh" || req.DataLen != len(wav) || !bytes.Equal(req.Data, wav) {
						t.Error("tencent input")
					}
					fmt.Fprint(w, `{"Response":{"Result":"好"}}`)
				case "tencent_flash":
					raw, _ := io.ReadAll(r.Body)
					if !bytes.Equal(raw, wav) || r.URL.Path != "/123" || r.Header.Get("Authorization") != tencentSign("key", "POST"+r.Host+r.RequestURI) {
						t.Error("flash input")
					}
					fmt.Fprint(w, `{"code":0,"flash_result":[{"text":"好"}]}`)
				case "wechat":
					if r.URL.Path == "/stable_token" {
						fmt.Fprint(w, `{"access_token":"wx"}`)
						return
					}
					if r.URL.Query().Get("access_token") != "wx" || r.URL.Query().Get("voice_id") == "" {
						t.Error("wx auth")
					}
					switch r.URL.Path {
					case "/media/voice/addvoicetorecofortext":
						f, _, err := r.FormFile("media")
						if err != nil {
							t.Error(err)
							return
						}
						defer f.Close()
						mp, _ := io.ReadAll(f)
						if len(mp) < 100 || mp[0] != 255 || mp[1]&0xfe != 0xf2 {
							t.Error("expected MPEG2 layer III")
						}
						fmt.Fprint(w, `{"errcode":0}`)
					case "/media/voice/queryrecoresultfortext":
						fmt.Fprint(w, `{"result":"好"}`)
					default:
						t.Error("wx path")
					}
				case "doubao_file":
					if r.URL.Path == "/upload" {
						b, _ := io.ReadAll(r.Body)
						if !bytes.Equal(b, wav) || r.Header.Get("X-Api-Key") != "" {
							t.Error("bad relay request")
						}
						fmt.Fprint(w, `{"url":"https://example.test/clip"}`)
						return
					}
					if r.Header.Get("X-Api-Key") != "key" || r.Header.Get("X-Api-Resource-Id") != "volc.seedasr.auc" {
						t.Error("bad auth")
					}
					w.Header().Set("X-Api-Status-Code", "20000000")
					if r.URL.Path == "/submit" {
						fmt.Fprint(w, "{}")
						return
					}
					if r.URL.Path != "/query" {
						t.Error("unexpected query URL")
					}
					fmt.Fprint(w, `{"result":{"text":"好"}}`)
				}
			}))
			defer srv.Close()
			c := NewClient()
			defer c.Close()
			c.getRootCAs().AddCert(srv.Certificate())
			cfg := Config{Preset: id, Endpoint: srv.URL + "/", AppID: "123", APIKey: "key", SecretID: "id"}
			switch id {
			case "qwen", "qwen3":
				cfg.Language, cfg.Prompt = "zh", "书名"
			case "custom":
				cfg.Endpoint += "v1/"
				cfg.Prompt = "提示"
			case "wechat":
				cfg.Endpoint += "media/voice/"
			case "doubao_file":
				cfg.UploadURL = srv.URL + "/upload"
				cfg.Endpoint += "submit"
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			text, err := c.Transcribe(ctx, cfg, wav)
			if err != nil || text != "好" {
				t.Fatalf("transcribe: %q, %v", text, err)
			}
		})
	}
}

func TestProviderValidation(t *testing.T) {
	c := NewClient()
	defer c.Close()
	wav := g9n9n.EncodeWAV(make([]int16, 60*16000+1), 16000)
	for _, cfg := range []Config{{Preset: "custom"}, {Preset: "xfyun", APIKey: "key"}, {Preset: "tencent", APIKey: "key", SecretID: "id"}, {Preset: "doubao_file", APIKey: "key"}} {
		if _, err := c.Transcribe(context.Background(), cfg, wav); err == nil {
			t.Errorf("%s unexpectedly accepted", cfg.Preset)
		}
	}
}

func TestXFYunSignature(t *testing.T) {
	ep, _, err := liveURL(Config{Preset: "xfyun", Endpoint: "wss://iat-api.xfyun.cn/v2/iat", SecretID: "a", APIKey: "b"}, "", time.Unix(1000, 0))
	if err != nil {
		t.Fatal(err)
	}
	req, _ := http.NewRequest("GET", ep, nil)
	data, _ := base64.StdEncoding.DecodeString(req.URL.Query().Get("authorization"))
	if !strings.Contains(string(data), `api_key="a"`) || !strings.Contains(string(data), `signature="`+b64(mac([]byte("b"), "host: iat-api.xfyun.cn\ndate: Thu, 01 Jan 1970 00:16:40 GMT\nGET /v2/iat HTTP/1.1"))) {
		t.Fatal("invalid authorization")
	}
}

func TestNarrowbandRemote(t *testing.T) {
	samples := []int16{-32768, -32768, 0, 32000, 32000}
	want := g9n9n.EncodeWAV([]int16{-32768, -32768, -32768, -32768, -16384, 0, 16000, 32000, 32000, 32000}, 16000)
	if !bytes.Equal(normalizeWAV(g9n9n.EncodeWAV(samples, 8000)), want) {
		t.Fatal("incorrect 8k WAV conversion")
	}
	s := Stream{doubleRate: true, frameBytes: 8, frames: make(chan []byte, 2)}
	s.Push(samples[:2])
	s.Push(samples[2:])
	if len(s.frames) != 2 {
		t.Fatal("frame size")
	}
	got := append(<-s.frames, <-s.frames...)
	got = append(got, s.pending...)
	if !bytes.Equal(got, want[44:]) {
		t.Fatal("stream and file conversions differ")
	}
}

type localTransport func(*http.Request) (*http.Response, error)

func (f localTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestTencentAutomaticRoute(t *testing.T) {
	cfg := Config{Preset: "tencent", AppID: "42", SecretID: "id", APIKey: "private", Model: "16k_zh", Endpoint: tencentSentenceURL}
	for _, tc := range []struct {
		rate, n int
		flash   bool
	}{
		{16000, 1, false}, {16000, 60*16000 - 1, false}, {16000, 60 * 16000, false}, {16000, 60*16000 + 1, true},
		{8000, 60 * 8000, false}, {8000, 60*8000 + 1, true}, {16000, 120 * 16000, true},
	} {
		wav := normalizeWAV(g9n9n.EncodeWAV(make([]int16, tc.n), tc.rate))
		calls := 0
		hc := &http.Client{Transport: localTransport(func(req *http.Request) (*http.Response, error) {
			calls++
			body := `{"Response":{"Result":"一句话"}}`
			if tc.flash {
				if req.URL.Host != "asr.cloud.tencent.com" || req.URL.Path != "/asr/flash/v1/42" || req.URL.Query().Get("engine_type") != "16k_zh" || req.Header.Get("X-TC-Action") != "" {
					t.Fatal("wrong flash route")
				}
				body = `{"code":0,"flash_result":[{"text":"极速版"}]}`
			} else if req.URL.String() != tencentSentenceURL || req.Header.Get("X-TC-Action") != "SentenceRecognition" {
				t.Fatal("wrong sentence route")
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
		})}
		text, err := tencentFile(context.Background(), hc, cfg, wav)
		if err != nil || calls != 1 || (text == "极速版") != tc.flash {
			t.Fatalf("%+v: %s %v calls=%d", tc, text, err, calls)
		}
	}
	if cfg.Preset != "tencent" || cfg.Endpoint != tencentSentenceURL {
		t.Fatal("file request changed persistent config")
	}
	cfg.AppID = ""
	if _, err := tencentRoute(cfg, g9n9n.EncodeWAV(make([]int16, 960001), 16000)); err == nil || !strings.Contains(err.Error(), "AppID") {
		t.Fatal("missing long-recording credentials")
	}
	if _, err := tencentRoute(cfg, g9n9n.EncodeWAV([]int16{1}, 16000)); err != nil {
		t.Fatal("short legacy recordings must still work")
	}
	if err := json.Unmarshal([]byte(`{"preset":"tencent_flash","endpoint":"https://asr.cloud.tencent.com/asr/flash/v1/","app_id":"42","api_key":"secret"}`), &cfg); err != nil || cfg.Preset != "tencent" || cfg.Endpoint != tencentSentenceURL || cfg.AppID != "42" || cfg.APIKey != "secret" {
		t.Fatal("old Flash credential migration", err)
	}
}

func TestUpgradeQwen31(t *testing.T) {
	var cfg Config
	if err := json.Unmarshal([]byte(`{"preset":"qwen_live","model":"qwen3-asr-flash-realtime","endpoint":"wss://dashscope.aliyuncs.com/api-ws/v1/realtime","api_key":"active","profiles":{"qwen":{"preset":"qwen","model":"qwen3-asr-flash","endpoint":"https://ws-demo.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/chat/completions","api_key":"inactive"},"custom":{"preset":"custom","model":"qwen3-asr-flash","endpoint":"https://private.example/path"}}}`), &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Model != "qwen-audio-3.1-asr-flash-streaming" || cfg.Endpoint != "wss://dashscope.aliyuncs.com/api-ws/v1/inference" || cfg.APIKey != "active" {
		t.Fatal("failed to upgrade live config")
	}
	if s := cfg.Profiles["qwen"]; s.Model != "qwen-audio-3.1-asr-flash" || s.Endpoint != "https://ws-demo.cn-beijing.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation" || s.APIKey != "inactive" {
		t.Fatal("failed to upgrade saved file config")
	}
	if s := cfg.Profiles["custom"]; s.Model != "qwen3-asr-flash" || s.Endpoint != "https://private.example/path" {
		t.Fatal("changed custom profile")
	}
}

func TestExplicitQwen3Selection(t *testing.T) {
	for _, id := range []string{"qwen3", "qwen3_live"} {
		p, _ := findRoute(id)
		raw := asJSON(object{"preset": id, "endpoint": p.Endpoint, "model": p.Model})
		var c Config
		if err := json.Unmarshal(raw, &c); err != nil || c.Model != p.Model || c.Endpoint != p.Endpoint || c.Preset != id || c.Live() != (id == "qwen3_live") {
			t.Errorf("failed to restore %s: %v", id, err)
		}
	}
}
