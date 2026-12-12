package ble

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"path/filepath"
	"testing"
	"time"
)

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("hex decode %q: %v", s, err)
	}
	return b
}

func mustHex16(t *testing.T, s string) [16]byte {
	t.Helper()
	var out [16]byte
	b := mustHex(t, s)
	if len(b) != 16 {
		t.Fatalf("expected 16 bytes, got %d", len(b))
	}
	copy(out[:], b)
	return out
}

func mustHex32(t *testing.T, s string) [32]byte {
	t.Helper()
	var out [32]byte
	b := mustHex(t, s)
	if len(b) != 32 {
		t.Fatalf("expected 32 bytes, got %d", len(b))
	}
	copy(out[:], b)
	return out
}

func TestSMPCryptoVectors(t *testing.T) {
	// RFC 4493 / Bluetooth Spec AES-CMAC vectors
	cmacKey := mustHex16(t, "2b7e151628aed2a6abf7158809cf4f3c")
	if got := aesCMAC(cmacKey, nil); got != mustHex16(t, "bb1d6929e95937287fa37d129b756746") {
		t.Fatalf("CMAC empty mismatch: %x", got)
	}
	if got := aesCMAC(cmacKey, mustHex(t, "6bc1bee22e409f96e93d7e117393172a")); got != mustHex16(t, "070a16b46b4d4144f79bdd9dd04a287c") {
		t.Fatalf("CMAC 16B mismatch: %x", got)
	}
	if got := aesCMAC(cmacKey, mustHex(t, "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411")); got != mustHex16(t, "dfa66747de9ae63030ca32611497c827") {
		t.Fatalf("CMAC 40B mismatch: %x", got)
	}

	// Bluetooth Core Spec Vol 3 Part H Appendix D: c1
	var zero16 [16]byte
	r := mustHex16(t, "5783d52156ad6f0e6388274ec6702ee0")
	var preqWire, presWire [7]byte
	copy(presWire[:], reverseBytes(mustHex(t, "05000800000302")))
	copy(preqWire[:], reverseBytes(mustHex(t, "07071000000101")))
	ia, _ := ParseAddr("A1:A2:A3:A4:A5:A6")
	ra, _ := ParseAddr("B1:B2:B3:B4:B5:B6")
	if got := smpC1(zero16, r, preqWire, presWire, 1, ia, 0, ra); got != mustHex16(t, "1e1e3fef878988ead2a74dc5bef13b86") {
		t.Fatalf("c1 mismatch: %x", got)
	}

	// Appendix D: s1
	r1 := mustHex16(t, "000f0e0d0c0b0a091122334455667788")
	r2 := mustHex16(t, "010203040506070899aabbccddeeff00")
	if got := smpS1(zero16, r1, r2); got != mustHex16(t, "9a1fe1f0e8b0f49b5b4216ae796da062") {
		t.Fatalf("s1 mismatch: %x", got)
	}

	// Appendix D: ah & RPA resolution
	irk := mustHex16(t, "ec0234a357c8ad05341010a60a397d9b")
	prand := [3]byte{0x70, 0x81, 0x94}
	if got := smpAH(irk, prand); got != [3]byte{0x0d, 0xfb, 0xaa} {
		t.Fatalf("ah mismatch: %x", got)
	}
	if !ResolveRPA(irk, Addr{0x70, 0x81, 0x94, 0x0d, 0xfb, 0xaa}) {
		t.Fatalf("ResolveRPA failed for valid RPA")
	}

	// Appendix D: f4
	u := mustHex32(t, "20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddb"+"cc0301480e359de6")
	v := mustHex32(t, "55188b3d32f6bb9a900afcfbeed4e72a59cb9ac2f19d7cfb6b4fdd49f47fc5fd")
	x := mustHex16(t, "d5cb8454d177733effffb2ec712baeab")
	if got := smpF4(u, v, x, 0); got != mustHex16(t, "f2c916f107a9bd1cf1eda1bea974872d") {
		t.Fatalf("f4 mismatch: %x", got)
	}

	// Appendix D: f5
	w := mustHex32(t, "ec0234a357c8ad05341010a60a397d9b99796b13b4f866f1868d34f373bfa698")
	n1 := mustHex16(t, "d5cb8454d177733effffb2ec712baeab")
	n2 := mustHex16(t, "a6e8e7cc25a75f6e216583f7ff3dc4cf")
	a1 := [7]byte{0x00, 0x56, 0x12, 0x37, 0x37, 0xbf, 0xce}
	a2 := [7]byte{0x00, 0xa7, 0x13, 0x70, 0x2d, 0xcf, 0xc1}
	macKey, ltk := smpF5(w, n1, n2, a1, a2)
	if macKey != mustHex16(t, "2965f176a1084a02fd3f6a20ce636e20") {
		t.Fatalf("f5 MacKey mismatch: %x", macKey)
	}
	if ltk != mustHex16(t, "6986791169d7cd23980522b594750a38") {
		t.Fatalf("f5 LTK mismatch: %x", ltk)
	}

	// Appendix D: f6
	rF6 := mustHex16(t, "12a3343bb453bb5408da42d20c2d0fc8")
	ioCap := [3]byte{0x01, 0x01, 0x02}
	if got := smpF6(macKey, n1, n2, rF6, ioCap, a1, a2); got != mustHex16(t, "e3c473989cd0e8c5d26c0b09da958f61") {
		t.Fatalf("f6 mismatch: %x", got)
	}

	// Appendix D: g2 (0x2F9ED5BA % 1000000 = 938554)
	if got := smpG2(u, v, n1, n2); got != 0x2F9ED5BA%1000000 {
		t.Fatalf("g2 mismatch: %d, want %d", got, 0x2F9ED5BA%1000000)
	}
}

func TestSMPPairSecureConnectionsAndRestore(t *testing.T) {
	hostTr, ctrlTr := MemoryTransportPair()
	defer hostTr.Close()
	defer ctrlTr.Close()

	hci := NewHCI(hostTr, t.Logf)
	defer hci.Close()

	peerAddr, _ := ParseAddr("AA:BB:CC:DD:EE:01")
	localAddr, _ := ParseAddr("11:22:33:44:55:66")

	// Mock peripheral state
	curve := ecdh.P256()
	peerPriv, _ := curve.GenerateKey(rand.Reader)
	peerPub := peerPriv.PublicKey().Bytes()
	var pkbx, pkby [32]byte
	copy(pkbx[:], peerPub[1:33])
	copy(pkby[:], peerPub[33:65])
	peerIRK := mustHex16(t, "00112233445566778899aabbccddeeff")

	var peerLTK [16]byte
	var preq, pres [7]byte
	var pkax, pkay [32]byte
	var dhKey [32]byte
	var macKey [16]byte
	var na, nb [16]byte

	sendACL := func(cid uint16, sdu []byte) {
		pkt := make([]byte, 9+len(sdu))
		pkt[0] = h4ACL
		binary.LittleEndian.PutUint16(pkt[1:3], 0x0040|(0x02<<12))
		binary.LittleEndian.PutUint16(pkt[3:5], uint16(4+len(sdu)))
		binary.LittleEndian.PutUint16(pkt[5:7], uint16(len(sdu)))
		binary.LittleEndian.PutUint16(pkt[7:9], cid)
		copy(pkt[9:], sdu)
		_, _ = ctrlTr.Write(pkt)
	}

	go func() {
		buf := make([]byte, 2048)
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
					_, _ = ctrlTr.Write([]byte{h4Event, evtCommandStatus, 4, 0, 1, pkt[1], pkt[2]})
					ltkIn := reverseBytes(pkt[16:32])
					status := uint8(0x00)
					if string(ltkIn) != string(peerLTK[:]) {
						status = 0x05
					}
					_, _ = ctrlTr.Write([]byte{h4Event, evtEncryptionChange, 4, status, 0x40, 0x00, 0x01})
					if status == 0 && (pres[6]&keyDistIDKey) != 0 {
						idInfo := make([]byte, 17)
						idInfo[0] = smpIdentityInfo
						copy(idInfo[1:17], reverseBytes(peerIRK[:]))
						sendACL(cidSMP, idInfo)
						addrInfo := make([]byte, 8)
						addrInfo[0] = smpIdentityAddrInfo
						addrInfo[1] = AddrPublic
						le := peerAddr.LEBytes()
						copy(addrInfo[2:8], le[:])
						sendACL(cidSMP, addrInfo)
					}
				}
			case h4ACL:
				if len(pkt) < 9 {
					continue
				}
				// Acknowledge ACL packet completion to host flow control
				_, _ = ctrlTr.Write([]byte{h4Event, evtNumCompletedPackets, 5, 1, 0x40, 0x00, 0x01, 0x00})
				cid := binary.LittleEndian.Uint16(pkt[7:9])
				sdu := pkt[9:]
				if cid != cidSMP || len(sdu) == 0 {
					continue
				}
				switch sdu[0] {
				case smpPairingRequest:
					copy(preq[:], sdu[:7])
					pres = [7]byte{smpPairingResponse, ioNoInputNoOutput, 0x00, authBonding | authSC, 16, keyDistIDKey, keyDistIDKey}
					sendACL(cidSMP, pres[:])
				case smpPairingPublicKey:
					copy(pkax[:], reverseBytes(sdu[1:33]))
					copy(pkay[:], reverseBytes(sdu[33:65]))
					raw := make([]byte, 65)
					raw[0] = 0x04
					copy(raw[1:33], pkax[:])
					copy(raw[33:65], pkay[:])
					initPub, _ := curve.NewPublicKey(raw)
					dh, _ := peerPriv.ECDH(initPub)
					copy(dhKey[:], dh)

					pkRsp := make([]byte, 65)
					pkRsp[0] = smpPairingPublicKey
					copy(pkRsp[1:33], reverseBytes(pkbx[:]))
					copy(pkRsp[33:65], reverseBytes(pkby[:]))
					sendACL(cidSMP, pkRsp)

					_, _ = rand.Read(nb[:])
					cb := smpF4(pkbx, pkax, nb, 0)
					cbPDU := make([]byte, 17)
					cbPDU[0] = smpPairingConfirm
					copy(cbPDU[1:17], reverseBytes(cb[:]))
					sendACL(cidSMP, cbPDU)
				case smpPairingRandom:
					copy(na[:], reverseBytes(sdu[1:17]))
					nbPDU := make([]byte, 17)
					nbPDU[0] = smpPairingRandom
					copy(nbPDU[1:17], reverseBytes(nb[:]))
					sendACL(cidSMP, nbPDU)
				case smpPairingDHKeyCheck:
					var a1, a2 [7]byte
					a1[0] = AddrPublic
					copy(a1[1:7], localAddr[:])
					a2[0] = AddrPublic
					copy(a2[1:7], peerAddr[:])
					macKey, peerLTK = smpF5(dhKey, na, nb, a1, a2)
					ioCapB := [3]byte{pres[3], pres[2], pres[1]}
					var z [16]byte
					eb := smpF6(macKey, nb, na, z, ioCapB, a2, a1)
					ebPDU := make([]byte, 17)
					ebPDU[0] = smpPairingDHKeyCheck
					copy(ebPDU[1:17], reverseBytes(eb[:]))
					sendACL(cidSMP, ebPDU)
				case smpIdentityAddrInfo:
					// After encryption & initiator ID keys, send responder ID keys
					idInfo := make([]byte, 17)
					idInfo[0] = smpIdentityInfo
					copy(idInfo[1:17], reverseBytes(peerIRK[:]))
					sendACL(cidSMP, idInfo)
					addrInfo := make([]byte, 8)
					addrInfo[0] = smpIdentityAddrInfo
					addrInfo[1] = AddrPublic
					le := peerAddr.LEBytes()
					copy(addrInfo[2:8], le[:])
					sendACL(cidSMP, addrInfo)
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

	ks := NewKeyStore(filepath.Join(t.TempDir(), "pairing_keys.json"))
	smp := NewSMP(link, ks, [16]byte{1, 2, 3}, t.Logf)
	if err := smp.EnsureEncrypted(ctx); err != nil {
		t.Fatalf("EnsureEncrypted (SC pair): %v", err)
	}
	if !link.Encrypted {
		t.Fatalf("expected link to be encrypted")
	}

	// Verify bonding keys persisted and RPA resolves to peer
	saved, ok := ks.Get(peerAddr)
	if !ok || !saved.SC {
		t.Fatalf("expected SC bonding keys saved, got ok=%v %+v", ok, saved)
	}
	prand := [3]byte{0x41, 0x02, 0x03}
	hash := smpAH(peerIRK, prand)
	rpa := Addr{prand[0], prand[1], prand[2], hash[0], hash[1], hash[2]}
	if _, ok := ks.Get(rpa); !ok {
		t.Fatalf("expected RPA %s to resolve via stored IRK", rpa)
	}

	// Re-verify restoring encryption using persisted keys
	link.Encrypted = false
	if err := smp.EnsureEncrypted(ctx); err != nil {
		t.Fatalf("EnsureEncrypted (restore): %v", err)
	}
}
