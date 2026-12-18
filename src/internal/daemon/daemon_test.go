package daemon

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"kremote/internal/asr"
	"kremote/internal/ble"
	"kremote/internal/g9n9n"
)

func revBytes(in []byte) []byte {
	out := make([]byte, len(in))
	for i := range in {
		out[i] = in[len(in)-1-i]
	}
	return out
}

func aesZero16(in [16]byte) [16]byte {
	var k, out [16]byte
	blk, _ := aes.NewCipher(k[:])
	blk.Encrypt(out[:], in[:])
	return out
}

func legacyC1(r [16]byte, preq, pres [7]byte, iat uint8, ia ble.Addr, rat uint8, ra ble.Addr) [16]byte {
	var p1, p2 [16]byte
	copy(p1[0:7], revBytes(pres[:]))
	copy(p1[7:14], revBytes(preq[:]))
	p1[14] = rat
	p1[15] = iat
	copy(p2[4:10], ia[:])
	copy(p2[10:16], ra[:])
	var x [16]byte
	for i := 0; i < 16; i++ {
		x[i] = r[i] ^ p1[i]
	}
	t := aesZero16(x)
	for i := 0; i < 16; i++ {
		x[i] = t[i] ^ p2[i]
	}
	return aesZero16(x)
}

func TestDaemonEndToEndG9N9NToASRToKOReader(t *testing.T) {
	// 1. Mock KOReader SimpleTCPServer
	koLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer koLn.Close()

	koEventCh := make(chan string, 8)
	koVoiceTextCh := make(chan string, 4)

	go func() {
		for {
			conn, err := koLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				br := bufio.NewReader(c)
				reqLine, err := br.ReadString('\n')
				if err != nil {
					return
				}
				contentLen := 0
				for {
					line, err := br.ReadString('\n')
					if err != nil || line == "\r\n" || line == "\n" {
						break
					}
					if strings.HasPrefix(strings.ToLower(line), "content-length:") {
						v := strings.TrimSpace(strings.SplitN(line, ":", 2)[1])
						contentLen, _ = strconv.Atoi(v)
					}
				}
				var body []byte
				if contentLen > 0 {
					body = make([]byte, contentLen)
					_, _ = io.ReadFull(br, body)
				}
				parts := strings.Fields(reqLine)
				if len(parts) >= 2 {
					path := parts[1]
					switch {
					case strings.HasPrefix(path, "/koreader/event/"):
						koEventCh <- strings.TrimPrefix(path, "/koreader/event/")
					case path == "/koreader/voice/text":
						var payload struct {
							Text string `json:"text"`
						}
						_ = json.Unmarshal(body, &payload)
						koVoiceTextCh <- payload.Text
					}
				}
				_, _ = c.Write([]byte("HTTP/1.0 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"))
			}(conn)
		}
	}()

	// 2. Mock OpenAI-compatible ASR server
	asrSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mr, err := r.MultipartReader()
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		var wav []byte
		for {
			p, err := mr.NextPart()
			if err == io.EOF {
				break
			}
			if p.FormName() == "file" {
				wav, _ = io.ReadAll(p)
			}
		}
		if len(wav) <= 44 || string(wav[:4]) != "RIFF" {
			http.Error(w, "invalid wav", 400)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"<|zh|><|NEUTRAL|>请帮我总结第三章的核心论点"}`))
	}))
	defer asrSrv.Close()

	// 3. Mock G9N9N BLE Peripheral over MemoryTransportPair
	var outOfRange atomic.Bool
	windows := make(chan uint16, 8)
	hostTr, ctrlTr := ble.MemoryTransportPair()
	defer hostTr.Close()
	defer ctrlTr.Close()

	peerAddr, _ := ble.ParseAddr("F0:11:22:33:44:55")
	localAddr, _ := ble.ParseAddr("AA:BB:CC:DD:EE:01")
	var preq, pres [7]byte
	var sr [16]byte
	_, _ = rand.Read(sr[:])

	sendACL := func(cid uint16, sdu []byte) {
		pkt := make([]byte, 9+len(sdu))
		pkt[0] = 0x02
		binary.LittleEndian.PutUint16(pkt[1:3], 0x0040|(0x02<<12))
		binary.LittleEndian.PutUint16(pkt[3:5], uint16(4+len(sdu)))
		binary.LittleEndian.PutUint16(pkt[5:7], uint16(len(sdu)))
		binary.LittleEndian.PutUint16(pkt[7:9], cid)
		copy(pkt[9:], sdu)
		_, _ = ctrlTr.Write(pkt)
	}
	sendATT := func(sdu []byte) { sendACL(0x0004, sdu) }

	atvvSvcUUID := ble.MustParseUUID(g9n9n.ATVVServiceUUID)
	atvvTxUUID := ble.MustParseUUID(g9n9n.ATVVTransmitUUID)
	atvvAudioUUID := ble.MustParseUUID(g9n9n.ATVVAudioUUID)
	atvvCtrlUUID := ble.MustParseUUID(g9n9n.ATVVControlUUID)

	go func() {
		buf := make([]byte, 2048)
		for {
			n, err := ctrlTr.Read(buf)
			if err != nil || n == 0 {
				return
			}
			pkt := buf[:n]
			switch pkt[0] {
			case 0x01: // Command
				opcode := binary.LittleEndian.Uint16(pkt[1:3])
				sendCC := func(extra ...byte) {
					out := make([]byte, 6+len(extra))
					out[0] = 0x04
					out[1] = 0x0E
					out[2] = byte(3 + len(extra))
					out[3] = 1
					binary.LittleEndian.PutUint16(out[4:6], opcode)
					copy(out[6:], extra)
					_, _ = ctrlTr.Write(out)
				}
				switch opcode {
				case 0x0C03, 0x0C01, 0x2001, 0x200B:
					sendCC(0x00)
				case 0x1009:
					le := localAddr.LEBytes()
					sendCC(0x00, le[0], le[1], le[2], le[3], le[4], le[5])
				case 0x1005:
					sendCC(0x00, 0x00, 0x04, 0x40, 0x04, 0x00, 0x04, 0x00)
				case 0x2002:
					sendCC(0x00, 0xFB, 0x00, 0x04)
				case 0x2003:
					sendCC(0x00, 0x21, 0, 0, 0, 0, 0, 0, 0)
				case 0x200C:
					sendCC(0x00)
					if len(pkt) >= 5 && pkt[4] == 0x01 {
						ad := []byte{0x0B, 0x09, 'C', 'h', 'r', 'o', 'm', 'e', 'c', 'a', 's', 't', 0x03, 0x03, 0x12, 0x18}
						le := peerAddr.LEBytes()
						ev := make([]byte, 15+len(ad))
						ev[0] = 0x04
						ev[1] = 0x3E
						ev[2] = byte(12 + len(ad))
						ev[3] = 0x02
						ev[4] = 1
						ev[5] = 0x00
						ev[6] = 0x00
						copy(ev[7:13], le[:])
						ev[13] = byte(len(ad))
						copy(ev[14:], ad)
						ev[14+len(ad)] = 0xD2
						_, _ = ctrlTr.Write(ev)
					}
				case 0x200E:
					sendCC(0)
					windows <- 0
				case 0x200D:
					if outOfRange.Load() {
						window := binary.LittleEndian.Uint16(pkt[6:8])
						status := byte(0x0C)
						if window == 24 {
							status = 0
						} // wait for cancellation
						_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, status, 1, pkt[1], pkt[2]})
						windows <- window
						continue
					}
					_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
					le := peerAddr.LEBytes()
					_, _ = ctrlTr.Write([]byte{
						0x04, 0x3E, 19, 0x01, 0x00, 0x40, 0x00, 0x00, 0x00,
						le[0], le[1], le[2], le[3], le[4], le[5], 0x18, 0, 0, 0, 0xF4, 0x01, 0,
					})
				case 0x2019:
					_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
					_, _ = ctrlTr.Write([]byte{0x04, 0x08, 4, 0x00, 0x40, 0x00, 0x01})
					// Responder sends Encryption Info + Master Ident (Legacy)
					encInfo := make([]byte, 17)
					encInfo[0] = 0x06
					copy(encInfo[1:17], []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16})
					sendACL(0x0006, encInfo)
					mid := make([]byte, 11)
					mid[0] = 0x07
					mid[1] = 0x34
					mid[2] = 0x12
					sendACL(0x0006, mid)
				case 0x0406:
					_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
					_, _ = ctrlTr.Write([]byte{0x04, 0x05, 4, 0x00, 0x40, 0x00, 0x16})
				}

			case 0x02: // ACL
				if len(pkt) < 9 {
					continue
				}
				_, _ = ctrlTr.Write([]byte{0x04, 0x13, 5, 1, 0x40, 0x00, 0x01, 0x00})
				cid := binary.LittleEndian.Uint16(pkt[7:9])
				sdu := pkt[9:]

				switch cid {
				case 0x0006: // SMP Legacy Just Works
					switch sdu[0] {
					case 0x01: // Pairing Request
						copy(preq[:], sdu[:7])
						pres = [7]byte{0x02, 0x03, 0x00, 0x01, 16, 0x00, 0x01} // Legacy Bonding, RespKeyDist=EncKey
						sendACL(0x0006, pres[:])
					case 0x03: // Mconfirm -> send Sconfirm
						sconf := legacyC1(sr, preq, pres, 0, localAddr, 0, peerAddr)
						rsp := append([]byte{0x03}, revBytes(sconf[:])...)
						sendACL(0x0006, rsp)
					case 0x04: // Mrandom -> send Srandom
						rsp := append([]byte{0x04}, revBytes(sr[:])...)
						sendACL(0x0006, rsp)
					}

				case 0x0004: // ATT
					switch sdu[0] {
					case 0x02: // Exchange MTU
						sendATT([]byte{0x03, 247, 0})
					case 0x10: // ReadByGroupType (Primary Services)
						start := binary.LittleEndian.Uint16(sdu[1:3])
						switch start {
						case 0x0001:
							// HID 0x0010..0x001F, Battery 0x0020..0x002F
							sendATT([]byte{
								0x11, 6,
								0x10, 0x00, 0x1F, 0x00, 0x12, 0x18,
								0x20, 0x00, 0x2F, 0x00, 0x0F, 0x18,
							})
						case 0x0030:
							rsp := make([]byte, 2+20)
							rsp[0] = 0x11
							rsp[1] = 20
							binary.LittleEndian.PutUint16(rsp[2:4], 0x0030)
							binary.LittleEndian.PutUint16(rsp[4:6], 0x003F)
							copy(rsp[6:22], atvvSvcUUID.LEBytes())
							sendATT(rsp)
						default:
							sendATT([]byte{0x01, 0x10, sdu[1], sdu[2], 0x0A})
						}
					case 0x08: // ReadByType (Chars)
						start := binary.LittleEndian.Uint16(sdu[1:3])
						switch start {
						case 0x0010:
							// ReportMap (0x0012) & Report1 (0x0015)
							sendATT([]byte{
								0x09, 7,
								0x11, 0x00, 0x02, 0x12, 0x00, 0x4B, 0x2A,
								0x14, 0x00, 0x12, 0x15, 0x00, 0x4D, 0x2A,
							})
						case 0x0020:
							sendATT([]byte{0x09, 7, 0x21, 0x00, 0x12, 0x22, 0x00, 0x19, 0x2A})
						case 0x0030:
							rsp := make([]byte, 2+21*3)
							rsp[0] = 0x09
							rsp[1] = 21
							putChar := func(off int, decl uint16, props uint8, val uint16, u ble.UUID) {
								binary.LittleEndian.PutUint16(rsp[off:off+2], decl)
								rsp[off+2] = props
								binary.LittleEndian.PutUint16(rsp[off+3:off+5], val)
								copy(rsp[off+5:off+21], u.LEBytes())
							}
							putChar(2, 0x0031, 0x08, 0x0032, atvvTxUUID)
							putChar(23, 0x0034, 0x10, 0x0035, atvvAudioUUID)
							putChar(44, 0x0037, 0x10, 0x0038, atvvCtrlUUID)
							sendATT(rsp)
						default:
							sendATT([]byte{0x01, 0x08, sdu[1], sdu[2], 0x0A})
						}
					case 0x04: // FindInformation (Descriptors)
						start := binary.LittleEndian.Uint16(sdu[1:3])
						switch start {
						case 0x0016:
							sendATT([]byte{0x05, 1, 0x16, 0x00, 0x02, 0x29, 0x17, 0x00, 0x08, 0x29})
						case 0x0036:
							sendATT([]byte{0x05, 1, 0x36, 0x00, 0x02, 0x29})
						case 0x0039:
							sendATT([]byte{0x05, 1, 0x39, 0x00, 0x02, 0x29})
						default:
							sendATT([]byte{0x01, 0x04, sdu[1], sdu[2], 0x0A})
						}
					case 0x0A: // Read
						h := binary.LittleEndian.Uint16(sdu[1:3])
						switch h {
						case 0x0017: // Report Reference: ID=1, Input=1
							sendATT([]byte{0x0B, 0x01, 0x01})
						case 0x0012: // ReportMap (G9N9N IndexedConsumerDescriptor)
							sendATT(append([]byte{0x0B}, g9n9n.IndexedConsumerDescriptor...))
						case 0x0022: // Battery 88%
							sendATT([]byte{0x0B, 88})
						default:
							sendATT([]byte{0x0B})
						}
					case 0x12: // WriteRequest
						h := binary.LittleEndian.Uint16(sdu[1:3])
						sendATT([]byte{0x13})
						if h == 0x0032 && len(sdu) >= 4 {
							switch sdu[3] {
							case 0x0A: // GET_CAPS -> send CAPS_RESP (16kHz, frame=20)
								sendATT([]byte{0x1B, 0x38, 0x00, 0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x14})
							case 0x0C: // MIC_OPEN -> send AUDIO_START + 0.4s ADPCM + AUDIO_STOP
								go func() {
									sendATT([]byte{0x1B, 0x38, 0x00, 0x04, 0x01, 0x02, 0x09})
									// 16kHz ADPCM = 8KB/s -> 3200 bytes = 0.40s (> 0.35s min)
									chunk := make([]byte, 100)
									for i := range chunk {
										chunk[i] = 0x24
									}
									for i := 0; i < 32; i++ {
										nPkt := append([]byte{0x1B, 0x35, 0x00}, chunk...)
										sendATT(nPkt)
										time.Sleep(2 * time.Millisecond)
									}
									sendATT([]byte{0x1B, 0x38, 0x00, 0x00})
								}()
							}
						}
					}
				}
			}
		}
	}()

	// 4. Start Daemon wired to mocks
	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.json")
	cfg := DefaultConfig(tmpDir)
	cfg.ControlListen = "127.0.0.1:0"
	cfg.KOReaderAddr = koLn.Addr().String()
	cfg.RestoreStockBTOnExit = false
	cfg.ASR = asr.Config{
		Preset:   "siliconflow",
		Endpoint: asrSrv.URL,
		APIKey:   "test-key",
		Model:    "FunAudioLLM/SenseVoiceSmall",
		TimeoutS: 5,
	}

	d := NewDaemon("test", cfgPath, cfg)
	d.OpenTransport = func(context.Context, string, func(string, ...any)) (ble.Transport, error) {
		return hostTr, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatalf("Daemon.Start: %v", err)
	}
	defer d.Stop(context.Background())

	// Scan -> find G9N9N
	cands, err := d.Scan(ctx, 250*time.Millisecond)
	if err != nil || len(cands) == 0 || !cands[0].IsG9N9N {
		t.Fatalf("Scan failed: err=%v cands=%+v", err, cands)
	}

	// Pair -> setup HID + Battery + ATVV
	if err := d.PairDevice(ctx, cands[0].Address, cands[0].AddrType, cands[0].Name); err != nil {
		t.Fatalf("PairDevice: %v", err)
	}
	st := d.Status()
	if !st.Connected || st.BatteryLevel != 88 || !st.VoiceReady {
		t.Fatalf("unexpected daemon status after pair: %+v", st)
	}

	// Simulate G9N9N 26.7 1-byte short HID report for BtnDown (index 4 -> KRemoteNextHighlight)
	sendATT([]byte{0x1B, 0x15, 0x00, 0x04})
	select {
	case ev := <-koEventCh:
		if ev != "KRemoteNextHighlight?key=down%3Aclick" {
			t.Fatalf("expected KRemoteNextHighlight?key=down%%3Aclick, got %q", ev)
		}
	case <-ctx.Done():
		t.Fatalf("timed out waiting for KOReader highlight event")
	}
	sendATT([]byte{0x1B, 0x15, 0x00, 0x00})

	// Simulate remote pressing Voice key (ATVV START_SEARCH 0x08) -> MIC_OPEN -> ADPCM -> ASR -> KOReader
	voiceStart := time.Now()
	sendATT([]byte{0x1B, 0x38, 0x00, 0x08})
	select {
	case txt := <-koVoiceTextCh:
		if txt != "请帮我总结第三章的核心论点" {
			t.Fatalf("expected voice text delivered to KOReader, got %q", txt)
		}
		if elapsed := time.Since(voiceStart); elapsed > 1500*time.Millisecond {
			t.Fatalf("voice pipeline took too long (%v > 1.5s), possible GATT deadlock regression", elapsed)
		}
	case <-ctx.Done():
		t.Fatalf("timed out waiting for voice text delivery")
	}

	power := func(sleep bool) {
		t.Helper()
		path := "/resume"
		if sleep {
			path = "/suspend"
		}
		res, err := http.Post("http://"+d.ControlAddr()+path, "application/json", nil)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 200 || d.Status().Suspended != sleep {
			t.Fatal("wrong power state")
		}
	}
	// Verify reconnect via cached GATT + ReportRefs fast path
	d.DisconnectActive(ctx, true)
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if !d.Status().Connected {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	power(true)
	power(false)
	d.stateMu.Lock()
	held := d.manualHold
	d.stateMu.Unlock()
	if !held {
		t.Fatal("resume undid manual disconnect")
	}
	if err := d.ConnectDevice(ctx, cands[0].Address, cands[0].AddrType); err != nil {
		t.Fatalf("ConnectDevice (cached GATT) failed: %v", err)
	}
	if !d.Status().Connected || !d.Status().VoiceReady {
		t.Fatalf("expected Connected & VoiceReady after cached reconnect, got %+v\nlogs:\n%s", d.Status(), strings.Join(d.Logs(), "\n"))
	}
	sendATT([]byte{0x1B, 0x15, 0x00, 0x04})
	select {
	case ev := <-koEventCh:
		if ev != "KRemoteNextHighlight?key=down%3Aclick" {
			t.Fatalf("expected KRemoteNextHighlight?key=down%%3Aclick after reconnect, got %q", ev)
		}
	case <-ctx.Done():
		t.Fatalf("timed out waiting for highlight event after reconnect")
	}
	sendATT([]byte{0x1B, 0x15, 0x00, 0x00})
	// A sleeping remote drops its link. After three failures the controller
	// should scan at lower duty, and suspend must cancel that pending scan.
	outOfRange.Store(true)
	_, _ = ctrlTr.Write([]byte{0x04, 0x05, 4, 0, 0x40, 0, 0x08})
	wantWindow := func(want uint16) {
		t.Helper()
		select {
		case got := <-windows:
			if got != want {
				t.Fatalf("window got %d want %d", got, want)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("no controller command for window %d", want)
		}
	}
	for _, w := range []uint16{48, 48, 48, 24} {
		wantWindow(w)
	}
	power(true)
	wantWindow(0)
	power(true)
	d.wakeReconnect()
	select {
	case <-windows:
		t.Fatal("auto reconnect during suspend")
	case <-time.After(200 * time.Millisecond):
	}
	power(false)
	wantWindow(48)
	// Keep diagnostics useful without retaining dictated text.
	if strings.Contains(strings.Join(d.Logs(), "\n"), "请帮我总结第三章的核心论点") {
		t.Fatal("transcript written to diagnostic log")
	}
}

func TestDefaultKeyMapMatchesPlugin(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "koreader", "kremote.koplugin", "runtime", "config.default.json"))
	if err != nil {
		t.Fatal(err)
	}
	var packaged Config
	if err := json.Unmarshal(data, &packaged); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	fresh, err := LoadConfig(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if len(fresh.KeyMap) != 20 || fresh.KeyMap["netflix:click"] != "ShowToc" || fresh.KeyMap["input:click"] != "KRemoteToggleCursor" || packaged.KeyMapVersion != fresh.KeyMapVersion || !maps.Equal(fresh.KeyMap, packaged.KeyMap) {
		t.Fatalf("inconsistent default maps: daemon %v, plugin %v", fresh.KeyMap, packaged.KeyMap)
	}
	existing := KeyMapDict{"home:click": "ToggleNightMode", "input:click": "ShowBookStatus"}
	saved := Config{KeyMapVersion: 4, KeyMap: maps.Clone(existing)}
	if got := saved.WithDefaults(dir).KeyMap; !maps.Equal(got, existing) {
		t.Fatalf("upgrade changed custom or unbound keys: %v", got)
	}
}

func TestConfigLuaEmptyTableCompatibility(t *testing.T) {
	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.json")
	raw := []byte(`{"devices":{},"key_map":[],"voice_gain_db":0}`)
	if err := os.WriteFile(cfgPath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	cfg, err := LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("LoadConfig with Lua empty tables failed: %v", err)
	}
	if cfg.RestoreStockBTOnExit {
		t.Fatalf("expected RestoreStockBTOnExit to preserve default false (power-saving) when omitted")
	}
	if cfg.VoiceGainDB != 0 {
		t.Fatalf("expected VoiceGainDB=0, got %v", cfg.VoiceGainDB)
	}
	if len(cfg.Devices) != 0 || cfg.Devices == nil {
		t.Fatalf("expected empty non-nil Devices, got %#v", cfg.Devices)
	}
	if len(cfg.KeyMap) != 0 || cfg.KeyMap == nil {
		t.Fatalf("expected empty non-nil KeyMap, got %#v", cfg.KeyMap)
	}

	// Verify POST /config via HTTP handler also tolerates Lua empty tables
	d := NewDaemon("test", cfgPath, DefaultConfig(tmpDir))
	handler := d.buildHTTPHandler()
	srv := httptest.NewServer(handler)
	defer srv.Close()

	resp, err := http.Post(srv.URL+"/config", "application/json", bytes.NewReader(raw))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("POST /config with Lua empty tables failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()
	got := d.GetConfig()
	if got.RestoreStockBTOnExit || got.VoiceGainDB != 0 || len(got.Devices) != 0 || len(got.KeyMap) != 0 {
		t.Fatalf("unexpected GetConfig after POST: %+v", got)
	}

	// Regression test for PW6 crash.log: GET /config and GET /status with 0 paired devices
	// must marshal empty slices/maps as [] / {} and NEVER as JSON null.
	for _, ep := range []string{"/config", "/status"} {
		r, err := http.Get(srv.URL + ep)
		if err != nil || r.StatusCode != 200 {
			t.Fatalf("GET %s failed: err=%v resp=%v", ep, err, r)
		}
		bodyBytes, _ := io.ReadAll(r.Body)
		r.Body.Close()
		bodyStr := string(bodyBytes)
		if strings.Contains(bodyStr, ":null") || strings.Contains(bodyStr, ": null") {
			t.Fatalf("GET %s produced JSON null which crashes KOReader rapidjson: %s", ep, bodyStr)
		}
	}
}

func TestExternalDataDirMigration(t *testing.T) {
	extDir := filepath.Join(t.TempDir(), "settings", "kremote")
	if err := os.MkdirAll(extDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(extDir, "config.json")
	legacyJSON := []byte(`{
		"data_dir": "/mnt/us/koreader/plugins/kremote.koplugin/runtime",
		"ai": {"api_key": "sk-keep-me", "model": "deepseek-chat"},
		"key_map_version": 4,
		"key_map": {"left:click": "GotoViewRel/-1"}
	}`)
	if err := os.WriteFile(cfgPath, legacyJSON, 0o600); err != nil {
		t.Fatal(err)
	}

	cfg, err := LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("LoadConfig failed: %v", err)
	}
	if cfg.DataDir != extDir {
		t.Fatalf("expected legacy runtime data_dir rewritten to %q, got %q", extDir, cfg.DataDir)
	}
	if cfg.AI.APIKey != "sk-keep-me" || cfg.AI.Model != "deepseek-chat" {
		t.Fatalf("expected user AI settings preserved, got %+v", cfg.AI)
	}
	// Verify rewritten data_dir was persisted back to config.json on disk
	savedBytes, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(savedBytes), "kremote.koplugin/runtime") {
		t.Fatalf("persisted config.json still contains legacy plugin runtime path: %s", string(savedBytes))
	}

	// Verify UpdateConfig refuses to regress data_dir back into kremote.koplugin/runtime
	d := NewDaemon("v0.5.0", cfgPath, cfg)
	regressed := cfg
	regressed.DataDir = "/mnt/us/koreader/plugins/kremote.koplugin/runtime"
	if err := d.UpdateConfig(regressed); err != nil {
		t.Fatalf("UpdateConfig failed: %v", err)
	}
	if got := d.GetConfig().DataDir; got != extDir {
		t.Fatalf("expected UpdateConfig to keep external DataDir %q, got %q", extDir, got)
	}
}

func TestDaemonRecoversFromClosedHCITransportAfterDeepSleep(t *testing.T) {
	serveMinimalController := func(ctrlTr ble.Transport) {
		localAddr, _ := ble.ParseAddr("AA:BB:CC:DD:EE:09")
		go func() {
			buf := make([]byte, 1024)
			for {
				n, err := ctrlTr.Read(buf)
				if err != nil || n == 0 {
					return
				}
				pkt := buf[:n]
				if pkt[0] != 0x01 || len(pkt) < 3 {
					continue
				}
				opcode := binary.LittleEndian.Uint16(pkt[1:3])
				sendCC := func(extra ...byte) {
					out := make([]byte, 6+len(extra))
					out[0] = 0x04
					out[1] = 0x0E
					out[2] = byte(3 + len(extra))
					out[3] = 1
					binary.LittleEndian.PutUint16(out[4:6], opcode)
					copy(out[6:], extra)
					_, _ = ctrlTr.Write(out)
				}
				switch opcode {
				case 0x0C03, 0x0C01, 0x2001, 0x200B, 0x200C:
					sendCC(0x00)
				case 0x1009:
					le := localAddr.LEBytes()
					sendCC(0x00, le[0], le[1], le[2], le[3], le[4], le[5])
				case 0x1005:
					sendCC(0x00, 0x00, 0x04, 0x40, 0x04, 0x00, 0x04, 0x00)
				case 0x2002:
					sendCC(0x00, 0xFB, 0x00, 0x04)
				case 0x2003:
					sendCC(0x00, 0x21, 0, 0, 0, 0, 0, 0, 0)
				}
			}
		}()
	}

	host1, ctrl1 := ble.MemoryTransportPair()
	defer ctrl1.Close()
	serveMinimalController(ctrl1)

	host2, ctrl2 := ble.MemoryTransportPair()
	defer host2.Close()
	defer ctrl2.Close()
	serveMinimalController(ctrl2)

	var opens atomic.Int32
	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.json")
	cfg := DefaultConfig(tmpDir)
	cfg.ControlListen = "127.0.0.1:0"

	d := NewDaemon("test", cfgPath, cfg)
	d.OpenTransport = func(context.Context, string, func(string, ...any)) (ble.Transport, error) {
		if opens.Add(1) == 1 {
			return host1, nil
		}
		return host2, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer d.Stop(context.Background())

	if !d.Status().BTReady {
		t.Fatal("expected initial BTReady=true")
	}

	// Simulate Kindle deep sleep resetting /dev/stpbt
	d.setSuspended(true)
	_ = host1.Close()
	_ = ctrl1.Close()

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && d.Status().BTReady {
		time.Sleep(10 * time.Millisecond)
	}
	if d.Status().BTReady {
		t.Fatal("expected BTReady=false after underlying HCI transport died")
	}

	// Resume should trigger automatic controller re-init (or Scan should recover on demand)
	d.setSuspended(false)
	if _, err := d.Scan(ctx, 50*time.Millisecond); err != nil {
		t.Fatalf("Scan after deep-sleep HCI recovery failed: %v", err)
	}
	if !d.Status().BTReady || opens.Load() < 2 {
		t.Fatalf("expected HCI transport re-initialized after wake, btReady=%v opens=%d", d.Status().BTReady, opens.Load())
	}
}

func TestDaemonRecoversZombieActiveLinkAcrossDeepSleepWithoutTransportEOF(t *testing.T) {
	// Reproduces real Kindle PW6 /dev/stpbt behavior across 1h+ STR/S2H sleep:
	// 1. User locks screen while reading with an active remote link.
	// 2. MediaTek /dev/stpbt neither emits EOF/POLLHUP nor delivers HCI Disconnection Complete (0x05)
	//    after CONSYS BT sub-core suspends/resets.
	// 3. Unlocking must evict any zombie activeLink, reopen /dev/stpbt, re-init HCI, and auto-reconnect.
	koLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer koLn.Close()

	koEventCh := make(chan string, 16)
	go func() {
		for {
			conn, err := koLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				br := bufio.NewReader(c)
				reqLine, err := br.ReadString('\n')
				if err != nil {
					return
				}
				for {
					line, err := br.ReadString('\n')
					if err != nil || line == "\r\n" || line == "\n" {
						break
					}
				}
				parts := strings.Fields(reqLine)
				if len(parts) >= 2 && strings.HasPrefix(parts[1], "/koreader/event/") {
					koEventCh <- strings.TrimPrefix(parts[1], "/koreader/event/")
				}
				_, _ = c.Write([]byte("HTTP/1.0 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"))
			}(conn)
		}
	}()

	peerAddr, _ := ble.ParseAddr("4C:CC:52:03:1A:26")
	localAddr, _ := ble.ParseAddr("00:00:46:67:61:01")
	var preq, pres [7]byte
	var sr [16]byte
	_, _ = rand.Read(sr[:])

	type mockCtrl struct {
		host   ble.Transport
		ctrl   ble.Transport
		frozen atomic.Bool
		closed atomic.Bool
	}

	newMockCtrl := func() *mockCtrl {
		hostTr, ctrlTr := ble.MemoryTransportPair()
		mc := &mockCtrl{
			host: &closeTrackingTransport{Transport: hostTr, onClose: func() { _ = ctrlTr.Close() }},
			ctrl: ctrlTr,
		}
		origClose := mc.host
		mc.host = &closeTrackingTransport{
			Transport: origClose,
			onClose:   func() { mc.closed.Store(true) },
		}

		sendACL := func(cid uint16, sdu []byte) {
			pkt := make([]byte, 9+len(sdu))
			pkt[0] = 0x02
			binary.LittleEndian.PutUint16(pkt[1:3], 0x0200|(0x02<<12))
			binary.LittleEndian.PutUint16(pkt[3:5], uint16(4+len(sdu)))
			binary.LittleEndian.PutUint16(pkt[5:7], uint16(len(sdu)))
			binary.LittleEndian.PutUint16(pkt[7:9], cid)
			copy(pkt[9:], sdu)
			_, _ = ctrlTr.Write(pkt)
		}
		sendATT := func(sdu []byte) { sendACL(0x0004, sdu) }

		go func() {
			buf := make([]byte, 2048)
			for {
				n, err := ctrlTr.Read(buf)
				if err != nil || n == 0 {
					return
				}
				if mc.frozen.Load() {
					// Simulate CONSYS BT sub-core silently unresponsive after deep sleep (no EOF, no events).
					continue
				}
				pkt := buf[:n]
				switch pkt[0] {
				case 0x01:
					opcode := binary.LittleEndian.Uint16(pkt[1:3])
					sendCC := func(extra ...byte) {
						out := make([]byte, 6+len(extra))
						out[0] = 0x04
						out[1] = 0x0E
						out[2] = byte(3 + len(extra))
						out[3] = 1
						binary.LittleEndian.PutUint16(out[4:6], opcode)
						copy(out[6:], extra)
						_, _ = ctrlTr.Write(out)
					}
					switch opcode {
					case 0x0C03, 0x0C01, 0x2001, 0x200B, 0x200E:
						sendCC(0x00)
					case 0x1009:
						le := localAddr.LEBytes()
						sendCC(0x00, le[0], le[1], le[2], le[3], le[4], le[5])
					case 0x1005:
						sendCC(0x00, 0x00, 0x04, 0x40, 0x04, 0x00, 0x04, 0x00)
					case 0x2002:
						sendCC(0x00, 0xFB, 0x00, 0x04)
					case 0x2003:
						sendCC(0x00, 0x21, 0, 0, 0, 0, 0, 0, 0)
					case 0x200C:
						sendCC(0x00)
						if len(pkt) >= 5 && pkt[4] == 0x01 {
							ad := []byte{0x0B, 0x09, 'C', 'h', 'r', 'o', 'm', 'e', 'c', 'a', 's', 't', 0x03, 0x03, 0x12, 0x18}
							le := peerAddr.LEBytes()
							ev := make([]byte, 15+len(ad))
							ev[0] = 0x04
							ev[1] = 0x3E
							ev[2] = byte(12 + len(ad))
							ev[3] = 0x02
							ev[4] = 1
							copy(ev[7:13], le[:])
							ev[13] = byte(len(ad))
							copy(ev[14:], ad)
							ev[14+len(ad)] = 0xD2
							_, _ = ctrlTr.Write(ev)
						}
					case 0x200D:
						_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
						le := peerAddr.LEBytes()
						_, _ = ctrlTr.Write([]byte{
							0x04, 0x3E, 19, 0x01, 0x00, 0x00, 0x02, 0x00, 0x00,
							le[0], le[1], le[2], le[3], le[4], le[5], 0x09, 0, 0, 0, 0xF4, 0x01, 0,
						})
					case 0x2019:
						_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
						_, _ = ctrlTr.Write([]byte{0x04, 0x08, 4, 0x00, 0x00, 0x02, 0x01})
					case 0x0406:
						_, _ = ctrlTr.Write([]byte{0x04, 0x0F, 4, 0, 1, pkt[1], pkt[2]})
						_, _ = ctrlTr.Write([]byte{0x04, 0x05, 4, 0x00, 0x00, 0x02, 0x16})
					}
				case 0x02:
					if len(pkt) < 9 {
						continue
					}
					_, _ = ctrlTr.Write([]byte{0x04, 0x13, 5, 1, 0x00, 0x02, 0x01, 0x00})
					cid := binary.LittleEndian.Uint16(pkt[7:9])
					sdu := pkt[9:]
					switch cid {
					case 0x0006:
						switch sdu[0] {
						case 0x01:
							copy(preq[:], sdu[:7])
							pres = [7]byte{0x02, 0x03, 0x00, 0x01, 16, 0x00, 0x01}
							sendACL(0x0006, pres[:])
						case 0x03:
							sconf := legacyC1(sr, preq, pres, 0, localAddr, 0, peerAddr)
							sendACL(0x0006, append([]byte{0x03}, revBytes(sconf[:])...))
						case 0x04:
							sendACL(0x0006, append([]byte{0x04}, revBytes(sr[:])...))
							encInfo := make([]byte, 17)
							encInfo[0] = 0x06
							copy(encInfo[1:17], []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16})
							sendACL(0x0006, encInfo)
							sendACL(0x0006, []byte{0x07, 0xD0, 0x60, 0, 0, 0, 0, 0, 0, 0, 0})
						}
					case 0x0004:
						switch sdu[0] {
						case 0x02:
							sendATT([]byte{0x03, 247, 0})
						case 0x10:
							if binary.LittleEndian.Uint16(sdu[1:3]) == 0x0001 {
								sendATT([]byte{0x11, 6, 0x10, 0x00, 0x1F, 0x00, 0x12, 0x18})
							} else {
								sendATT([]byte{0x01, 0x10, sdu[1], sdu[2], 0x0A})
							}
						case 0x08:
							if binary.LittleEndian.Uint16(sdu[1:3]) == 0x0010 {
								sendATT([]byte{
									0x09, 7,
									0x11, 0x00, 0x02, 0x12, 0x00, 0x4B, 0x2A,
									0x14, 0x00, 0x12, 0x15, 0x00, 0x4D, 0x2A,
								})
							} else {
								sendATT([]byte{0x01, 0x08, sdu[1], sdu[2], 0x0A})
							}
						case 0x04:
							if binary.LittleEndian.Uint16(sdu[1:3]) == 0x0016 {
								sendATT([]byte{0x05, 1, 0x16, 0x00, 0x02, 0x29, 0x17, 0x00, 0x08, 0x29})
							} else {
								sendATT([]byte{0x01, 0x04, sdu[1], sdu[2], 0x0A})
							}
						case 0x0A:
							h := binary.LittleEndian.Uint16(sdu[1:3])
							switch h {
							case 0x0017:
								sendATT([]byte{0x0B, 0x01, 0x01})
							case 0x0012:
								sendATT(append([]byte{0x0B}, g9n9n.IndexedConsumerDescriptor...))
							default:
								sendATT([]byte{0x0B})
							}
						case 0x12:
							sendATT([]byte{0x13})
						}
					}
				}
			}
		}()
		return mc
	}

	ctrls := []*mockCtrl{newMockCtrl(), newMockCtrl(), newMockCtrl()}
	defer func() {
		for _, c := range ctrls {
			_ = c.host.Close()
			_ = c.ctrl.Close()
		}
	}()

	var openIdx atomic.Int32
	var sleptNs atomic.Int64
	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.json")
	cfg := DefaultConfig(tmpDir)
	cfg.ControlListen = "127.0.0.1:0"
	cfg.KOReaderAddr = koLn.Addr().String()

	d := NewDaemon("test", cfgPath, cfg)
	d.SleepClock = func() time.Duration { return time.Duration(sleptNs.Load()) }
	d.OpenTransport = func(context.Context, string, func(string, ...any)) (ble.Transport, error) {
		idx := int(openIdx.Add(1)) - 1
		if idx >= len(ctrls) {
			idx = len(ctrls) - 1
		}
		return ctrls[idx].host, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer d.Stop(context.Background())

	if err := d.PairDevice(ctx, peerAddr.String(), 0, "Chromecast Remote"); err != nil {
		t.Fatalf("PairDevice: %v", err)
	}
	if !d.Status().Connected {
		t.Fatal("expected initial remote Connected=true")
	}

	postPower := func(path string) {
		t.Helper()
		res, err := http.Post("http://"+d.ControlAddr()+path, "application/json", nil)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 200 {
			t.Fatalf("POST %s status=%d", path, res.StatusCode)
		}
	}

	waitConnected := func(want bool, label string) {
		t.Helper()
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			if d.Status().Connected == want {
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("%s: timed out waiting for Connected=%v (got %+v)\nlogs:\n%s", label, want, d.Status(), strings.Join(d.Logs(), "\n"))
	}

	injectRightClick := func(mc *mockCtrl, label string) {
		t.Helper()
		pushATT := func(sdu []byte) {
			pkt := make([]byte, 9+len(sdu))
			pkt[0] = 0x02
			binary.LittleEndian.PutUint16(pkt[1:3], 0x0200|(0x02<<12))
			binary.LittleEndian.PutUint16(pkt[3:5], uint16(4+len(sdu)))
			binary.LittleEndian.PutUint16(pkt[5:7], uint16(len(sdu)))
			binary.LittleEndian.PutUint16(pkt[7:9], 0x0004)
			copy(pkt[9:], sdu)
			_, _ = mc.ctrl.Write(pkt)
		}
		// Index 6 in G9N9N IndexedConsumerDescriptor -> BtnRight -> GotoViewRel/1
		pushATT([]byte{0x1B, 0x15, 0x00, 0x06})
		pushATT([]byte{0x1B, 0x15, 0x00, 0x00})
		select {
		case ev := <-koEventCh:
			if !strings.HasPrefix(ev, "GotoViewRel/1") {
				t.Fatalf("%s: expected GotoViewRel/1, got %q", label, ev)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("%s: timed out waiting for remote key delivery after wake", label)
		}
	}

	// Case A: Normal lockscreen (/suspend) -> 81m deep sleep (transport stays open, frozen) -> unlock (/resume)
	postPower("/suspend")
	waitConnected(false, "active link released on suspend")
	ctrls[0].frozen.Store(true)
	sleptNs.Add(int64(4874 * time.Second))

	postPower("/resume")
	waitConnected(true, "auto-reconnect after /suspend + deep sleep + /resume")
	if !ctrls[0].closed.Load() || openIdx.Load() != 2 {
		t.Fatalf("expected stale pre-sleep transport closed and reopened once: closed0=%v openIdx=%d", ctrls[0].closed.Load(), openIdx.Load())
	}
	injectRightClick(ctrls[1], "post-wake key press (Case A)")

	// Case B: Kernel freezes BEFORE /suspend arrives (zombie activeLink + frozen open transport, no 0x05 event),
	// followed by duplicate /resume calls from multiple KOReader widget instances on unlock.
	ctrls[1].frozen.Store(true)
	sleptNs.Add(int64(3800 * time.Second))
	postPower("/resume")
	postPower("/resume") // back-to-back duplicate /resume must be idempotent
	waitConnected(true, "auto-reconnect from zombie activeLink when /suspend was missed")
	if !ctrls[1].closed.Load() || openIdx.Load() != 3 {
		t.Fatalf("expected zombie transport closed and reopened to ctrl[2]: closed1=%v openIdx=%d", ctrls[1].closed.Load(), openIdx.Load())
	}
	injectRightClick(ctrls[2], "post-wake key press (Case B)")
}

type closeTrackingTransport struct {
	ble.Transport
	once    atomic.Bool
	onClose func()
}

func (c *closeTrackingTransport) Close() error {
	if c.once.CompareAndSwap(false, true) && c.onClose != nil {
		c.onClose()
	}
	return c.Transport.Close()
}
