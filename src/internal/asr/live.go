package asr

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

func (cfg Config) Live() bool {
	switch cfg.Preset {
	case "paraformer", "qwen_live", "qwen3_live", "tencent_live", "doubao", "xfyun":
		return true
	}
	return false
}

type outcome struct {
	text string
	err  error
}

// A single producer supplies decoded audio. The Bluetooth callback must never
// wait for DNS, a TLS handshake or a slow connection.
type Stream struct {
	frames     chan []byte
	done       chan outcome
	cancel     context.CancelFunc
	pending    []byte
	frameBytes int
	failure    error
	doubleRate bool
	interp     interpolator
	stopped    <-chan struct{}
}

func (c *Client) Start(cfg Config, rate int) *Stream {
	cfg.Endpoint, cfg.Model = resolveEndpointAndModel(cfg)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	size := 3200
	if cfg.Preset == "tencent_live" {
		size = 6400
	} else if cfg.Preset == "xfyun" {
		size = 1280
	}
	s := &Stream{frames: make(chan []byte, 256), done: make(chan outcome, 1), cancel: cancel, frameBytes: size, doubleRate: rate == 8000, stopped: ctx.Done()}
	if rate != 16000 && rate != 8000 {
		s.failure = errors.New("流式识别需要 8 或 16 kHz 录音")
		cancel()
		return s
	}
	go func() {
		defer cancel()
		text, err := c.runLive(ctx, cfg, s.frames)
		s.done <- outcome{text, err}
	}()
	return s
}

func (s *Stream) Push(samples []int16) {
	if s.failure != nil {
		return
	}
	select {
	case <-s.stopped:
		return
	default:
	}
	for _, v := range samples {
		if s.doubleRate {
			s.appendSample(s.interp.midpoint(v))
			if s.failure != nil {
				return
			}
		}
		s.appendSample(v)
		if s.failure != nil {
			return
		}
	}
}

func (s *Stream) appendSample(v int16) {
	if s.pending == nil {
		s.pending = make([]byte, 0, s.frameBytes)
	}
	s.pending = binary.LittleEndian.AppendUint16(s.pending, uint16(v))
	if len(s.pending) == s.frameBytes {
		select {
		case s.frames <- s.pending:
			s.pending = nil
		default:
			s.failure = errors.New("语音传输积压，请检查网络")
			s.cancel()
			return
		}
	}
}

func (s *Stream) Abort() { s.cancel() }

func (s *Stream) Finish(ctx context.Context) (string, error) {
	defer s.cancel()
	if s.failure != nil {
		return "", s.failure
	}
	if len(s.pending) > 0 {
		select {
		case s.frames <- s.pending:
		case r := <-s.done:
			return r.text, r.err
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	close(s.frames)
	select {
	case r := <-s.done:
		return r.text, r.err
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (c *Client) streamWAV(ctx context.Context, cfg Config, wav []byte) (string, error) {
	pcm, err := rawPCM(wav)
	if err != nil {
		return "", err
	}
	frames := make(chan []byte, 1)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		defer close(frames)
		for len(pcm) > 0 {
			n := min(1280, len(pcm))
			select {
			case frames <- pcm[:n]:
			case <-ctx.Done():
				return
			}
			pcm = pcm[n:]
		}
	}()
	return c.runLive(ctx, cfg, frames)
}

func liveURL(cfg Config, id string, now time.Time) (string, http.Header, error) {
	u, err := url.Parse(cfg.Endpoint)
	if err != nil || u.Host == "" || u.Scheme != "wss" {
		return "", nil, errors.New("流式识别需要 wss:// 地址")
	}
	h := http.Header{}
	q := u.Query()
	switch cfg.Preset {
	case "tencent_live":
		u.Path += cfg.AppID
		q.Set("engine_model_type", cfg.Model)
		q.Set("secretid", cfg.SecretID)
		q.Set("timestamp", fmt.Sprint(now.Unix()))
		q.Set("expired", fmt.Sprint(now.Unix()+600))
		q.Set("nonce", fmt.Sprint(now.UnixNano()%1000000000))
		q.Set("voice_id", id)
		q.Set("voice_format", "1")
		q.Set("needvad", "1")
		q.Set("signature", tencentSign(cfg.APIKey, u.Host+u.Path+"?"+q.Encode()))
	case "xfyun":
		date := now.UTC().Format(http.TimeFormat)
		sig := b64(mac([]byte(cfg.APIKey), "host: "+u.Host+"\ndate: "+date+"\nGET "+u.Path+" HTTP/1.1"))
		auth := fmt.Sprintf(`api_key="%s", algorithm="hmac-sha256", headers="host date request-line", signature="%s"`, cfg.SecretID, sig)
		q.Set("authorization", b64([]byte(auth)))
		q.Set("host", u.Host)
		q.Set("date", date)
	case "doubao":
		h.Set("X-Api-Key", cfg.APIKey)
		h.Set("X-Api-Resource-Id", cfg.Model)
		h.Set("X-Api-Request-Id", id)
		h.Set("X-Api-Connect-Id", id)
	case "paraformer", "qwen_live", "qwen3_live":
		if cfg.Preset == "qwen3_live" {
			q.Set("model", cfg.Model)
			h.Set("OpenAI-Beta", "realtime=v1")
		}
		h.Set("Authorization", "Bearer "+cfg.APIKey)
	}
	u.RawQuery = q.Encode()
	return u.String(), h, nil
}

func (c *Client) runLive(ctx context.Context, cfg Config, frames <-chan []byte) (text string, err error) {
	if err := cfg.validate(); err != nil {
		return "", err
	}
	id := uid()
	endpoint, h, err := liveURL(cfg, id, time.Now())
	if err != nil {
		return "", err
	}
	tr, err := c.getTransport(cfg.ProxyURL)
	if err != nil {
		return "", err
	}
	dial := websocket.Dialer{HandshakeTimeout: 8 * time.Second, Proxy: tr.Proxy, NetDialContext: tr.DialContext, TLSClientConfig: tr.TLSClientConfig}
	conn, resp, err := dial.DialContext(ctx, endpoint, h)
	if err != nil {
		if resp != nil {
			defer resp.Body.Close()
			return "", speechHTTPError(cfg.Preset, resp)
		}
		if strings.TrimSpace(cfg.ProxyURL) != "" {
			return "", errors.New("无法连接流式识别服务，请检查网络、代理和设备时间")
		}
		return "", errors.New("无法连接流式识别服务，请检查 Wi-Fi 网络和设备时间")
	}
	defer conn.Close()
	if (cfg.Preset == "paraformer" || cfg.Preset == "qwen_live") && c.Logf != nil {
		defer func() {
			if err != nil {
				c.Logf("[ASR] %s task_id=%s", cfg.Preset, id)
			}
		}()
	}
	conn.SetReadLimit(2 << 20)
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	session := wire{conn: conn, cfg: cfg, id: id}
	if err = session.begin(); err != nil {
		return "", err
	}
	result := make(chan outcome, 1)
	go func() {
		text, err := session.read()
		result <- outcome{strings.TrimSpace(text), err}
	}()
	sent := 0
	for {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case r := <-result:
			if r.err != nil {
				return "", r.err
			}
			return "", errors.New("语音服务提前结束，请缩短录音或检查网络")
		case data, ok := <-frames:
			if !ok {
				if err = session.end(); err != nil {
					return "", err
				}
				select {
				case r := <-result:
					return r.text, r.err
				case <-ctx.Done():
					return "", ctx.Err()
				}
			}
			if cfg.Preset == "xfyun" && sent+len(data) > 60*32000 {
				return "", errors.New("讯飞听写最多支持 60 秒")
			}
			if err = session.audio(data, sent == 0); err != nil {
				return "", err
			}
			sent += len(data)
			// These services require audio at roughly wall-clock speed even if
			// several frames accumulated during the handshake.
			if cfg.Preset == "xfyun" || cfg.Preset == "tencent_live" {
				if err := waitFor(ctx, time.Duration(len(data))*time.Second/32000); err != nil {
					return "", err
				}
			}
		}
	}
}
