package laninput

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"golang.org/x/crypto/nacl/box"
)

func testSession(t *testing.T, opts options) *session {
	t.Helper()
	opts.RequirePIN = true
	s, err := newSession("127.0.0.1:8089", opts)
	if err != nil {
		t.Fatal(err)
	}
	s.pin = "001234"
	return s
}
func client(t *testing.T, s *session) func(message) []byte {
	t.Helper()
	pub, priv, err := box.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return func(m message) []byte {
		var n [24]byte
		if _, e := rand.Read(n[:]); e != nil {
			t.Fatal(e)
		}
		data, e := json.Marshal(m)
		if e != nil {
			t.Fatal(e)
		}
		return box.Seal(append(pub[:], n[:]...), data, &n, s.public, priv)
	}
}

func send(s *session, path string, buf []byte) int {
	r := httptest.NewRequest("POST", "http://"+s.addr+path, bytes.NewReader(buf))
	r.Header.Set("Content-Type", "application/octet-stream")
	r.Header.Set("Origin", "http://"+s.addr)
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	return w.Code
}

func TestOneEdit(t *testing.T) {
	s := testSession(t, options{})
	a, b := client(t, s), client(t, s)
	data := a(message{s.pin, "读书\r\n笔记", "insert"})
	if send(s, "/send", data) != 403 || send(s, "/pair", a(message{PIN: "100000"})) != 401 {
		t.Fatal("expected pairing")
	}
	if send(s, "/pair", a(message{PIN: s.pin})) != 200 || send(s, "/pair", b(message{PIN: s.pin})) != 409 {
		t.Fatal("client binding")
	}
	if send(s, "/send", b(message{s.pin, "错", "insert"})) != 409 {
		t.Fatal("second browser")
	}
	bad := bytes.Clone(data)
	bad[len(bad)-1] ^= 1
	if send(s, "/send", bad) != 400 {
		t.Fatal("modified payload")
	}
	for _, v := range []string{"", "\n", "abc\x00", strings.Repeat("长", 4097)} {
		if send(s, "/send", a(message{s.pin, v, "insert"})) != 422 {
			t.Fatal("invalid text")
		}
	}
	var wg sync.WaitGroup
	results := make(chan int, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); results <- send(s, "/send", data) }()
	}
	wg.Wait()
	if x, y := <-results, <-results; x+y != 204+410 || len(s.result) != 1 {
		t.Fatal("duplicate submission", x, y)
	}
	if m := <-s.result; m.Text != "读书\n笔记" || m.Mode != "insert" || m.PIN != "" {
		t.Fatal("wrong message")
	}
}
func TestPrivateAndSingleLine(t *testing.T) {
	for _, opts := range []options{{Secret: true}, {Numeric: true}, {Single: true}} {
		s := testSession(t, opts)
		a := client(t, s)
		if send(s, "/pair", a(message{PIN: s.pin})) != 200 {
			t.Fatal("pair")
		}
		if send(s, "/send", a(message{s.pin, "A\nB", "insert"})) != 422 {
			t.Fatal("multiline")
		}
		if send(s, "/send", a(message{s.pin, " 123 ", "insert"})) != 204 {
			t.Fatal("send")
		}
		m := <-s.result
		if m.Text != " 123 " || (opts.Secret || opts.Numeric) && m.Mode != "replace" {
			t.Fatal("field semantics")
		}
	}
}
func TestIsolation(t *testing.T) {
	s := testSession(t, options{})
	a := client(t, s)
	for _, path := range []string{"/", "/input.js", "/nacl.js", "/key", "/config", "/status", "/logs", "/send", "/simulate/key"} {
		r := httptest.NewRequest("GET", "http://"+s.addr+path, nil)
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		if w.Header().Get("Cache-Control") != "no-store" {
			t.Fatal("cache")
		}
		switch path {
		case "/", "/input.js", "/nacl.js", "/key":
			if w.Code != 200 || w.Body.Len() == 0 {
				t.Fatal(path)
			}
		default:
			if w.Code != 404 {
				t.Fatal(path)
			}
		}
	}
	for _, bad := range []string{"Origin", "Host", "Content-Type"} {
		r := httptest.NewRequest("POST", "http://"+s.addr+"/pair", bytes.NewReader(a(message{PIN: s.pin})))
		r.Header.Set("Content-Type", "application/octet-stream")
		r.Header.Set("Origin", "http://"+s.addr)
		if bad == "Host" {
			r.Host = "invalid.example"
		} else {
			r.Header.Set(bad, "invalid")
		}
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		if w.Code != 403 {
			t.Fatalf("missing check %s", bad)
		}
	}
	for i := 1; i <= 5; i++ {
		code := send(s, "/pair", a(message{PIN: "999999"}))
		if i < 5 && code != 401 || i == 5 && code != 429 {
			t.Fatal(code)
		}
	}
	if send(s, "/pair", a(message{PIN: s.pin})) != 410 || len(s.result) != 1 || (<-s.result).Text != "" {
		t.Fatal("PIN limit")
	}
}

func TestDirectAndCoded(t *testing.T) {
	for _, coded := range []bool{false, true} {
		s, err := newSession("127.0.0.1:8089", options{RequirePIN: coded, Single: true})
		if err != nil {
			t.Fatal(err)
		}
		inv := s.invitation()
		k := httptest.NewRecorder()
		s.ServeHTTP(k, httptest.NewRequest("GET", "http://"+s.addr+"/key", nil))
		if (k.Header().Get("X-KRemote-Pairing") == "direct") == coded {
			t.Fatal("pairing mode")
		}
		prefix := inv["url"] + "#"
		a, b := client(t, s), client(t, s)
		if coded {
			if len(inv["pin"]) != 6 || send(s, "/pair", a(message{})) != 401 {
				t.Fatal("requires PIN")
			}
			prefix += inv["pin"] + "."
		} else if _, exists := inv["pin"]; exists || s.pin != "" {
			t.Fatal("unnecessary PIN")
		}
		if inv["qr"] != prefix+k.Body.String() {
			t.Fatal("QR mismatch")
		}
		if send(s, "/pair", a(message{PIN: inv["pin"]})) != 200 || send(s, "/pair", b(message{PIN: inv["pin"]})) != 409 {
			t.Fatal("first client only")
		}
		long := strings.Repeat("长", 4096)
		if send(s, "/send", a(message{inv["pin"], long, "insert"})) != 204 || (<-s.result).Text != long {
			t.Fatal("long single-line text")
		}
	}
}
