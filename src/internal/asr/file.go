package asr

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// A POST to /config can be a patch. Never merge credentials across providers,
// or merge deleted entries back into a replacement profile map.
func (cfg *Config) UnmarshalJSON(data []byte) error {
	type plain Config
	var patch struct {
		Preset   string
		Profiles json.RawMessage
	}
	if err := json.Unmarshal(data, &patch); err != nil {
		return err
	}
	next := plain(*cfg)
	if patch.Preset != "" && patch.Preset != cfg.Preset {
		next = plain{}
	}
	if patch.Profiles != nil {
		next.Profiles = nil
	}
	if err := json.Unmarshal(data, &next); err != nil {
		return err
	}
	// One file profile covers both Tencent endpoints, including upgrades
	// from the separate Flash preset.
	if next.Preset == "tencent_flash" {
		next.Preset = "tencent"
		next.Endpoint = tencentSentenceURL
	}
	*cfg = Config(next)
	cfg.upgradeQwen()
	return nil
}

// Include saved profiles and upgrade before the first recording, even without the UI.
func (cfg *Config) upgradeQwen() {
	var oldModel, oldPath string
	switch cfg.Preset {
	case "qwen":
		oldModel, oldPath = "qwen3-asr-flash", "/compatible-mode/v1/chat/completions"
	case "qwen_live":
		oldModel, oldPath = "qwen3-asr-flash-realtime", "/api-ws/v1/realtime"
	default:
		return
	}
	p, _ := findRoute(cfg.Preset)
	if cfg.Model == "" || cfg.Model == oldModel {
		cfg.Model = p.Model
	}
	if cfg.Endpoint == "" {
		return // Leave unset endpoints for resolveEndpointAndModel.
	}
	u, err := url.Parse(cfg.Endpoint)
	if err == nil && u.Path == oldPath && (u.Hostname() == "dashscope.aliyuncs.com" || strings.HasSuffix(u.Hostname(), ".maas.aliyuncs.com")) {
		target, _ := url.Parse(p.Endpoint)
		u.Path = target.Path
		cfg.Endpoint = u.String()
	}
}

func uid() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&15 | 64
	b[8] = b[8]&63 | 128
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

type object = map[string]any

func asJSON(v any) []byte { b, _ := json.Marshal(v); return b }

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

func mac(key []byte, s string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(s))
	return h.Sum(nil)
}

func tencentSign(key, canonical string) string {
	h := hmac.New(sha1.New, []byte(key))
	h.Write([]byte(canonical))
	return b64(h.Sum(nil))
}

// Linear 8 -> 16 kHz interpolation with state across Bluetooth packet
// boundaries. Emit two samples for every input sample, preserving duration.
type interpolator struct {
	prev  int16
	ready bool
}

func (it *interpolator) midpoint(v int16) int16 {
	mid := v
	if it.ready {
		mid = int16((int32(it.prev) + int32(v)) / 2)
	}
	it.prev, it.ready = v, true
	return mid
}

// Only the built-in ATVV WAV layout has a fixed 44-byte header.
func normalizeWAV(wav []byte) []byte {
	if len(wav) <= 44 || len(wav)%2 != 0 || string(wav[0:4]) != "RIFF" || string(wav[8:16]) != "WAVEfmt " || string(wav[36:40]) != "data" ||
		binary.LittleEndian.Uint32(wav[20:]) != 0x10001 || binary.LittleEndian.Uint32(wav[24:]) != 8000 || binary.LittleEndian.Uint16(wav[34:]) != 16 {
		return wav
	}
	out := make([]byte, 44, 44+(len(wav)-44)*2)
	copy(out, wav[:44])
	var it interpolator
	for off := 44; off < len(wav); off += 2 {
		v := binary.LittleEndian.Uint16(wav[off:])
		out = binary.LittleEndian.AppendUint16(out, uint16(it.midpoint(int16(v))))
		out = binary.LittleEndian.AppendUint16(out, v)
	}
	binary.LittleEndian.PutUint32(out[4:], uint32(len(out)-8))
	binary.LittleEndian.PutUint32(out[24:], 16000)
	binary.LittleEndian.PutUint32(out[28:], 32000)
	binary.LittleEndian.PutUint32(out[40:], uint32(len(out)-44))
	return out
}

func rawPCM(wav []byte) ([]byte, error) {
	if len(wav) <= 44 || string(wav[:4]) != "RIFF" || string(wav[8:12]) != "WAVE" || string(wav[36:40]) != "data" ||
		binary.LittleEndian.Uint32(wav[20:]) != 0x10001 || binary.LittleEndian.Uint32(wav[24:]) != 16000 ||
		binary.LittleEndian.Uint16(wav[34:]) != 16 || len(wav)%2 != 0 {
		return nil, errors.New("需要 16 kHz 单声道 16 位 PCM 录音")
	}
	return wav[44:], nil
}

func (cfg Config) validate() error {
	if strings.TrimSpace(cfg.APIKey) == "" {
		return errors.New("请先在语音识别中填写密钥")
	}
	if (strings.HasPrefix(cfg.Preset, "tencent") || cfg.Preset == "xfyun") && cfg.SecretID == "" {
		return errors.New("请补全语音服务的 ID 和密钥")
	}
	if (cfg.Preset == "tencent_flash" || cfg.Preset == "tencent_live" || cfg.Preset == "xfyun") && cfg.AppID == "" {
		return errors.New("请填写语音服务的 AppID")
	}
	return nil
}

func (c *Client) transcribeFile(ctx context.Context, cfg Config, wav []byte) (string, error) {
	if err := cfg.validate(); err != nil {
		return "", err
	}
	tr, err := c.getTransport(cfg.ProxyURL)
	if err != nil {
		return "", err
	}
	hc := &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	timeout := time.Duration(cfg.TimeoutS) * time.Second
	if timeout <= 0 {
		timeout = 18 * time.Second
	}
	if adaptive := 15*time.Second + time.Duration(len(wav)/6000)*time.Second; adaptive > timeout {
		timeout = min(90*time.Second, adaptive)
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	switch cfg.Preset {
	case "qwen", "qwen3":
		return qwenFile(ctx, hc, cfg, wav)
	case "wechat":
		return wechat(ctx, hc, cfg, wav)
	case "doubao_file":
		return doubaoFile(ctx, hc, cfg, wav)
	default:
		return tencentFile(ctx, hc, cfg, wav)
	}
}

// Do not surface signed URLs, access tokens or response bodies in device logs.
func post(ctx context.Context, hc *http.Client, endpoint string, headers http.Header, data []byte, out any) (http.Header, error) {
	req, err := http.NewRequestWithContext(ctx, "POST", endpoint, bytes.NewReader(data))
	if err != nil {
		return nil, errors.New("语音接口地址无效")
	}
	req.Header = headers
	resp, err := hc.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if hc != nil && hc.Transport != nil {
			if tr, ok := hc.Transport.(*http.Transport); ok && tr.Proxy != nil {
				return nil, errors.New("语音接口连接失败，请检查网络、代理和设备时间")
			}
		}
		return nil, errors.New("语音接口连接失败，请检查 Wi-Fi 网络和设备时间")
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		if _, ok := out.(*qwenResponse); ok {
			return nil, speechHTTPError("qwen", resp)
		}
		return nil, fmt.Errorf("语音接口 HTTP %d", resp.StatusCode)
	}
	buf, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	if out != nil && json.Unmarshal(buf, out) != nil && resp.Header.Get("X-Api-Status-Code") == "" {
		return nil, errors.New("语音接口返回格式错误")
	}
	return resp.Header, nil
}

type qwenResponse struct {
	bailianStatus
	Choices []struct{ Message struct{ Content *string } }
	Output  struct {
		Text     *string
		Sentence struct{ Text *string }
	}
}

func qwenFile(ctx context.Context, hc *http.Client, cfg Config, wav []byte) (string, error) {
	audio := object{"type": "input_audio", "input_audio": object{"data": "data:audio/wav;base64," + b64(wav)}}
	messages := []object{}
	lang := cfg.Language
	var body []byte
	if cfg.Preset == "qwen3" {
		if cfg.Prompt != "" {
			messages = append(messages, object{"role": "system", "content": cfg.Prompt})
		}
		messages = append(messages, object{"role": "user", "content": []object{audio}})
		opts := object{}
		if lang != "" && lang != "auto" {
			opts["language"] = lang
		}
		body = asJSON(object{"model": cfg.Model, "messages": messages, "asr_options": opts, "stream": false})
	} else {
		if cfg.Prompt != "" {
			messages = append(messages, object{"role": "user", "content": []object{{"type": "input_text", "text": cfg.Prompt}}})
		}
		messages = append(messages, object{"role": "user", "content": []object{audio}})
		opts := object{"format": "wav", "sample_rate": "16000"}
		if lang != "" && lang != "auto" {
			opts["language_hints"] = []string{lang}
		}
		body = asJSON(object{"model": cfg.Model, "input": object{"messages": messages}, "parameters": opts})
	}
	var result qwenResponse
	_, err := post(ctx, hc, cfg.Endpoint, http.Header{"Content-Type": {"application/json"}, "Authorization": {"Bearer " + cfg.APIKey}}, body, &result)
	if err != nil {
		return "", err
	}
	if result.code() != "" {
		return "", bailianError(result.code(), 0)
	}
	text := result.Output.Text
	if cfg.Preset == "qwen3" && len(result.Choices) > 0 {
		text = result.Choices[0].Message.Content
	}
	if text == nil {
		text = result.Output.Sentence.Text
	}
	if text == nil {
		return "", errors.New("千问未返回识别结果")
	}
	return strings.TrimSpace(*text), nil
}

func tc3Header(cfg Config, host string, body []byte, now time.Time) http.Header {
	date := now.UTC().Format("2006-01-02")
	scope := date + "/asr/tc3_request"
	ct := "application/json; charset=utf-8"
	canonical := fmt.Sprintf("POST\n/\n\ncontent-type:%s\nhost:%s\n\ncontent-type;host\n%x", ct, host, sha256.Sum256(body))
	signText := fmt.Sprintf("TC3-HMAC-SHA256\n%d\n%s\n%x", now.Unix(), scope, sha256.Sum256([]byte(canonical)))
	key := mac(mac(mac([]byte("TC3"+cfg.APIKey), date), "asr"), "tc3_request")
	auth := fmt.Sprintf("TC3-HMAC-SHA256 Credential=%s/%s, SignedHeaders=content-type;host, Signature=%x", cfg.SecretID, scope, mac(key, signText))
	h := http.Header{"Authorization": {auth}, "Content-Type": {ct}}
	h.Set("X-TC-Action", "SentenceRecognition")
	h.Set("X-TC-Version", "2019-06-14")
	h.Set("X-TC-Timestamp", fmt.Sprint(now.Unix()))
	return h
}

// Choose once, before making a request. Count the samples in the actual
// normalized, trimmed WAV rather than rounding a capture timer to seconds.
func tencentRoute(cfg Config, wav []byte) (Config, error) {
	pcm, err := rawPCM(wav)
	if err != nil {
		return cfg, err
	}
	if len(pcm) <= 60*16000*2 && len(wav) <= 3<<20 {
		if cfg.Endpoint == "" || cfg.Endpoint == tencentFlashURL {
			cfg.Endpoint = tencentSentenceURL
		}
		return cfg, nil
	}
	if strings.TrimSpace(cfg.AppID) == "" {
		return cfg, errors.New("录音超过 60 秒，请在腾讯云凭证中补填 AppID 以使用极速版")
	}
	cfg.Preset = "tencent_flash"
	cfg.Endpoint = tencentFlashURL
	return cfg, nil
}

func tencentFile(ctx context.Context, hc *http.Client, cfg Config, wav []byte) (string, error) {
	if cfg.Preset == "tencent" {
		var err error
		cfg, err = tencentRoute(cfg, wav)
		if err != nil {
			return "", err
		}
	}
	u, err := url.Parse(cfg.Endpoint)
	if err != nil {
		return "", errors.New("腾讯云地址无效")
	}
	if cfg.Preset == "tencent_flash" {
		u.Path += cfg.AppID
		u.RawQuery = url.Values{"engine_type": {cfg.Model}, "secretid": {cfg.SecretID}, "timestamp": {fmt.Sprint(time.Now().Unix())}, "voice_format": {"wav"}}.Encode()
		sig := tencentSign(cfg.APIKey, "POST"+u.Host+u.RequestURI())
		var r struct {
			Code    *int
			Results []struct{ Text string } `json:"flash_result"`
		}
		_, err = post(ctx, hc, u.String(), http.Header{"Authorization": {sig}, "Content-Type": {"application/octet-stream"}}, wav, &r)
		if err != nil {
			return "", err
		}
		if r.Code != nil && *r.Code != 0 {
			return "", tencentError("极速版", fmt.Sprint(*r.Code))
		}
		if r.Code == nil || len(r.Results) == 0 {
			return "", errors.New("腾讯云极速版未返回结果")
		}
		return strings.TrimSpace(r.Results[0].Text), nil
	}
	body := asJSON(object{"ProjectId": 0, "SubServiceType": 2, "EngSerViceType": cfg.Model, "SourceType": 1, "VoiceFormat": "wav", "Data": b64(wav), "DataLen": len(wav)})
	var r struct {
		Response struct {
			Result *string
			Error  *struct{ Code string }
		}
	}
	_, err = post(ctx, hc, u.String(), tc3Header(cfg, u.Host, body, time.Now()), body, &r)
	if err != nil {
		return "", err
	}
	if r.Response.Error != nil {
		return "", tencentError("一句话识别", r.Response.Error.Code)
	}
	if r.Response.Result == nil {
		return "", errors.New("腾讯云未返回识别结果")
	}
	return strings.TrimSpace(*r.Response.Result), nil
}
