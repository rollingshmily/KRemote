package asr

import (
	"bytes"
	"compress/gzip"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

type wire struct {
	conn *websocket.Conn
	cfg  Config
	id   string
}

func (w wire) task(action string) object {
	return object{"action": action, "task_id": w.id, "streaming": "duplex"}
}

// Qwen 3 uses JSON session events. Qwen 3.1 uses native DashScope tasks.
type qwen3Event struct {
	bailianStatus
	Type, Transcript string
}

func (e qwen3Event) failure() error {
	if code := e.code(); code != "" || e.Type == "error" || e.Type == "conversation.item.input_audio_transcription.failed" {
		return bailianError(code, 0)
	}
	return nil
}

func (w wire) begin() error {
	cfg := w.cfg
	lang := cfg.Language
	switch cfg.Preset {
	case "qwen3_live":
		settings := object{"modalities": []string{"text"}, "input_audio_format": "pcm", "sample_rate": 16000, "turn_detection": nil}
		if lang != "" && lang != "auto" {
			settings["input_audio_transcription"] = object{"language": lang}
		}
		if err := w.conn.WriteJSON(object{"event_id": uid(), "type": "session.update", "session": settings}); err != nil {
			return err
		}
	case "paraformer", "qwen_live":
		params := object{"format": "pcm", "sample_rate": 16000}
		if lang != "" && lang != "auto" {
			params["language_hints"] = []string{lang}
		}
		payload := object{"task_group": "audio", "task": "asr", "function": "recognition", "model": cfg.Model, "parameters": params, "input": object{}}
		if err := w.conn.WriteJSON(object{"header": w.task("run-task"), "payload": payload}); err != nil {
			return err
		}
	case "doubao":
		request := object{"model_name": "bigmodel", "enable_itn": true, "enable_punc": true, "result_type": "full"}
		if cfg.Prompt != "" {
			var words []object
			for _, word := range strings.FieldsFunc(cfg.Prompt, func(r rune) bool { return r == ',' || r == '，' || r == '\n' }) {
				if s := strings.TrimSpace(word); s != "" {
					words = append(words, object{"word": s})
				}
			}
			request["corpus"] = object{"context": string(asJSON(object{"hotwords": words}))}
		}
		audio := object{"format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1}
		return w.volc(0x10, 0x10, asJSON(object{"user": object{"uid": "kremote"}, "audio": audio, "request": request}))
	case "xfyun":
		return nil
	}
	// Wait for acknowledgement before sending binary audio or input events.
	w.conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	defer w.conn.SetReadDeadline(time.Time{})
	if cfg.Preset == "tencent_live" {
		var event struct{ Code *int }
		if err := w.conn.ReadJSON(&event); err != nil || event.Code == nil {
			return errors.New("腾讯云未确认连接")
		}
		if *event.Code != 0 {
			return tencentError("实时识别", fmt.Sprint(*event.Code))
		}
		return nil
	}
	if cfg.Preset == "qwen3_live" {
		for {
			var e qwen3Event
			if err := w.conn.ReadJSON(&e); err != nil {
				return errors.New("百炼未确认连接，请检查网络及接口地址")
			}
			if err := e.failure(); err != nil {
				return err
			}
			switch e.Type {
			case "session.created":
				continue
			case "session.updated":
				return nil
			default:
				return errors.New("千问 3 未确认实时识别参数")
			}
		}
	}
	var event struct {
		bailianStatus
		Header struct {
			Event string
			Error string `json:"error_code"`
		}
	}
	if err := w.conn.ReadJSON(&event); err != nil {
		return errors.New("百炼未确认连接，请检查网络及接口地址")
	}
	if code := event.code(); code != "" {
		return bailianError(code, 0)
	}
	if event.Header.Event != "task-started" {
		return bailianError(event.Header.Error, 0)
	}
	return nil
}

func (w wire) audio(b []byte, first bool) error {
	switch w.cfg.Preset {
	case "qwen3_live":
		return w.conn.WriteJSON(object{"event_id": uid(), "type": "input_audio_buffer.append", "audio": b64(b)})
	case "doubao":
		return w.volc(0x20, 0, b)
	case "xfyun":
		data := object{"status": 1, "format": "audio/L16;rate=16000", "encoding": "raw", "audio": b64(b)}
		msg := object{"data": data}
		if first {
			lang := "zh_cn"
			if strings.HasPrefix(w.cfg.Language, "en") {
				lang = "en_us"
			}
			data["status"] = 0
			msg["common"] = object{"app_id": w.cfg.AppID}
			msg["business"] = object{"language": lang, "domain": w.cfg.Model, "accent": "mandarin", "eos": 10000}
		}
		return w.conn.WriteJSON(msg)
	default:
		return w.conn.WriteMessage(websocket.BinaryMessage, b)
	}
}

func (w wire) end() error {
	switch w.cfg.Preset {
	case "qwen3_live":
		if err := w.conn.WriteJSON(object{"event_id": uid(), "type": "input_audio_buffer.commit"}); err != nil {
			return err
		}
		return w.conn.WriteJSON(object{"event_id": uid(), "type": "session.finish"})
	case "paraformer", "qwen_live":
		return w.conn.WriteJSON(object{"header": w.task("finish-task"), "payload": object{"input": object{}}})
	case "doubao":
		return w.volc(0x22, 0, nil)
	case "xfyun":
		return w.conn.WriteJSON(object{"data": object{"status": 2, "audio": "", "format": "audio/L16;rate=16000", "encoding": "raw"}})
	default:
		return w.conn.WriteJSON(object{"type": "end"})
	}
}

// Only stable sentences reach the reader. Interim hypotheses may be rewritten.
func (w wire) read() (string, error) {
	var text strings.Builder
	for {
		_, b, err := w.conn.ReadMessage()
		if err != nil {
			return "", errors.New("流式识别中断，未收到完整结果")
		}
		switch w.cfg.Preset {
		case "qwen3_live":
			var e qwen3Event
			if err = json.Unmarshal(b, &e); err != nil {
				return "", err
			}
			if err = e.failure(); err != nil {
				return "", err
			}
			switch e.Type {
			case "conversation.item.input_audio_transcription.completed":
				text.WriteString(e.Transcript)
			case "session.finished":
				return text.String(), nil
			}
		case "tencent_live":
			var r struct {
				Code   int
				Final  int
				Result struct {
					Slice int    `json:"slice_type"`
					Text  string `json:"voice_text_str"`
				}
			}
			if err = json.Unmarshal(b, &r); err != nil {
				return "", err
			}
			if r.Code != 0 {
				return "", tencentError("实时识别", fmt.Sprint(r.Code))
			}
			if r.Result.Slice == 2 {
				text.WriteString(r.Result.Text)
			}
			if r.Final == 1 {
				return text.String(), nil
			}
		case "paraformer", "qwen_live":
			var r struct {
				bailianStatus
				Header struct {
					Event string
					Code  string `json:"error_code"`
				}
				Payload struct {
					Output struct {
						Sentence struct {
							Text      string
							End       bool `json:"sentence_end"`
							Heartbeat bool `json:"heartbeat"`
						}
					}
				}
			}
			if err = json.Unmarshal(b, &r); err != nil {
				return "", err
			}
			if code := r.code(); code != "" {
				return "", bailianError(code, 0)
			}
			switch r.Header.Event {
			case "task-failed":
				return "", bailianError(r.Header.Code, 0)
			case "result-generated":
				if s := r.Payload.Output.Sentence; s.End && !s.Heartbeat {
					text.WriteString(s.Text)
				}
			case "task-finished":
				return text.String(), nil
			}
		case "xfyun":
			var r struct {
				Code int
				Data struct {
					Status int
					Result struct {
						WS []struct{ CW []struct{ W string } }
					}
				}
			}
			if err = json.Unmarshal(b, &r); err != nil {
				return "", err
			}
			if r.Code != 0 {
				return "", xfyunError(r.Code)
			}
			for _, ws := range r.Data.Result.WS {
				if len(ws.CW) > 0 {
					text.WriteString(ws.CW[0].W)
				}
			}
			if r.Data.Status == 2 {
				return text.String(), nil
			}
		case "doubao":
			value, last, err := volcResponse(b)
			if err != nil {
				return "", err
			}
			if value != "" {
				text.Reset()
				text.WriteString(value)
			}
			if last {
				return text.String(), nil
			}
		}
	}
}

// Volcano ASR V3: no sequence field, bit 1 marks the last audio packet.
func (w wire) volc(kind, encoding byte, data []byte) error {
	frame := binary.BigEndian.AppendUint32([]byte{0x11, kind, encoding, 0}, uint32(len(data)))
	return w.conn.WriteMessage(websocket.BinaryMessage, append(frame, data...))
}

func volcResponse(b []byte) (string, bool, error) {
	bad := errors.New("豆包识别响应格式错误")
	if len(b) < 8 || b[0]>>4 != 1 {
		return "", false, bad
	}
	offset := int(b[0]&15) * 4
	if offset < 4 || offset+4 > len(b) {
		return "", false, bad
	}
	if b[1]>>4 == 15 {
		return "", false, fmt.Errorf("豆包错误 %d", binary.BigEndian.Uint32(b[offset:]))
	}
	if b[1]>>4 != 9 {
		return "", false, bad
	}
	if b[1]&1 != 0 {
		offset += 4
	}
	if offset+4 > len(b) || int(binary.BigEndian.Uint32(b[offset:])) != len(b)-offset-4 {
		return "", false, bad
	}
	data := b[offset+4:]
	if b[2]&15 == 1 {
		z, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return "", false, bad
		}
		defer z.Close()
		data, err = io.ReadAll(io.LimitReader(z, 2<<20))
		if err != nil {
			return "", false, bad
		}
	}
	var r struct{ Result struct{ Text string } }
	if err := json.Unmarshal(data, &r); err != nil {
		return "", false, bad
	}
	return r.Result.Text, b[1]&2 != 0, nil
}
