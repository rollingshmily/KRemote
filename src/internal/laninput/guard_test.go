// SPDX-License-Identifier: AGPL-3.0-only
package laninput

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestWifiScope(t *testing.T) {
	for _, tc := range []struct{ ip, cidr, want string }{
		{"192.168.42.151", "192.168.42.151/24", "192.168.42.0/24"},
		{"10.35.24.29", "10.35.24.29/23", "10.35.24.0/23"},
		{"172.23.3.8", "172.23.3.8/28", "172.23.3.0/28"},
		{"192.168.42.151", "192.168.42.151/0", ""},
		{"172.16.0.1", "172.16.0.1/8", ""},
		{"192.168.42.151", "192.168.42.130/24", ""},
		{"203.0.113.1", "203.0.113.1/24", ""},
		{"127.0.0.1", "127.0.0.1/8", ""},
	} {
		ip, n, _ := net.ParseCIDR(tc.cidr)
		n.IP = ip
		p, e := wifiPrefix(netip.MustParseAddr(tc.ip), []net.Addr{n})
		if (tc.want == "") != (e != nil) || (e == nil && p.String() != tc.want) {
			t.Fatalf("%v: %s %v", tc, p, e)
		}
	}
	rules := sessionRules(netip.MustParseAddrPort("192.168.42.151:41001"), netip.MustParsePrefix("192.168.42.128/25"))
	for i, want := range []string{
		"OUTPUT -o wlan0 -p tcp -s 192.168.42.151 -d 192.168.42.128/25 --sport 41001 -m conntrack --ctstate ESTABLISHED -j ACCEPT",
		"INPUT -i lo -p tcp -s 192.168.42.151 -d 192.168.42.151 --dport 41001 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
		"INPUT -i wlan0 -p tcp -s 192.168.42.128/25 -d 192.168.42.151 --dport 41001 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
	} {
		if len(rules) != 3 || strings.Join(rules[i], " ") != want {
			t.Fatal(rules)
		}
	}
}

func TestRuleLifetime(t *testing.T) {
	for _, scenario := range []string{"normal", "timeout", "partial", "retry"} {
		t.Run(scenario, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			control, closeControl := io.Pipe()
			defer closeControl.Close()
			ready, signal := io.Pipe()
			defer ready.Close()
			var calls []string
			retry := scenario == "retry"
			run := func(args ...string) error {
				op := strings.Join(args, "")
				calls = append(calls, op)
				if scenario == "partial" && op == "-Ac" {
					return errors.New("denied")
				}
				if retry && op == "-Dc" {
					retry = false
					return errors.New("busy")
				}
				return nil
			}
			done := make(chan error, 1)
			go func() {
				done <- holdRules(ctx, control, signal, log.New(io.Discard, "", 0), [][]string{{"a"}, {"b"}, {"c"}}, run)
				signal.Close()
			}()
			buf := make([]byte, 6)
			_, err := io.ReadFull(ready, buf)
			if scenario == "partial" {
				if err == nil || <-done == nil || !reflect.DeepEqual(calls, []string{"-Aa", "-Ab", "-Ac", "-Db", "-Da"}) {
					t.Fatal("failed rollback", calls)
				}
				return
			}
			if err != nil || string(buf) != "ready\n" {
				t.Fatal(err)
			}
			if scenario == "timeout" {
				cancel()
			} else {
				closeControl.Close()
			}
			if e := <-done; e != nil {
				t.Fatal(e)
			}
			want := []string{"-Aa", "-Ab", "-Ac", "-Dc", "-Db", "-Da"}
			if scenario == "retry" {
				want = []string{"-Aa", "-Ab", "-Ac", "-Dc", "-Dc", "-Db", "-Da"}
			}
			if !reflect.DeepEqual(calls, want) {
				t.Fatal(calls)
			}
		})
	}
}

// Exercise KOReader's process-group kill with a real socket and pipe. The
// helper records operations instead of running any system firewall command.
func TestWorkerGroupExit(t *testing.T) {
	helper := func(role string) *exec.Cmd {
		c := exec.Command(os.Args[0], "-test.run=^TestWorkerGroupExit$")
		c.Env = append(os.Environ(), "KREMOTE_TEST_ROLE="+role)
		return c
	}
	switch os.Getenv("KREMOTE_TEST_ROLE") {
	case "guard":
		f := os.NewFile(3, "lan-listener")
		l, err := net.FileListener(f)
		if err != nil {
			t.Fatal(err)
		}
		f.Close()
		defer l.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		err = holdRules(ctx, os.Stdin, os.Stdout, log.New(io.Discard, "", 0), [][]string{{"mock"}}, func(args ...string) error {
			fmt.Fprintln(os.Stderr, strings.Join(args, " "))
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		return
	case "worker":
		l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close()
		release, err := launchGuard(l, helper("guard"), os.Stderr)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		fmt.Fprintln(os.Stderr, "running")
		time.Sleep(8 * time.Second)
		return
	}
	path := t.TempDir() + "/trace"
	trace, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer trace.Close()
	worker := helper("worker")
	worker.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	worker.Stderr = trace
	if err := worker.Start(); err != nil {
		t.Fatal(err)
	}
	defer worker.Process.Kill()
	waitFor := func(s string) {
		until := time.Now().Add(4 * time.Second)
		for {
			b, _ := os.ReadFile(path)
			if bytes.Contains(b, []byte(s)) {
				return
			}
			if time.Now().After(until) {
				t.Fatalf("missing %q in %q", s, b)
			}
			time.Sleep(15 * time.Millisecond)
		}
	}
	waitFor("-A mock\nrunning\n")
	if err := syscall.Kill(-worker.Process.Pid, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	if worker.Wait() == nil {
		t.Fatal("worker survived")
	}
	waitFor("running\n-D mock\n")
}
