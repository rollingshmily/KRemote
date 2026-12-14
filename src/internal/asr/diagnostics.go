package asr

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// DashScope may return a top-level string code or nest it under error.
type bailianStatus struct {
	Code  string
	Error struct {
		Code string
		Type string
	}
}

func (s bailianStatus) code() string {
	if s.Code != "" {
		return s.Code
	}
	if s.Error.Code != "" {
		return s.Error.Code
	}
	return s.Error.Type
}

// Only report recognized error codes. Free-form server messages can echo
// signed URLs, credentials or user input.
func bailianError(code string, status int) error {
	switch code {
	case "AllocationQuota.FreeTierOnly":
		return errors.New("百炼未能使用该模型的免费额度，请核对额度与有效期（AllocationQuota.FreeTierOnly）")
	case "insufficient_quota", "Throttling.AllocationQuota":
		return errors.New("百炼拒绝调用，请核对该模型的可用额度（" + code + "）")
	case "InvalidApiKey", "InvalidApiKeyError", "invalid_api_key":
		return errors.New("百炼密钥无效，请核对 API Key 与接口地域")
	case "ModelNotFound", "model_not_found":
		return errors.New("百炼找不到模型，请核对模型与接口地域")
	case "InvalidParameter", "invalid_request_error":
		return errors.New("百炼请求参数无效，请核对模型、语种和音频格式")
	}
	switch status {
	case 401:
		return errors.New("百炼鉴权失败，请核对 API Key 与接口地域（HTTP 401）")
	case 403:
		return errors.New("百炼拒绝调用，请核对模型权限与额度（HTTP 403）")
	case 429:
		return errors.New("百炼请求过于频繁或达到限额（HTTP 429）")
	case 0:
		return errors.New("百炼语音任务失败，请核对模型权限、地域与额度")
	}
	return fmt.Errorf("百炼语音接口 HTTP %d", status)
}

func xfyunError(code int) error {
	switch code {
	case 11200:
		return errors.New("讯飞听写未获授权、授权过期或总次数已达上限，请核对应用套餐（11200）")
	case 11201:
		return errors.New("讯飞听写已达当日调用上限，请次日再试或核对套餐（11201）")
	case 11202:
		return errors.New("讯飞听写每秒请求过多，请稍后再试（11202）")
	case 11203:
		return errors.New("讯飞听写授权已过期，请核对应用有效期（11203）")
	}
	return fmt.Errorf("讯飞错误 %d", code)
}

func tencentError(mode, code string) error {
	switch code {
	case "4004", "FailedOperation.UserHasNoAmount", "FailedOperation.UserHasNoFreeAmount":
		return fmt.Errorf("腾讯云%s资源包已用完，请查看「资源包管理」（%s）", mode, code)
	case "4005", "FailedOperation.ServiceIsolate":
		return fmt.Errorf("腾讯云%s因账号欠费暂停服务（%s）", mode, code)
	}
	return fmt.Errorf("腾讯云%s错误 %s", mode, code)
}

func speechHTTPError(preset string, resp *http.Response) error {
	body := io.LimitReader(resp.Body, 8192)
	switch preset {
	case "qwen", "qwen_live", "qwen3", "qwen3_live", "paraformer":
		var s bailianStatus
		_ = json.NewDecoder(body).Decode(&s)
		return bailianError(s.code(), resp.StatusCode)
	case "xfyun":
		var r struct{ Message string }
		_ = json.NewDecoder(body).Decode(&r)
		msg := strings.ToLower(r.Message)
		switch {
		case strings.Contains(msg, "apikey not found"):
			return errors.New("讯飞找不到 APIKey，请检查是否与 APISecret 填反（401）")
		case strings.Contains(msg, "signature does not match"):
			return errors.New("讯飞签名不匹配，请核对同一应用的 APIKey 和 APISecret")
		case strings.Contains(msg, "valid date or x-date"):
			return errors.New("讯飞时间校验失败，请同步 Kindle 日期和时间")
		case strings.Contains(msg, "ip address is not allowed"):
			return errors.New("讯飞拒绝当前网络，请核对应用的 IP 白名单")
		}
		return fmt.Errorf("讯飞 HTTP %d，请核对流式听写凭证和权限", resp.StatusCode)
	}
	return fmt.Errorf("流式接口 HTTP %d，请检查密钥与权限", resp.StatusCode)
}
