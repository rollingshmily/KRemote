package asr

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestLiveBeforeRelease(t *testing.T) {
	for _, id := range []string{"qwen_live", "qwen3_live", "paraformer", "tencent_live", "xfyun", "doubao"} {
		t.Run(id, func(t *testing.T) {
			first := make(chan struct{}, 1)
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				u := websocket.Upgrader{}
				ws, err := u.Upgrade(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer ws.Close()
				ws.SetReadDeadline(time.Now().Add(5 * time.Second))
				send := func(s string) {
					if err := ws.WriteMessage(websocket.TextMessage, []byte(s)); err != nil {
						t.Error(err)
					}
				}
				switch id {
				case "tencent_live":
					if r.URL.Query().Get("signature") == "" || r.URL.Query().Get("voice_format") != "1" {
						t.Error("unsigned")
					}
					send(`{"code":0}`)
				case "xfyun":
					if r.URL.Query().Get("authorization") == "" {
						t.Error("unsigned")
					}
				case "qwen3_live":
					if r.URL.Query().Get("model") != "qwen3-asr-flash-realtime" || r.Header.Get("Authorization") != "Bearer key" || r.Header.Get("OpenAI-Beta") != "realtime=v1" {
						t.Error("unexpected Qwen 3 URL or headers")
					}
					send(`{"type":"session.created"}`)
				case "qwen_live", "paraformer":
					if r.URL.Query().Has("model") || r.Header.Get("Authorization") != "Bearer key" {
						t.Error("unexpected DashScope authentication or URL")
					}
				case "doubao":
					if r.Header.Get("X-Api-Resource-Id") != "volc.seedasr.sauc.duration" {
						t.Error("resource")
					}
				}
				committed := false
				total := 0
				for {
					kind, b, err := ws.ReadMessage()
					if err != nil {
						t.Error(err)
						return
					}
					var event struct {
						Type    string
						Audio   []byte
						Session struct {
							Format string                    `json:"input_audio_format"`
							Rate   int                       `json:"sample_rate"`
							VAD    json.RawMessage           `json:"turn_detection"`
							ASR    struct{ Language string } `json:"input_audio_transcription"`
						}
						Data struct {
							Status int
							Audio  []byte
						}
						Header  struct{ Action string }
						Payload struct {
							Model      string
							Parameters struct {
								Format string
								Rate   int `json:"sample_rate"`
							}
						}
					}
					if kind == websocket.TextMessage && json.Unmarshal(b, &event) != nil {
						t.Error("invalid frame")
						return
					}
					done := false
					switch id {
					case "qwen3_live":
						switch event.Type {
						case "session.update":
							if event.Session.Rate != 16000 || event.Session.Format != "pcm" || string(event.Session.VAD) != "null" || event.Session.ASR.Language != "zh" {
								t.Error("wrong realtime settings")
							}
							send(`{"type":"session.updated"}`)
							continue
						case "input_audio_buffer.append":
							if committed {
								t.Error("appended audio after commit")
							}
							total += len(event.Audio)
						case "input_audio_buffer.commit":
							committed = true
							continue
						case "session.finish":
							if !committed {
								t.Error("missing commit")
							}
							send(`{"type":"conversation.item.input_audio_transcription.text","transcript":"临时"}`)
							send(`{"type":"conversation.item.input_audio_transcription.completed","transcript":"结果"}`)
							send(`{"type":"session.finished"}`)
							done = true
						default:
							t.Error("unexpected Qwen 3 frame")
							return
						}
					case "qwen_live", "paraformer":
						switch event.Header.Action {
						case "run-task":
							route, _ := findRoute(id)
							if event.Payload.Model != route.Model || event.Payload.Parameters.Format != "pcm" || event.Payload.Parameters.Rate != 16000 {
								t.Error("invalid DashScope task")
							}
							send(`{"header":{"event":"task-started"}}`)
							continue
						case "finish-task":
							send(`{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"临时","sentence_end":false}}}}`)
							send(`{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"心跳","heartbeat":true,"sentence_end":true}}}}`)
							send(`{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"结果","sentence_end":true}}}}`)
							send(`{"header":{"event":"task-finished"}}`)
							done = true
						default:
							if kind != websocket.BinaryMessage {
								t.Error("expected binary audio")
							}
							total += len(b)
						}
					case "tencent_live":
						if event.Type == "end" {
							send(`{"code":0,"result":{"slice_type":1,"voice_text_str":"临时"}}`)
							send(`{"code":0,"result":{"slice_type":2,"voice_text_str":"结果"}}`)
							send(`{"code":0,"final":1}`)
							done = true
						} else {
							total += len(b)
						}
					case "xfyun":
						if event.Data.Status == 2 {
							send(`{"code":0,"data":{"status":2,"result":{"ws":[{"cw":[{"w":"结"},{"w":"节"}]},{"cw":[{"w":"果"}]}]}}}`)
							done = true
						} else {
							total += len(event.Data.Audio)
						}
					case "doubao":
						if len(b) < 8 || int(binary.BigEndian.Uint32(b[4:])) != len(b)-8 {
							t.Error("volc frame")
							return
						}
						if b[1] == 0x10 {
							continue
						}
						total += len(b) - 8
						if b[1] == 0x22 {
							payload := []byte(`{"result":{"text":"结果"}}`)
							frame := binary.BigEndian.AppendUint32([]byte{0x11, 0x93, 0x10, 0, 255, 255, 255, 255}, uint32(len(payload)))
							ws.WriteMessage(websocket.BinaryMessage, append(frame, payload...))
							done = true
						}
					}
					if done {
						if total != 6502 {
							t.Errorf("%s bytes: %d", id, total)
						}
						return
					}
					select {
					case first <- struct{}{}:
					default:
					}
				}
			}))
			defer srv.Close()
			c := NewClient()
			defer c.Close()
			c.getRootCAs().AddCert(srv.Certificate())
			cfg := Config{Preset: id, Endpoint: "wss" + strings.TrimPrefix(srv.URL, "https") + "/", APIKey: "key", SecretID: "id", AppID: "123", Language: "zh"}
			s := c.Start(cfg, 16000)
			defer s.Abort()
			s.Push(make([]int16, 3200))
			select {
			case <-first:
			case result := <-s.done:
				t.Fatal(result.err)
			case <-time.After(4 * time.Second):
				t.Fatal("did not stream while recording")
			}
			s.Push(make([]int16, 51))
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			text, err := s.Finish(ctx)
			if err != nil || text != "结果" {
				t.Fatalf("transcribe: %q, %v", text, err)
			}
		})
	}
}

func TestVolcRejectsTruncatedFrames(t *testing.T) {
	for _, bad := range [][]byte{nil, {0x11, 0x93, 0x10, 0, 1, 1, 1, 1}, {0x11, 0x90, 0x10, 0, 0, 0, 0, 5, '{'}} {
		if _, _, err := volcResponse(bad); err == nil {
			t.Fatal("accepted corrupt packet")
		}
	}
}
