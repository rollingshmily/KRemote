package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/url"
	"strings"
	"time"
)

// KOReaderClient pushes remote button actions, voice state, and transcribed text to KOReader's SimpleTCPServer.
type KOReaderClient struct {
	Addr    string
	Timeout time.Duration
}

func NewKOReaderClient(addr string) *KOReaderClient {
	return &KOReaderClient{
		Addr:    addr,
		Timeout: 1200 * time.Millisecond,
	}
}

func (k *KOReaderClient) sendAtomic(ctx context.Context, rawHTTP []byte) error {
	d := net.Dialer{Timeout: k.Timeout}
	conn, err := d.DialContext(ctx, "tcp", k.Addr)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(k.Timeout))

	if _, err := conn.Write(rawHTTP); err != nil {
		return err
	}
	// Read response status line to confirm KOReader accepted the packet.
	buf := make([]byte, 256)
	n, err := conn.Read(buf)
	if err != nil && err != io.EOF {
		return err
	}
	if n > 0 {
		line := string(buf[:n])
		if !strings.Contains(line, "200") {
			return fmt.Errorf("KOReader replied: %s", strings.SplitN(line, "\r\n", 2)[0])
		}
	}
	return nil
}

// SendEvent sends a KOReader Dispatcher/Event action (e.g. "GotoViewRel/1", "ShowMenu", or "Dispatcher:...").
func (k *KOReaderClient) SendEvent(ctx context.Context, actionSpec string) error {
	return k.SendEventWithKey(ctx, actionSpec, "")
}

func (k *KOReaderClient) SendEventWithKey(ctx context.Context, actionSpec, keySlot string) error {
	if strings.HasPrefix(actionSpec, "Dispatcher:") || strings.HasPrefix(actionSpec, "DispatcherJSON:") {
		return k.SendDispatcher(ctx, actionSpec, keySlot)
	}
	parts := strings.Split(strings.Trim(actionSpec, "/"), "/")
	for i, p := range parts {
		parts[i] = url.PathEscape(p)
	}
	path := "/koreader/event/" + strings.Join(parts, "/")
	if keySlot != "" {
		path += "?key=" + url.QueryEscape(keySlot)
	}
	req := fmt.Sprintf("GET %s HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n", path, k.Addr)
	return k.sendAtomic(ctx, []byte(req))
}

func (k *KOReaderClient) SendDispatcher(ctx context.Context, spec, keySlot string) error {
	body, _ := json.Marshal(map[string]string{
		"spec": spec,
		"key":  keySlot,
	})
	req := fmt.Sprintf("POST /koreader/dispatcher HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		k.Addr, len(body), body)
	return k.sendAtomic(ctx, []byte(req))
}

func (k *KOReaderClient) SendVoiceState(ctx context.Context, state, message string) error {
	body, _ := json.Marshal(map[string]string{
		"state":   state,
		"message": message,
	})
	req := fmt.Sprintf("POST /koreader/voice/state HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		k.Addr, len(body), body)
	return k.sendAtomic(ctx, []byte(req))
}

func (k *KOReaderClient) SendVoiceText(ctx context.Context, text string, durationMS, asrMS int64) error {
	body, _ := json.Marshal(map[string]any{
		"text":        text,
		"duration_ms": durationMS,
		"asr_ms":      asrMS,
	})
	req := fmt.Sprintf("POST /koreader/voice/text HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		k.Addr, len(body), body)
	return k.sendAtomic(ctx, []byte(req))
}

func (k *KOReaderClient) SendAIEvent(ctx context.Context, payload map[string]any) error {
	body, _ := json.Marshal(payload)
	req := fmt.Sprintf("POST /koreader/ai/event HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		k.Addr, len(body), body)
	return k.sendAtomic(ctx, []byte(req))
}

func (k *KOReaderClient) SendBTState(ctx context.Context, connected bool, address, name string) error {
	body, _ := json.Marshal(map[string]any{
		"connected": connected,
		"address":   address,
		"name":      name,
	})
	req := fmt.Sprintf("POST /koreader/bt/state HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		k.Addr, len(body), body)
	return k.sendAtomic(ctx, []byte(req))
}
