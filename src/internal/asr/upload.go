package asr

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"mime/multipart"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/hostfog/mp3"
)

func waitFor(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func wechat(ctx context.Context, hc *http.Client, cfg Config, wav []byte) (string, error) {
	if _, err := rawPCM(wav); err != nil {
		return "", err
	}
	var audio bytes.Buffer
	if err := mp3.EncodeWAV(&audio, bytes.NewReader(wav), 48); err != nil {
		return "", fmt.Errorf("微信 MP3 转码失败: %w", err)
	}
	if audio.Len() > 1<<20 {
		return "", errors.New("微信语音文件不能超过 1 MB")
	}
	token := cfg.APIKey
	if cfg.AppID != "" {
		var auth struct {
			Token   string `json:"access_token"`
			Errcode int
		}
		_, err := post(ctx, hc, strings.TrimSuffix(cfg.Endpoint, "media/voice/")+"stable_token", http.Header{"Content-Type": {"application/json"}}, asJSON(object{"grant_type": "client_credential", "appid": cfg.AppID, "secret": cfg.APIKey, "force_refresh": false}), &auth)
		if err != nil {
			return "", err
		}
		if auth.Token == "" {
			return "", fmt.Errorf("微信凭证获取失败 %d", auth.Errcode)
		}
		token = auth.Token
	}
	lang := "zh_CN"
	if strings.HasPrefix(cfg.Language, "en") {
		lang = "en_US"
	}
	v := url.Values{"access_token": {token}, "voice_id": {uid()}, "lang": {lang}}
	var payload bytes.Buffer
	w := multipart.NewWriter(&payload)
	part, err := w.CreateFormFile("media", "voice.mp3")
	if err != nil {
		return "", err
	}
	if _, err = audio.WriteTo(part); err != nil {
		return "", err
	}
	if err = w.Close(); err != nil {
		return "", err
	}
	var ack struct{ Errcode *int }
	_, err = post(ctx, hc, cfg.Endpoint+"addvoicetorecofortext?format=mp3&"+v.Encode(), http.Header{"Content-Type": {w.FormDataContentType()}}, payload.Bytes(), &ack)
	if err != nil {
		return "", err
	}
	if ack.Errcode == nil {
		return "", errors.New("微信未确认上传")
	}
	if *ack.Errcode != 0 {
		return "", fmt.Errorf("微信上传失败 %d", *ack.Errcode)
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	for {
		if err := waitFor(ctx, 450*time.Millisecond); err != nil {
			return "", err
		}
		var r struct {
			Errcode int
			Result  *string
			IsEnd   *int `json:"is_end"`
		}
		_, err := post(ctx, hc, cfg.Endpoint+"queryrecoresultfortext?"+v.Encode(), http.Header{}, nil, &r)
		if err != nil {
			return "", err
		}
		if r.Errcode != 0 {
			return "", fmt.Errorf("微信识别失败 %d", r.Errcode)
		}
		if r.Result != nil && (r.IsEnd == nil || *r.IsEnd == 1) {
			return strings.TrimSpace(*r.Result), nil
		}
	}
}

// Standard file recognition requires a downloadable URL. Only a user-configured
// HTTPS upload service receives the WAV. Never send it the speech key.
func doubaoFile(ctx context.Context, hc *http.Client, cfg Config, wav []byte) (string, error) {
	if !strings.HasPrefix(cfg.UploadURL, "https://") {
		return "", errors.New("豆包文件版需要自备 HTTPS 录音中转地址，直连请选择豆包流式")
	}
	var link struct{ URL string }
	_, err := post(ctx, hc, cfg.UploadURL, http.Header{"Content-Type": {"audio/wav"}}, wav, &link)
	if err != nil {
		return "", err
	}
	if !strings.HasPrefix(link.URL, "https://") {
		return "", errors.New("中转服务未返回 HTTPS 录音链接")
	}
	h := http.Header{}
	h.Set("Content-Type", "application/json")
	h.Set("X-Api-Key", cfg.APIKey)
	h.Set("X-Api-Resource-Id", cfg.Model)
	h.Set("X-Api-Request-Id", uid())
	h.Set("X-Api-Sequence", "-1")
	body := asJSON(object{"user": object{"uid": "kremote"}, "audio": object{"url": link.URL, "format": "wav"}, "request": object{"model_name": "bigmodel", "enable_punc": true}})
	headers, err := post(ctx, hc, cfg.Endpoint, h, body, nil)
	if err != nil {
		return "", err
	}
	if status := headers.Get("X-Api-Status-Code"); status != "20000000" {
		return "", fmt.Errorf("豆包提交失败 %s", status)
	}
	for {
		if err := waitFor(ctx, time.Second); err != nil {
			return "", err
		}
		var r struct{ Result struct{ Text *string } }
		headers, err = post(ctx, hc, strings.TrimSuffix(cfg.Endpoint, "submit")+"query", h, []byte("{}"), &r)
		if err != nil {
			return "", err
		}
		switch status := headers.Get("X-Api-Status-Code"); status {
		case "20000001", "20000002":
			continue
		case "20000000":
			if r.Result.Text == nil {
				return "", errors.New("豆包未返回识别结果")
			}
			return strings.TrimSpace(*r.Result.Text), nil
		default:
			return "", fmt.Errorf("豆包文件识别错误 %s", status)
		}
	}
}
