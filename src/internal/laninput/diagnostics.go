// SPDX-License-Identifier: AGPL-3.0-only
package laninput

import (
	"bytes"
	"io"
	"log"
	"net"
	"net/http"
	"sync/atomic"
	"time"
)

// Log only fixed event labels, local listener address and status codes.
// Never log request strings, headers, peer addresses, PINs, keys or bodies.
type diagnostics struct {
	log         *log.Logger
	connections atomic.Uint32
	requests    atomic.Uint32
}

func (d *diagnostics) connection(c net.Conn, state http.ConnState) {
	if state != http.StateNew {
		return
	}
	local, _, _ := net.SplitHostPort(c.LocalAddr().String())
	remote, _, _ := net.SplitHostPort(c.RemoteAddr().String())
	if local != remote && d.connections.Add(1) == 1 {
		d.log.Print("已收到外部 TCP 连接")
	}
}

type statusWriter struct {
	http.ResponseWriter
	code int
}

func (w *statusWriter) WriteHeader(code int) {
	w.code = code
	w.ResponseWriter.WriteHeader(code)
}

func (d *diagnostics) handler(s *session) http.Handler {
	host, _, _ := net.SplitHostPort(s.addr)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		remote, _, _ := net.SplitHostPort(r.RemoteAddr)
		if remote == host {
			s.ServeHTTP(w, r)
			return
		}
		stage := "其他"
		switch r.URL.Path {
		case "/":
			stage = "首页"
		case "/input.js", "/nacl.js":
			stage = "网页脚本"
		case "/key":
			stage = "初始化"
		case "/pair":
			stage = "配对"
		case "/send":
			stage = "发送"
		}
		sw := &statusWriter{ResponseWriter: w, code: 200}
		s.ServeHTTP(sw, r)
		switch n := d.requests.Add(1); {
		case n <= 24:
			d.log.Printf("外部请求 %s HTTP %d", stage, sw.code)
		case n == 25:
			d.log.Print("本次请求较多，停止记录单条请求")
		}
	})
}

// Fetch only the already bound address, without proxies or redirects.
// This confirms local HTTP availability, not access from another machine.
func (d *diagnostics) selfCheck(addr string) {
	c := http.Client{
		Transport:     &http.Transport{DisableKeepAlives: true},
		Timeout:       2 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	res, err := c.Get("http://" + addr + "/")
	if err != nil {
		d.log.Print("本机自检失败，未收到 HTTP 响应")
		return
	}
	defer res.Body.Close()
	data, err := io.ReadAll(io.LimitReader(res.Body, int64(len(page)+1)))
	if err != nil || res.StatusCode != 200 || !bytes.Equal(data, page) {
		d.log.Printf("本机自检异常 HTTP %d", res.StatusCode)
		return
	}
	d.log.Print("本机自检通过，首页 HTTP 200")
}
