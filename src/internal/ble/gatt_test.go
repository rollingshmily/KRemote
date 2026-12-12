package ble

import (
	"context"
	"encoding/binary"
	"testing"
	"time"
)

func TestGATTDiscoveryReadBlobSubscribeAndAuthRetry(t *testing.T) {
	hostTr, ctrlTr := MemoryTransportPair()
	defer hostTr.Close()
	defer ctrlTr.Close()

	hci := NewHCI(hostTr, t.Logf)
	defer hci.Close()

	peerAddr, _ := ParseAddr("10:20:30:40:50:60")
	localAddr, _ := ParseAddr("00:11:22:33:44:55")

	// Prepare a 50-byte HID Report Map to exercise ReadBlob at MTU=23 (chunk size 22)
	longReportMap := make([]byte, 50)
	for i := range longReportMap {
		longReportMap[i] = byte(i + 1)
	}

	sendATT := func(sdu []byte) {
		pkt := make([]byte, 9+len(sdu))
		pkt[0] = h4ACL
		binary.LittleEndian.PutUint16(pkt[1:3], 0x0040|(0x02<<12))
		binary.LittleEndian.PutUint16(pkt[3:5], uint16(4+len(sdu)))
		binary.LittleEndian.PutUint16(pkt[5:7], uint16(len(sdu)))
		binary.LittleEndian.PutUint16(pkt[7:9], cidATT)
		copy(pkt[9:], sdu)
		_, _ = ctrlTr.Write(pkt)
	}

	atvvUUID := MustParseUUID("AB5E0001-5A21-4F05-BC7D-AF01F617B664")
	atvvAudioUUID := MustParseUUID("AB5E0003-5A21-4F05-BC7D-AF01F617B664")

	go func() {
		buf := make([]byte, 2048)
		encrypted := false
		for {
			n, err := ctrlTr.Read(buf)
			if err != nil || n == 0 {
				return
			}
			pkt := buf[:n]
			switch pkt[0] {
			case h4Command:
				opcode := binary.LittleEndian.Uint16(pkt[1:3])
				sendCC := func(extra ...byte) {
					out := make([]byte, 6+len(extra))
					out[0] = h4Event
					out[1] = evtCommandComplete
					out[2] = byte(3 + len(extra))
					out[3] = 1
					binary.LittleEndian.PutUint16(out[4:6], opcode)
					copy(out[6:], extra)
					_, _ = ctrlTr.Write(out)
				}
				switch opcode {
				case ocReset, ocSetEventMask, ocLESetEventMask:
					sendCC(0x00)
				case ocReadBDAddr:
					le := localAddr.LEBytes()
					sendCC(0x00, le[0], le[1], le[2], le[3], le[4], le[5])
				case ocReadBufferSize:
					sendCC(0x00, 0x00, 0x04, 0x40, 0x04, 0x00, 0x04, 0x00)
				case ocLEReadBufferSize:
					sendCC(0x00, 0xFB, 0x00, 0x04)
				case ocLEReadLocalSupportedFeatures:
					sendCC(0x00, 0x21, 0, 0, 0, 0, 0, 0, 0)
				case ocLECreateConnection:
					_, _ = ctrlTr.Write([]byte{h4Event, evtCommandStatus, 4, 0, 1, pkt[1], pkt[2]})
					le := peerAddr.LEBytes()
					_, _ = ctrlTr.Write([]byte{
						h4Event, evtLEMeta, 19, leSubConnComplete, 0x00, 0x40, 0x00, 0x00, AddrPublic,
						le[0], le[1], le[2], le[3], le[4], le[5], 0x18, 0, 0, 0, 0xF4, 0x01, 0,
					})
				case ocLEStartEncryption:
					encrypted = true
					_, _ = ctrlTr.Write([]byte{h4Event, evtCommandStatus, 4, 0, 1, pkt[1], pkt[2]})
					_, _ = ctrlTr.Write([]byte{h4Event, evtEncryptionChange, 4, 0x00, 0x40, 0x00, 0x01})
				}
			case h4ACL:
				if len(pkt) < 9 {
					continue
				}
				_, _ = ctrlTr.Write([]byte{h4Event, evtNumCompletedPackets, 5, 1, 0x40, 0x00, 0x01, 0x00})
				cid := binary.LittleEndian.Uint16(pkt[7:9])
				sdu := pkt[9:]
				if cid != cidATT || len(sdu) == 0 {
					continue
				}
				switch sdu[0] {
				case attExchangeMTUReq:
					sendATT([]byte{attExchangeMTURsp, 23, 0}) // force 23 to test ReadBlob
				case attReadByGroupTypeReq:
					start := binary.LittleEndian.Uint16(sdu[1:3])
					if start == 1 {
						// Service 1: HID (0x1812) 0x0010..0x001F
						sendATT([]byte{attReadByGroupTypeRsp, 6, 0x10, 0x00, 0x1F, 0x00, 0x12, 0x18})
					} else if start == 0x0020 {
						// Service 2: ATVV 128-bit 0x0020..0x002F
						rsp := make([]byte, 2+20)
						rsp[0] = attReadByGroupTypeRsp
						rsp[1] = 20
						binary.LittleEndian.PutUint16(rsp[2:4], 0x0020)
						binary.LittleEndian.PutUint16(rsp[4:6], 0x002F)
						copy(rsp[6:22], atvvUUID.LEBytes())
						sendATT(rsp)
					} else {
						sendATT([]byte{attErrorRsp, attReadByGroupTypeReq, sdu[1], sdu[2], attErrAttributeNotFound})
					}
				case attReadByTypeReq:
					start := binary.LittleEndian.Uint16(sdu[1:3])
					if start == 0x0010 {
						// HID Report Map char: decl 0x0011, props 0x02 (read), val 0x0012, UUID 0x2A4B
						sendATT([]byte{attReadByTypeRsp, 7, 0x11, 0x00, 0x02, 0x12, 0x00, 0x4B, 0x2A})
					} else if start == 0x0020 {
						// ATVV Audio char: decl 0x0021, props 0x10 (notify), val 0x0022
						rsp := make([]byte, 2+21)
						rsp[0] = attReadByTypeRsp
						rsp[1] = 21
						binary.LittleEndian.PutUint16(rsp[2:4], 0x0021)
						rsp[4] = 0x10
						binary.LittleEndian.PutUint16(rsp[5:7], 0x0022)
						copy(rsp[7:23], atvvAudioUUID.LEBytes())
						sendATT(rsp)
					} else {
						sendATT([]byte{attErrorRsp, attReadByTypeReq, sdu[1], sdu[2], attErrAttributeNotFound})
					}
				case attFindInformationReq:
					start := binary.LittleEndian.Uint16(sdu[1:3])
					if start == 0x0023 {
						sendATT([]byte{attFindInformationRsp, 1, 0x23, 0x00, 0x02, 0x29}) // CCCD 0x2902
					} else {
						sendATT([]byte{attErrorRsp, attFindInformationReq, sdu[1], sdu[2], attErrAttributeNotFound})
					}
				case attReadReq:
					h := binary.LittleEndian.Uint16(sdu[1:3])
					if h == 0x0012 {
						if !encrypted {
							sendATT([]byte{attErrorRsp, attReadReq, sdu[1], sdu[2], attErrInsufficientAuth})
							continue
						}
						rsp := append([]byte{attReadRsp}, longReportMap[:22]...)
						sendATT(rsp)
					}
				case attReadBlobReq:
					off := int(binary.LittleEndian.Uint16(sdu[3:5]))
					end := off + 22
					if end > len(longReportMap) {
						end = len(longReportMap)
					}
					rsp := append([]byte{attReadBlobRsp}, longReportMap[off:end]...)
					sendATT(rsp)
				case attWriteReq:
					h := binary.LittleEndian.Uint16(sdu[1:3])
					sendATT([]byte{attWriteRsp})
					if h == 0x0023 {
						// Send a notification on 0x0022 right after CCCD enabled
						sendATT([]byte{attHandleValueNotify, 0x22, 0x00, 0xDE, 0xAD, 0xBE, 0xEF})
					}
				}
			}
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := hci.Init(ctx); err != nil {
		t.Fatalf("Init: %v", err)
	}
	link, err := hci.Connect(ctx, peerAddr, AddrPublic)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}

	// Pre-populate KeyStore so auth retry restores encryption seamlessly
	ks := NewKeyStore("")
	_ = ks.Put(BondingKeys{
		PeerAddr: peerAddr.String(),
		SC:       true,
		LTKHex:   "00112233445566778899aabbccddeeff",
		RandHex:  "0000000000000000",
	})
	smp := NewSMP(link, ks, [16]byte{}, t.Logf)
	gatt := NewGATTClient(link, smp, t.Logf)

	mtu, err := gatt.ExchangeMTU(ctx, 247)
	if err != nil || mtu != 23 {
		t.Fatalf("ExchangeMTU got mtu=%d err=%v", mtu, err)
	}

	services, err := gatt.DiscoverServiceTree(ctx)
	if err != nil {
		t.Fatalf("DiscoverServiceTree: %v", err)
	}
	if len(services) != 2 || services[0].UUID != UUIDHIDService || services[1].UUID != atvvUUID {
		t.Fatalf("unexpected services: %+v", services)
	}
	if len(services[1].Chars) != 1 || len(services[1].Chars[0].Descriptors) != 1 || services[1].Chars[0].Descriptors[0].Handle != 0x0023 {
		t.Fatalf("unexpected ATVV descriptors: %+v", services[1].Chars)
	}

	// ReadValue triggers 0x05 Insufficient Auth -> SMP Restore -> ReadBlob reassembly
	rmap, err := gatt.ReadValue(ctx, 0x0012)
	if err != nil {
		t.Fatalf("ReadValue: %v", err)
	}
	if string(rmap) != string(longReportMap) {
		t.Fatalf("ReadBlob mismatch: len=%d got=%x", len(rmap), rmap)
	}

	notifyCh := make(chan []byte, 1)
	if err := gatt.Subscribe(ctx, 0x0022, 0x0023, func(val []byte) {
		notifyCh <- val
	}); err != nil {
		t.Fatalf("Subscribe: %v", err)
	}
	select {
	case got := <-notifyCh:
		if string(got) != string([]byte{0xDE, 0xAD, 0xBE, 0xEF}) {
			t.Fatalf("unexpected notify payload: %x", got)
		}
	case <-ctx.Done():
		t.Fatalf("timed out waiting for notify payload")
	}
}
