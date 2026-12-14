package asr

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"kremote/internal/g9n9n"
)

func TestSpeechDiagnostics(t *testing.T) {
	const private = "private-credential"
	for _, tc := range []struct {
		name, preset         string
		status               int
		first, failure, want string
	}{
		{"Qwen3Session", "qwen3_live", 0, `{"type":"session.created"}`, `{"code":"AllocationQuota.FreeTierOnly","message":"private-credential"}`, "免费额度"},
		{"Qwen3Stream", "qwen3_live", 0, `{"type":"session.updated"}`, `{"type":"conversation.item.input_audio_transcription.failed","error":{"code":"insufficient_quota"}}`, "可用额度"},
		{"Qwen3HTTP", "qwen3", 403, "", `{"error":{"code":"AllocationQuota.FreeTierOnly"}}`, "免费额度"},
		{"QwenSession", "qwen_live", 0, "", `{"code":"AllocationQuota.FreeTierOnly","message":"private-credential"}`, "免费额度"},
		{"QwenStream", "qwen_live", 0, `{"header":{"event":"task-started"}}`, `{"type":"error","error":{"code":"insufficient_quota"}}`, "可用额度"},
		{"Paraformer", "paraformer", 0, `{"header":{"event":"task-started"}}`, `{"header":{"event":"task-failed","error_code":"AllocationQuota.FreeTierOnly"}}`, "免费额度"},
		{"ParaformerDenied", "paraformer", 0, "", `{"header":{"event":"task-failed","error_code":"InvalidApiKey"}}`, "密钥无效"},
		{"QwenHTTP", "qwen", 403, "", `{"error":{"code":"AllocationQuota.FreeTierOnly","message":"private-credential"}}`, "免费额度"},
		{"QwenHTTPWorkspace", "qwen", 403, "", `{"error":{"code":"insufficient_quota"}}`, "可用额度"},
		{"QwenNoEcho", "qwen_live", 0, "", `{"code":"private-credential","message":"private-credential"}`, "百炼"},
		{"XFYunDaily", "xfyun", 0, "", `{"code":11201}`, "当日调用上限"},
		{"XFYunRate", "xfyun", 0, "", `{"code":11202}`, "每秒请求过多"},
		{"XFYunLicense", "xfyun", 0, "", `{"code":11200}`, "授权"},
		{"XFYunExpired", "xfyun", 0, "", `{"code":11203}`, "已过期"},
		{"TencentLive", "tencent_live", 0, "", `{"code":4004}`, "实时识别资源包已用完"},
		{"TencentLiveDebt", "tencent_live", 0, `{"code":0}`, `{"code":4005}`, "账号欠费"},
		{"TencentSentence", "tencent", 200, "", `{"Response":{"Error":{"Code":"FailedOperation.UserHasNoFreeAmount"}}}`, "一句话识别资源包已用完"},
		{"TencentFlash", "tencent_flash", 200, "", `{"code":4004}`, "极速版资源包已用完"},
		{"XFYunKey", "xfyun", 401, "", `{"message":"HMAC signature cannot be verified: apikey not found"}`, "填反"},
		{"XFYunSecret", "xfyun", 401, "", `{"message":"HMAC signature does not match"}`, "签名不匹配"},
		{"XFYunClock", "xfyun", 403, "", `{"message":"a valid date or x-date header is required"}`, "时间"},
		{"XFYunNoEcho", "xfyun", 401, "", `{"message":"private-credential"}`, "401"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.status != 0 {
					w.WriteHeader(tc.status)
					io.WriteString(w, tc.failure)
					return
				}
				ws, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer ws.Close()
				ws.SetReadDeadline(time.Now().Add(3 * time.Second))
				if tc.preset != "tencent_live" {
					if _, _, err = ws.ReadMessage(); err != nil {
						t.Error(err)
						return
					}
				}
				if tc.first != "" {
					ws.WriteMessage(websocket.TextMessage, []byte(tc.first))
				}
				ws.WriteMessage(websocket.TextMessage, []byte(tc.failure))
				// Keep the socket open until the client processes the error.
				for {
					if _, _, err = ws.ReadMessage(); err != nil {
						return
					}
				}
			}))
			defer srv.Close()
			c := NewClient()
			defer c.Close()
			c.getRootCAs().AddCert(srv.Certificate())
			var logs strings.Builder
			c.Logf = func(format string, args ...any) { fmt.Fprintf(&logs, format, args...) }
			cfg := Config{Preset: tc.preset, APIKey: private, SecretID: private, AppID: "test", Endpoint: srv.URL + "/"}
			if cfg.Live() {
				cfg.Endpoint = "wss" + strings.TrimPrefix(srv.URL, "https") + "/"
			}
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			_, err := c.Transcribe(ctx, cfg, g9n9n.EncodeWAV(make([]int16, 1600), 16000))
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, err)
			}
			if strings.Contains(err.Error()+logs.String(), private) {
				t.Error("exposed server message or credentials")
			}
			if tc.preset == "paraformer" && !strings.Contains(logs.String(), "task_id=") {
				t.Error("missing task id")
			}
		})
	}
}
