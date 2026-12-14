// SPDX-License-Identifier: AGPL-3.0-only
package laninput

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"strconv"
	"sync"
	"syscall"
	"time"
)

const sessionLifetime = 5 * time.Minute

// KOReader kills the whole worker process group on cancel or suspend. The
// guard gets a separate group and holds the port until rollback is complete.
// Only the receiver owns the write end of the control pipe.
func startGuard(l *net.TCPListener, trace io.Writer) (func(), error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return launchGuard(l, exec.Command(exe, "--lan-input-guard"), trace)
}

func launchGuard(l *net.TCPListener, cmd *exec.Cmd, trace io.Writer) (func(), error) {
	cmd.Stderr = trace
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	file, err := l.File()
	if err != nil {
		return nil, err
	}
	defer file.Close()
	cmd.ExtraFiles = []*os.File{file}
	control, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	ready, err := cmd.StdoutPipe()
	if err != nil {
		control.Close()
		return nil, err
	}
	if err = cmd.Start(); err != nil {
		return nil, err
	}
	release := sync.OnceFunc(func() {
		control.Close()
		cmd.Wait() // guard logs cleanup failures to the same diagnostic log
	})
	line, err := bufio.NewReader(ready).ReadString('\n')
	if err != nil || line != "ready\n" {
		release()
		return nil, errors.New("guard unavailable")
	}
	return release, nil
}

// Use the kernel's address and prefix, never a subnet or port from the UI.
func wifiPrefix(ip netip.Addr, addrs []net.Addr) (netip.Prefix, error) {
	for _, a := range addrs {
		p, err := netip.ParsePrefix(a.String())
		if err != nil || !ip.Is4() || !ip.IsPrivate() || p.Addr() != ip {
			continue
		}
		// Reject a misconfigured mask that extends beyond the private block.
		if (ip.As4()[0] == 10 && p.Bits() >= 8) || (ip.As4()[0] == 172 && p.Bits() >= 12) || (ip.As4()[0] == 192 && p.Bits() >= 16) {
			return p.Masked(), nil
		}
	}
	return netip.Prefix{}, errors.New("监听地址与 Wi-Fi 私有子网不匹配")
}

func sessionRules(addr netip.AddrPort, network netip.Prefix) [][]string {
	ip, port, subnet := addr.Addr().String(), strconv.Itoa(int(addr.Port())), network.String()
	return [][]string{
		{"OUTPUT", "-o", "wlan0", "-p", "tcp", "-s", ip, "-d", subnet, "--sport", port, "-m", "conntrack", "--ctstate", "ESTABLISHED", "-j", "ACCEPT"},
		// Local HTTP diagnostics address the same socket via loopback.
		{"INPUT", "-i", "lo", "-p", "tcp", "-s", ip, "-d", ip, "--dport", port, "-m", "conntrack", "--ctstate", "NEW,ESTABLISHED", "-j", "ACCEPT"},
		{"INPUT", "-i", "wlan0", "-p", "tcp", "-s", subnet, "-d", ip, "--dport", port, "-m", "conntrack", "--ctstate", "NEW,ESTABLISHED", "-j", "ACCEPT"},
	}
}

func iptables(args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "iptables", args...).Run()
}

func holdRules(ctx context.Context, control io.Reader, ready io.Writer, logger *log.Logger, rules [][]string, run func(...string) error) (err error) {
	closed := make(chan struct{})
	go func() { io.Copy(io.Discard, control); close(closed) }()
	installed := 0
	defer func() {
		removed := true
		for i := installed - 1; i >= 0; i-- {
			args := append([]string{"-D"}, rules[i]...)
			var e error
			for n := 0; n < 3; n++ {
				if n > 0 {
					time.Sleep(100 * time.Millisecond)
				}
				if e = run(args...); e == nil {
					break
				}
			}
			if e != nil {
				removed = false
				logger.Printf("临时规则 %d 撤销失败，%v", i+1, e)
				err = errors.New("临时规则未完全撤销")
			}
		}
		if installed > 0 && removed {
			logger.Print("临时放行已撤销")
		}
	}()
	for i, rule := range rules {
		select {
		case <-closed:
			return nil
		case <-ctx.Done():
			return nil
		default:
		}
		if e := run(append([]string{"-A"}, rule...)...); e != nil {
			logger.Printf("添加临时规则 %d 失败，%v", i+1, e)
			return errors.New("未能添加临时规则")
		}
		installed++
	}
	logger.Print("已临时放行当前 Wi-Fi 子网和监听端口")
	if _, e := fmt.Fprintln(ready, "ready"); e != nil {
		return nil
	}
	select {
	case <-closed:
	case <-ctx.Done():
		logger.Print("放行进程到期或收到停止信号")
	}
	return nil
}

// RunGuard is private to the receiver. FD 3 must be its live TCP listener.
func RunGuard() error {
	if runtime.GOOS != "linux" {
		return errors.New("平台不支持 Kindle 临时放行")
	}
	f := os.NewFile(3, "lan-listener")
	l, err := net.FileListener(f)
	f.Close()
	if err != nil {
		return errors.New("无法校验监听端口")
	}
	defer l.Close()
	tcp, ok := l.Addr().(*net.TCPAddr)
	if !ok || tcp.Port < 1024 {
		return errors.New("无效的监听端口")
	}
	nic, err := net.InterfaceByName("wlan0")
	if err != nil || nic.Flags&net.FlagUp == 0 {
		return errors.New("Kindle Wi-Fi 未连接")
	}
	addrs, err := nic.Addrs()
	if err != nil {
		return errors.New("无法获取 Wi-Fi 子网")
	}
	addr := tcp.AddrPort()
	network, err := wifiPrefix(addr.Addr().Unmap(), addrs)
	if err != nil {
		return err
	}
	addr = netip.AddrPortFrom(addr.Addr().Unmap(), addr.Port())
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGHUP, os.Interrupt, syscall.SIGPIPE)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, sessionLifetime+8*time.Second)
	defer cancel()
	logger := log.New(os.Stderr, "[LAN] ", log.Ldate|log.Ltime)
	return holdRules(ctx, os.Stdin, os.Stdout, logger, sessionRules(addr, network), iptables)
}
