package laninput

import (
	"bytes"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestDiagnosticSelfCheck(t *testing.T) {
	var buf bytes.Buffer
	d := &diagnostics{log: log.New(&buf, "", 0)}
	s := testSession(t, options{})
	srv := httptest.NewUnstartedServer(nil)
	s.addr = srv.Listener.Addr().String()
	srv.Config.Handler = d.handler(s)
	srv.Config.ConnState = d.connection
	srv.Start()
	d.selfCheck(s.addr)
	srv.Close()
	if d.connections.Load() != 0 || d.requests.Load() != 0 || !strings.Contains(buf.String(), "自检通过") {
		t.Fatalf("misclassified own HTTP check: %q", buf.String())
	}
}

type sampleConn struct{ net.Conn }

func (sampleConn) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(192, 168, 0, 9), Port: 12345}
}
func (sampleConn) LocalAddr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(192, 168, 0, 10), Port: 8089}
}

func TestDiagnosticPrivacy(t *testing.T) {
	var buf bytes.Buffer
	d := &diagnostics{log: log.New(&buf, "", 0)}
	s := testSession(t, options{})
	handler := d.handler(s)
	sender := client(t, s)
	d.connection(sampleConn{}, http.StateNew)
	d.connection(sampleConn{}, http.StateActive)
	for _, tc := range []struct {
		path string
		msg  message
		want int
	}{
		{"/private-path?secret=private-query", message{}, 403},
		{"/pair", message{PIN: "123456"}, 401},
		{"/pair", message{PIN: s.pin}, 200},
		{"/send", message{PIN: s.pin, Text: "private-text", Mode: "insert"}, 204},
	} {
		req := httptest.NewRequest("POST", "http://"+s.addr+tc.path, bytes.NewReader(sender(tc.msg)))
		req.RemoteAddr = sampleConn{}.RemoteAddr().String()
		req.Header.Set("Authorization", "private-header")
		req.Header.Set("Origin", "http://"+s.addr)
		req.Header.Set("Content-Type", "application/octet-stream")
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		if w.Code != tc.want {
			t.Fatal(w.Code)
		}
	}
	got := buf.String()
	if d.connections.Load() != 1 || d.requests.Load() != 4 || !strings.Contains(got, "配对 HTTP 401") || !strings.Contains(got, "发送 HTTP 204") {
		t.Fatal(got)
	}
	for _, value := range []string{"private", s.pin, "123456", "192.168.0.9"} {
		if strings.Contains(got, value) {
			t.Error("private data in diagnostic log")
		}
	}
}
