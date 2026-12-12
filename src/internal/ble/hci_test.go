package ble

import (
	"context"
	"encoding/binary"
	"testing"
	"time"
)

func TestAddrAndUUIDHelpers(t *testing.T) {
	a, err := ParseAddr("aa:bb:cc:dd:ee:ff")
	if err != nil {
		t.Fatalf("ParseAddr: %v", err)
	}
	if a.String() != "AA:BB:CC:DD:EE:FF" {
		t.Fatalf("got %s", a.String())
	}
	le := a.LEBytes()
	if le != [6]byte{0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA} {
		t.Fatalf("unexpected LEBytes: %x", le)
	}
	if AddrFromLE(le[:]) != a {
		t.Fatalf("AddrFromLE roundtrip failed")
	}

	u16 := UUID16(0x1812)
	if !u16.Is16Bit() || u16.Short16() != 0x1812 || u16.String() != "1812" {
		t.Fatalf("unexpected 16-bit UUID: %+v", u16)
	}
	atvv, err := ParseUUID("AB5E0001-5A21-4F05-BC7D-AF01F617B664")
	if err != nil {
		t.Fatalf("ParseUUID: %v", err)
	}
	if atvv.Is16Bit() || atvv.String() != "AB5E0001-5A21-4F05-BC7D-AF01F617B664" {
		t.Fatalf("unexpected 128-bit UUID: %s", atvv.String())
	}
	atvvRound, err := UUIDFromLE(atvv.LEBytes())
	if err != nil || atvvRound != atvv {
		t.Fatalf("UUIDFromLE roundtrip failed: %v, %s", err, atvvRound)
	}
}

func TestHCIInitScanConnectACLReassembly(t *testing.T) {
	hostTr, ctrlTr := MemoryTransportPair()
	defer hostTr.Close()
	defer ctrlTr.Close()

	hci := NewHCI(hostTr, t.Logf)
	defer hci.Close()

	// Mock BLE Controller loop
	ctrlDone := make(chan struct{})
	go func() {
		defer close(ctrlDone)
		buf := make([]byte, 1024)
		for {
			n, err := ctrlTr.Read(buf)
			if err != nil || n == 0 {
				return
			}
			pkt := buf[:n]
			if pkt[0] != h4Command || len(pkt) < 4 {
				continue
			}
			opcode := binary.LittleEndian.Uint16(pkt[1:3])
			params := pkt[4:]
			sendCmdComplete := func(extra ...byte) {
				out := make([]byte, 6+len(extra))
				out[0] = h4Event
				out[1] = evtCommandComplete
				out[2] = byte(3 + len(extra))
				out[3] = 1
				binary.LittleEndian.PutUint16(out[4:6], opcode)
				copy(out[6:], extra)
				_, _ = ctrlTr.Write(out)
			}
			sendCmdStatus := func(status uint8) {
				out := []byte{h4Event, evtCommandStatus, 4, status, 1, pkt[1], pkt[2]}
				_, _ = ctrlTr.Write(out)
			}

			switch opcode {
			case ocReset, ocSetEventMask, ocLESetEventMask, ocLESetScanParameters:
				sendCmdComplete(0x00)
			case ocReadBDAddr:
				sendCmdComplete(0x00, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11)
			case ocReadBufferSize:
				sendCmdComplete(0x00, 0x00, 0x04, 0x40, 0x04, 0x00, 0x04, 0x00)
			case ocLEReadBufferSize:
				sendCmdComplete(0x00, 0xFB, 0x00, 0x04) // MTU=251, 4 pkts
			case ocLEReadLocalSupportedFeatures:
				sendCmdComplete(0x00, 0x21, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
			case ocLESetScanEnable:
				sendCmdComplete(0x00)
				if len(params) >= 1 && params[0] == 0x01 {
					// Emit an LE Advertising Report for "Chromecast"
					ad := []byte{
						0x0B, 0x09, 'C', 'h', 'r', 'o', 'm', 'e', 'c', 'a', 's', 't',
						0x03, 0x03, 0x12, 0x18,
					}
					ev := make([]byte, 3+1+1+9+len(ad)+1)
					ev[0] = h4Event
					ev[1] = evtLEMeta
					ev[2] = byte(1 + 1 + 9 + len(ad) + 1)
					ev[3] = leSubAdvReport
					ev[4] = 1    // num reports
					ev[5] = 0x00 // ADV_IND
					ev[6] = 0x00 // Public
					copy(ev[7:13], []byte{0x01, 0x02, 0x03, 0x04, 0x05, 0xAA})
					ev[13] = byte(len(ad))
					copy(ev[14:], ad)
					ev[14+len(ad)] = 0xCE // -50 dBm
					_, _ = ctrlTr.Write(ev)
				}
			case ocLECreateConnection:
				sendCmdStatus(0x00)
				// Emit LE Connection Complete
				ev := []byte{
					h4Event, evtLEMeta, 19, leSubConnComplete,
					0x00,       // status
					0x40, 0x00, // handle 0x0040
					0x00,                                     // role central
					0x00,                                     // peer addr type public
					0x01, 0x02, 0x03, 0x04, 0x05, 0xAA,       // peer addr
					0x18, 0x00, 0x00, 0x00, 0xF4, 0x01, 0x00, // interval/latency/timeout/mca
				}
				_, _ = ctrlTr.Write(ev)
			}
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	if err := hci.Init(ctx); err != nil {
		t.Fatalf("Init: %v", err)
	}
	if hci.LocalAddr().String() != "11:22:33:44:55:66" {
		t.Fatalf("LocalAddr = %s", hci.LocalAddr())
	}

	foundCh := make(chan AdvReport, 1)
	scanCtx, scanCancel := context.WithTimeout(ctx, time.Second)
	go func() {
		_ = hci.Scan(scanCtx, func(r AdvReport) {
			select {
			case foundCh <- r:
				scanCancel()
			default:
			}
		})
	}()
	rep := <-foundCh
	if rep.Name != "Chromecast" || rep.Address.String() != "AA:05:04:03:02:01" || len(rep.Service16) != 1 || rep.Service16[0] != 0x1812 {
		t.Fatalf("unexpected AdvReport: %+v", rep)
	}

	link, err := hci.Connect(ctx, rep.Address, rep.AddressType)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}

	// Test segmented ACL reassembly (2 fragments -> 1 L2CAP SDU on CID 0x0004)
	gotSDU := make(chan []byte, 1)
	link.L2CAP().Register(cidATT, func(sdu []byte) {
		gotSDU <- sdu
	})

	// SDU = 8 bytes, L2CAP len = 8 -> total ACL payload = 12 bytes, split into 7 + 5
	frag1 := []byte{
		h4ACL,
		0x40, 0x20, // handle 0x0040 | PB=0x02 (start)
		0x07, 0x00, // len 7
		0x08, 0x00, // l2cap len 8
		0x04, 0x00, // cidATT
		0xAA, 0xBB, 0xCC,
	}
	frag2 := []byte{
		h4ACL,
		0x40, 0x10, // handle 0x0040 | PB=0x01 (continue)
		0x05, 0x00, // len 5
		0xDD, 0xEE, 0xFF, 0x11, 0x22,
	}
	_, _ = ctrlTr.Write(frag1)
	_, _ = ctrlTr.Write(frag2)

	sdu := <-gotSDU
	if string(sdu) != string([]byte{0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22}) {
		t.Fatalf("unexpected reassembled SDU: %x", sdu)
	}

	_ = hci.Close()
	<-ctrlDone
}
