// SPDX-License-Identifier: AGPL-3.0-only
// Package laninput receives a single edit. It has no access to the daemon's
// HTTP routes, current field value, book, settings or clipboard.
package laninput

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/nacl/box"
)

//go:embed index.html
var page []byte

//go:embed nacl-fast.min.js
var nacl []byte

//go:embed input.js
var script []byte

type options struct {
	Confirm    bool `json:"confirm"`
	RequirePIN bool `json:"require_pin"`
	Secret     bool `json:"secret"`
	Numeric    bool `json:"numeric"`
	Single     bool `json:"single"`
}
type message struct {
	PIN  string `json:"pin"`
	Text string `json:"text"`
	Mode string `json:"mode"`
}

type session struct {
	addr, pin       string
	public, private *[32]byte
	opts            options
	mu              sync.Mutex
	peer            *[32]byte
	failures        int
	done            bool
	paired          chan struct{}
	result          chan message
}

func newSession(addr string, opts options) (*session, error) {
	pub, priv, err := box.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	var pin string
	if opts.RequirePIN {
		n, err := rand.Int(rand.Reader, big.NewInt(1000000))
		if err != nil {
			return nil, err
		}
		pin = fmt.Sprintf("%06d", n.Int64())
	}
	return &session{
		addr: addr, pin: pin,
		public: pub, private: priv, opts: opts,
		paired: make(chan struct{}, 1), result: make(chan message, 1),
	}, nil
}

func (s *session) invitation() map[string]string {
	url := "http://" + s.addr + "/"
	fragment := base64.RawURLEncoding.EncodeToString(s.public[:])
	event := map[string]string{"state": "streaming", "url": url}
	if s.pin != "" {
		event["pin"] = s.pin
		fragment = s.pin + "." + fragment
	}
	event["qr"] = url + "#" + fragment
	return event
}

func (s *session) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	if r.Host != s.addr || r.URL.RawQuery != "" {
		w.WriteHeader(403)
		return
	}
	if r.Method == http.MethodGet {
		switch r.URL.Path {
		case "/":
			h.Set("Content-Type", "text/html; charset=utf-8")
			w.Write(page)
		case "/input.js":
			h.Set("Content-Type", "application/javascript")
			w.Write(script)
		case "/nacl.js":
			h.Set("Content-Type", "application/javascript")
			w.Write(nacl)
		case "/key":
			if s.pin == "" {
				h.Set("X-KRemote-Pairing", "direct")
			}
			h.Set("Content-Type", "text/plain")
			io.WriteString(w, base64.RawURLEncoding.EncodeToString(s.public[:]))
		default:
			w.WriteHeader(404)
		}
		return
	}
	if r.Method != http.MethodPost || (r.URL.Path != "/pair" && r.URL.Path != "/send") {
		w.WriteHeader(404)
		return
	}
	if r.Header.Get("Origin") != "http://"+s.addr || r.Header.Get("Content-Type") != "application/octet-stream" {
		w.WriteHeader(403)
		return
	}
	// Wire format: ephemeral sender key + unique nonce + authenticated box.
	buf, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 32<<10))
	if err != nil || len(buf) < 56+box.Overhead {
		w.WriteHeader(400)
		return
	}
	peer := [32]byte(buf[:32])
	nonce := [24]byte(buf[32:56])
	plain, ok := box.Open(nil, buf[56:], &nonce, &peer, s.private)
	var msg message
	if !ok || !utf8.Valid(plain) || json.Unmarshal(plain, &msg) != nil {
		w.WriteHeader(400)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.done {
		w.WriteHeader(410)
		return
	}
	if s.peer != nil && *s.peer != peer {
		w.WriteHeader(409)
		return
	}
	if subtle.ConstantTimeCompare([]byte(s.pin), []byte(msg.PIN)) != 1 {
		s.failures++
		if s.failures >= 5 {
			s.done = true
			w.WriteHeader(429)
			s.result <- message{}
			return
		}
		w.WriteHeader(401)
		return
	}
	if r.URL.Path == "/pair" {
		if msg.Text != "" || msg.Mode != "" {
			w.WriteHeader(400)
			return
		}
		if s.peer == nil {
			s.peer = &peer
			s.paired <- struct{}{}
		}
		h.Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(s.opts)
		return
	}
	if s.peer == nil {
		w.WriteHeader(403)
		return
	}
	text := strings.ReplaceAll(msg.Text, "\r\n", "\n")
	if s.opts.Secret || s.opts.Numeric {
		msg.Mode = "replace"
	}
	if (msg.Mode != "insert" && msg.Mode != "replace") || text == "" || text == "\n" || utf8.RuneCountInString(text) > 4096 ||
		strings.IndexFunc(text, func(r rune) bool { return r < 32 && r != '\n' && r != '\t' }) >= 0 ||
		((s.opts.Single || s.opts.Secret || s.opts.Numeric) && strings.ContainsAny(text, "\n\t")) {
		w.WriteHeader(422)
		return
	}
	s.done = true
	w.WriteHeader(204)
	s.result <- message{Text: text, Mode: msg.Mode}
}

// Bind to an actual Wi-Fi address only, never 0.0.0.0 or a tunnel.
func listen(kindle bool) (*net.TCPListener, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	for _, nic := range interfaces {
		if kindle && nic.Name != "wlan0" {
			continue
		}
		if nic.Flags&net.FlagUp == 0 || !(strings.HasPrefix(nic.Name, "wl") || nic.Name == "en0" || nic.Name == "eth0" || nic.Name == "mlan0") {
			continue
		}
		addrs, _ := nic.Addrs()
		for _, a := range addrs {
			ip, _, _ := net.ParseCIDR(a.String())
			if ip.To4() == nil || !ip.IsPrivate() {
				continue
			}
			for _, port := range []int{8089, 8090, 0} {
				l, e := net.ListenTCP("tcp4", &net.TCPAddr{IP: ip, Port: port})
				if e == nil {
					return l, nil
				}
			}
			return nil, errors.New("无法开启局域网端口，请检查网络后重试")
		}
	}
	return nil, errors.New("未找到局域网地址，请先连接可信的 Wi-Fi")
}

func Run(in io.Reader, out, trace io.Writer) {
	d := &diagnostics{log: log.New(trace, "[LAN] ", log.Ldate|log.Ltime)}
	d.log.Print("接收进程已启动")
	enc := json.NewEncoder(out)
	// Publish the result after shutdown and rule cleanup. KOReader may
	// terminate the worker as soon as it reads a terminal event.
	var terminal map[string]string
	defer func() {
		if terminal != nil {
			enc.Encode(terminal)
		}
	}()
	fail := func(msg string) { terminal = map[string]string{"state": "error", "error": msg} }
	var opts struct {
		options
		Kindle bool `json:"kindle"`
	}
	if json.NewDecoder(in).Decode(&opts) != nil {
		d.log.Print("启动失败，未收到输入类型")
		fail("无法读取输入类型")
		return
	}
	l, err := listen(opts.Kindle)
	if err != nil {
		d.log.Print("监听失败，请检查 Wi-Fi 地址和端口")
		fail(err.Error())
		return
	}
	defer l.Close()
	d.log.Printf("已监听 %s", l.Addr())
	s, err := newSession(l.Addr().String(), opts.options)
	if err != nil {
		d.log.Print("无法创建会话")
		fail("无法生成配对码")
		return
	}
	if opts.Kindle {
		release, err := startGuard(l, trace)
		if err != nil {
			d.log.Print("Kindle 临时放行未就绪，停止接收")
			fail("无法临时放行远程输入端口，请查看 KRemote 日志。")
			return
		}
		defer release()
	}
	srv := &http.Server{Handler: d.handler(s), ConnState: d.connection, ReadTimeout: 8 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 8192}
	defer srv.Close()
	stopped := make(chan error, 1)
	go func() { stopped <- srv.Serve(l) }()
	go d.selfCheck(s.addr)
	report := time.NewTimer(15 * time.Second)
	defer report.Stop()
	if enc.Encode(s.invitation()) != nil {
		return
	}
	deadline := time.NewTimer(sessionLifetime)
	defer deadline.Stop()
	for {
		select {
		case <-report.C:
			d.log.Printf("监听 15 秒，外部 TCP 连接 %d，HTTP 请求 %d", d.connections.Load(), d.requests.Load())
			continue
		case <-s.paired:
			d.log.Print("设备已连接")
			if enc.Encode(map[string]any{"state": "streaming", "paired": true}) != nil {
				return
			}
			continue
		case <-stopped:
			d.log.Print("HTTP 服务提前退出")
			fail("局域网连接已关闭")
		case <-deadline.C:
			d.log.Print("接收超时")
			fail("连接已过期，请重新打开远程输入")
		case msg := <-s.result:
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			srv.Shutdown(ctx)
			if msg.Text == "" {
				d.log.Print("配对失败次数达到上限")
				fail("配对码多次不正确，请重新打开远程输入")
				return
			}
			d.log.Print("已接收，关闭监听")
			terminal = map[string]string{"state": "received", "text": msg.Text, "mode": msg.Mode}
		}
		return
	}
}
