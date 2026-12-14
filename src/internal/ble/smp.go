package ble

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// SMP opcodes
const (
	smpPairingRequest    uint8 = 0x01
	smpPairingResponse   uint8 = 0x02
	smpPairingConfirm    uint8 = 0x03
	smpPairingRandom     uint8 = 0x04
	smpPairingFailed     uint8 = 0x05
	smpEncryptionInfo    uint8 = 0x06
	smpMasterIdent       uint8 = 0x07
	smpIdentityInfo      uint8 = 0x08
	smpIdentityAddrInfo  uint8 = 0x09
	smpSigningInfo       uint8 = 0x0A
	smpSecurityRequest   uint8 = 0x0B
	smpPairingPublicKey  uint8 = 0x0C
	smpPairingDHKeyCheck uint8 = 0x0D
)

// Pairing constants
const (
	ioNoInputNoOutput uint8 = 0x03
	authBonding       uint8 = 0x01
	authSC            uint8 = 0x08
	keyDistEncKey     uint8 = 0x01
	keyDistIDKey      uint8 = 0x02
)

// BondingKeys holds persisted BLE bonding keys (all keys stored as hex big-endian strings).
type BondingKeys struct {
	PeerAddr     string `json:"peer_addr"`
	PeerAddrType uint8  `json:"peer_addr_type"`
	IdentityAddr string `json:"identity_addr,omitempty"`
	IdentityType uint8  `json:"identity_type,omitempty"`
	SC           bool   `json:"sc"`
	LTKHex       string `json:"ltk"`
	EDIV         uint16 `json:"ediv"`
	RandHex      string `json:"rand"`
	IRKHex       string `json:"irk,omitempty"`
	// Keys we (central) distributed to the peripheral (needed by Jieli remotes to finalize the bond).
	LocalLTKHex  string `json:"local_ltk,omitempty"`
	LocalEDIV    uint16 `json:"local_ediv,omitempty"`
	LocalRandHex string `json:"local_rand,omitempty"`
	UpdatedAt    int64  `json:"updated_at"`
}

func (b *BondingKeys) LTK() ([16]byte, error) {
	var out [16]byte
	raw, err := hex.DecodeString(b.LTKHex)
	if err != nil || len(raw) != 16 {
		return out, errors.New("invalid stored LTK")
	}
	copy(out[:], raw)
	return out, nil
}

func (b *BondingKeys) Rand() ([8]byte, error) {
	var out [8]byte
	if b.RandHex == "" {
		return out, nil
	}
	raw, err := hex.DecodeString(b.RandHex)
	if err != nil || len(raw) != 8 {
		return out, errors.New("invalid stored Rand")
	}
	copy(out[:], raw)
	return out, nil
}

func (b *BondingKeys) IRK() ([16]byte, bool) {
	var out [16]byte
	raw, err := hex.DecodeString(b.IRKHex)
	if err != nil || len(raw) != 16 {
		return out, false
	}
	copy(out[:], raw)
	return out, true
}

// KeyStore persists BLE bonding credentials in a JSON file.
type KeyStore struct {
	path string
	mu   sync.Mutex
	keys map[string]BondingKeys
}

func NewKeyStore(path string) *KeyStore {
	ks := &KeyStore{
		path: path,
		keys: make(map[string]BondingKeys),
	}
	ks.load()
	return ks
}

func normAddrStr(addr string) string {
	return strings.ToUpper(strings.TrimSpace(addr))
}

func (ks *KeyStore) load() {
	if ks.path == "" {
		return
	}
	data, err := os.ReadFile(ks.path)
	if err != nil {
		return
	}
	var parsed map[string]BondingKeys
	if err := json.Unmarshal(data, &parsed); err == nil && parsed != nil {
		for k, v := range parsed {
			ks.keys[normAddrStr(k)] = v
		}
	}
}

func (ks *KeyStore) saveLocked() error {
	if ks.path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(ks.path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(ks.keys, "", "  ")
	if err != nil {
		return err
	}
	tmp := ks.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, ks.path)
}

func (ks *KeyStore) Get(addr Addr) (BondingKeys, bool) {
	ks.mu.Lock()
	defer ks.mu.Unlock()
	if k, ok := ks.keys[normAddrStr(addr.String())]; ok {
		return k, true
	}
	if addr.IsResolvablePrivate() {
		for _, k := range ks.keys {
			if irk, ok := k.IRK(); ok && ResolveRPA(irk, addr) {
				return k, true
			}
		}
	}
	return BondingKeys{}, false
}

func (ks *KeyStore) ResolveIdentity(addr Addr) (Addr, uint8, bool) {
	k, ok := ks.Get(addr)
	if !ok {
		return addr, 0, false
	}
	if k.IdentityAddr != "" {
		if id, err := ParseAddr(k.IdentityAddr); err == nil {
			return id, k.IdentityType, true
		}
	}
	if p, err := ParseAddr(k.PeerAddr); err == nil {
		return p, k.PeerAddrType, true
	}
	return addr, k.PeerAddrType, false
}

func (ks *KeyStore) Put(k BondingKeys) error {
	ks.mu.Lock()
	defer ks.mu.Unlock()
	key := normAddrStr(k.PeerAddr)
	if k.IdentityAddr != "" {
		key = normAddrStr(k.IdentityAddr)
	}
	k.UpdatedAt = time.Now().Unix()
	ks.keys[key] = k
	if k.PeerAddr != "" && normAddrStr(k.PeerAddr) != key {
		delete(ks.keys, normAddrStr(k.PeerAddr))
	}
	return ks.saveLocked()
}

func (ks *KeyStore) Delete(addr string) error {
	ks.mu.Lock()
	defer ks.mu.Unlock()
	target := normAddrStr(addr)
	delete(ks.keys, target)
	parsed, parseErr := ParseAddr(addr)
	isRPA := parseErr == nil && parsed.IsResolvablePrivate()
	for k, v := range ks.keys {
		if normAddrStr(v.PeerAddr) == target || normAddrStr(v.IdentityAddr) == target {
			delete(ks.keys, k)
			continue
		}
		if isRPA {
			if irk, ok := v.IRK(); ok && ResolveRPA(irk, parsed) {
				delete(ks.keys, k)
			}
		}
	}
	return ks.saveLocked()
}

// SMP handles Just Works pairing (LE Secure Connections P-256 and Legacy fallback) as Central/Initiator.
type SMP struct {
	link     *Link
	keyStore *KeyStore
	localIRK [16]byte
	logf     func(string, ...any)

	mu     sync.Mutex
	inCh   chan []byte
	secReq chan struct{}
}

func NewSMP(link *Link, ks *KeyStore, localIRK [16]byte, logf func(string, ...any)) *SMP {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	s := &SMP{
		link:     link,
		keyStore: ks,
		localIRK: localIRK,
		logf:     logf,
		inCh:     make(chan []byte, 16),
		secReq:   make(chan struct{}, 1),
	}
	link.L2CAP().Register(cidSMP, s.onPDU)
	return s
}

func (s *SMP) onPDU(pdu []byte) {
	if len(pdu) == 0 {
		return
	}
	cp := append([]byte(nil), pdu...)
	if cp[0] == smpSecurityRequest {
		select {
		case s.secReq <- struct{}{}:
		default:
		}
		return
	}
	select {
	case s.inCh <- cp:
	default:
	}
}

func (s *SMP) SecurityRequests() <-chan struct{} {
	return s.secReq
}

func (s *SMP) waitPDU(ctx context.Context, expectedCode uint8) ([]byte, error) {
	for {
		select {
		case pdu := <-s.inCh:
			if len(pdu) == 0 {
				continue
			}
			if pdu[0] == smpPairingFailed {
				reason := uint8(0)
				if len(pdu) >= 2 {
					reason = pdu[1]
				}
				return nil, fmt.Errorf("SMP Pairing Failed (reason 0x%02X)", reason)
			}
			if pdu[0] == expectedCode {
				return pdu, nil
			}
			s.logf("[SMP] ignoring unexpected opcode 0x%02X while waiting for 0x%02X", pdu[0], expectedCode)
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-s.link.Closed():
			return nil, s.link.CloseErr()
		}
	}
}

func (s *SMP) sendPDU(pdu []byte) error {
	return s.link.L2CAP().Send(cidSMP, pdu)
}

// EnsureEncrypted restores bonding encryption if keys exist, or performs Just Works pairing.
// Never deletes stored bonding keys on transient connection/controller errors so waking a sleeping remote never loses pairing.
func (s *SMP) EnsureEncrypted(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.link.IsEncrypted() {
		return nil
	}
	if s.keyStore != nil {
		if keys, ok := s.keyStore.Get(s.link.PeerAddr); ok {
			ltk, err1 := keys.LTK()
			rnd, err2 := keys.Rand()
			if err1 == nil && err2 == nil {
				// Brief settle delay after LE_Connection_Complete so peripheral finishes LL feature/DLE exchange.
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-s.link.Closed():
					return s.link.CloseErr()
				case <-time.After(40 * time.Millisecond):
				}

				s.logf("[SMP] Restoring bonding encryption for %s (SC=%v ediv=0x%04X)", s.link.PeerAddr, keys.SC, keys.EDIV)
				err := s.link.hci.StartEncryption(ctx, s.link.Handle, rnd, keys.EDIV, ltk)
				if err != nil {
					var hciErr *HCIError
					// Retry once on transient Command Disallowed (0x0C) or LMP Response Timeout (0x22)
					if errors.As(err, &hciErr) && (hciErr.Status == 0x0C || hciErr.Status == 0x22) {
						select {
						case <-ctx.Done():
							return ctx.Err()
						case <-s.link.Closed():
							return s.link.CloseErr()
						case <-time.After(120 * time.Millisecond):
						}
						err = s.link.hci.StartEncryption(ctx, s.link.Handle, rnd, keys.EDIV, ltk)
					}
				}
				if err == nil {
					s.logf("[SMP] Bonding encryption restored")
					return nil
				}
				var hciErr *HCIError
				if errors.As(err, &hciErr) && (hciErr.Status == 0x05 || hciErr.Status == 0x06 || hciErr.Status == 0x3D) {
					// Peer lost / rejected our bond (e.g. old v0.1.2 bonds never completed key distribution).
					// Re-pair in place without deleting the stored keys first: on success they are overwritten,
					// on failure the old keys remain so a transient issue never forces manual delete & re-pair.
					s.logf("[SMP] Peer rejected stored bond (0x%02X), re-pairing in place", hciErr.Status)
					if s.link.IsEncrypted() {
						return nil
					}
					if perr := s.pairLocked(ctx); perr != nil {
						return fmt.Errorf("遥控器配对密钥已失效 (0x%02X)，自动重新配对失败: %v；请按住 返回+主页 进入配对模式后点「连接」", hciErr.Status, perr)
					}
					return nil
				}
				return fmt.Errorf("restore encryption failed: %w", err)
			}
		}
	}
	return s.pairLocked(ctx)
}

// Pair runs SMP Just Works pairing (negotiates LE Secure Connections with Legacy fallback).
func (s *SMP) Pair(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pairLocked(ctx)
}

func (s *SMP) pairLocked(ctx context.Context) error {
	// Drain any stale PDUs.
	for {
		select {
		case <-s.inCh:
		default:
			goto drained
		}
	}
drained:

	preq := [7]byte{
		smpPairingRequest,
		ioNoInputNoOutput,
		0x00,                   // OOB data flag: not present
		authBonding | authSC,   // AuthReq: Bonding + SC
		16,                     // Max encryption key size
		keyDistEncKey | keyDistIDKey,
		keyDistEncKey | keyDistIDKey,
	}
	if err := s.sendPDU(preq[:]); err != nil {
		return err
	}

	presPDU, err := s.waitPDU(ctx, smpPairingResponse)
	if err != nil {
		return err
	}
	if len(presPDU) < 7 {
		return errors.New("SMP Pairing Response too short")
	}
	var pres [7]byte
	copy(pres[:], presPDU[:7])

	useSC := (pres[3] & authSC) != 0
	s.logf("[SMP] Pairing Response: authReq=0x%02X sc=%v respKeyDist=0x%02X", pres[3], useSC, pres[6])

	var result BondingKeys
	result.PeerAddr = s.link.PeerAddr.String()
	result.PeerAddrType = s.link.PeerAddrType
	result.SC = useSC

	if useSC {
		ltk, err := s.pairSecureConnections(ctx, preq, pres)
		if err != nil {
			return err
		}
		result.LTKHex = hex.EncodeToString(ltk[:])
		result.EDIV = 0
		result.RandHex = "0000000000000000"
	} else {
		if err := s.pairLegacy(ctx, preq, pres); err != nil {
			return err
		}
	}

	// Receive distributed keys from Responder (EncKey / IDKey).
	respDist := pres[6]
	if !useSC && (respDist&keyDistEncKey) != 0 {
		encPDU, err := s.waitPDU(ctx, smpEncryptionInfo)
		if err != nil {
			return err
		}
		if len(encPDU) < 17 {
			return errors.New("SMP Encryption Information too short")
		}
		ltkBE := reverseBytes(encPDU[1:17])
		result.LTKHex = hex.EncodeToString(ltkBE)

		midPDU, err := s.waitPDU(ctx, smpMasterIdent)
		if err != nil {
			return err
		}
		if len(midPDU) < 11 {
			return errors.New("SMP Master Identification too short")
		}
		result.EDIV = binary.LittleEndian.Uint16(midPDU[1:3])
		rndBE := reverseBytes(midPDU[3:11])
		result.RandHex = hex.EncodeToString(rndBE)
	}

	if (respDist & keyDistIDKey) != 0 {
		idPDU, err := s.waitPDU(ctx, smpIdentityInfo)
		if err != nil {
			return err
		}
		if len(idPDU) >= 17 {
			irkBE := reverseBytes(idPDU[1:17])
			result.IRKHex = hex.EncodeToString(irkBE)
		}
		addrPDU, err := s.waitPDU(ctx, smpIdentityAddrInfo)
		if err != nil {
			return err
		}
		if len(addrPDU) >= 8 {
			result.IdentityType = addrPDU[1]
			result.IdentityAddr = AddrFromLE(addrPDU[2:8]).String()
		}
	}

	// Send our own keys requested by the Responder's InitKeyDist.
	// IMPORTANT (Jieli / G9N9N 0x011B): legacy-pairing remotes request InitKeyDist=EncKey|IDKey.
	// If the central never sends Encryption Information + Master Identification, the remote's key
	// distribution phase never completes, it silently discards the bond, and the next reconnection
	// fails with LE_Start_Encryption status 0x06 (PIN or Key Missing) -> forced delete & re-pair.
	initDist := pres[5]
	if !useSC && (initDist&keyDistEncKey) != 0 {
		var ourLTK [16]byte
		var ourRand [8]byte
		var ourEDIV [2]byte
		_, _ = rand.Read(ourLTK[:])
		_, _ = rand.Read(ourRand[:])
		_, _ = rand.Read(ourEDIV[:])
		if ks := int(pres[4]); ks >= 7 && ks < 16 {
			for i := ks; i < 16; i++ {
				ourLTK[i] = 0 // LE order: mask MSBs beyond negotiated key size
			}
		}
		encOut := make([]byte, 17)
		encOut[0] = smpEncryptionInfo
		copy(encOut[1:17], ourLTK[:])
		if err := s.sendPDU(encOut); err != nil {
			return err
		}
		midOut := make([]byte, 11)
		midOut[0] = smpMasterIdent
		copy(midOut[1:3], ourEDIV[:])
		copy(midOut[3:11], ourRand[:])
		if err := s.sendPDU(midOut); err != nil {
			return err
		}
		result.LocalLTKHex = hex.EncodeToString(reverseBytes(ourLTK[:]))
		result.LocalEDIV = binary.LittleEndian.Uint16(ourEDIV[:])
		result.LocalRandHex = hex.EncodeToString(reverseBytes(ourRand[:]))
	}
	if (initDist & keyDistIDKey) != 0 {
		idOut := make([]byte, 17)
		idOut[0] = smpIdentityInfo
		copy(idOut[1:17], reverseBytes(s.localIRK[:]))
		if err := s.sendPDU(idOut); err != nil {
			return err
		}
		addrOut := make([]byte, 8)
		addrOut[0] = smpIdentityAddrInfo
		addrOut[1] = AddrPublic
		le := s.link.hci.LocalAddr().LEBytes()
		copy(addrOut[2:8], le[:])
		if err := s.sendPDU(addrOut); err != nil {
			return err
		}
	}

	if s.keyStore != nil && result.LTKHex != "" {
		if err := s.keyStore.Put(result); err != nil {
			s.logf("[SMP] warning: save pairing keys failed: %v", err)
		}
	}
	s.logf("[SMP] Pairing complete for %s (identity=%s)", result.PeerAddr, result.IdentityAddr)
	return nil
}

func (s *SMP) pairLegacy(ctx context.Context, preq, pres [7]byte) error {
	var tk [16]byte // Just Works TK = all zeros
	var mr [16]byte
	if _, err := rand.Read(mr[:]); err != nil {
		return err
	}

	ia := s.link.hci.LocalAddr()
	ra := s.link.PeerAddr
	iat := uint8(AddrPublic)
	rat := s.link.PeerAddrType

	mconfirm := smpC1(tk, mr, preq, pres, iat, ia, rat, ra)
	confirmPDU := make([]byte, 17)
	confirmPDU[0] = smpPairingConfirm
	copy(confirmPDU[1:17], reverseBytes(mconfirm[:]))
	if err := s.sendPDU(confirmPDU); err != nil {
		return err
	}

	sconfirmPDU, err := s.waitPDU(ctx, smpPairingConfirm)
	if err != nil {
		return err
	}
	if len(sconfirmPDU) < 17 {
		return errors.New("SMP Pairing Confirm too short")
	}
	var sconfirm [16]byte
	copy(sconfirm[:], reverseBytes(sconfirmPDU[1:17]))

	randPDU := make([]byte, 17)
	randPDU[0] = smpPairingRandom
	copy(randPDU[1:17], reverseBytes(mr[:]))
	if err := s.sendPDU(randPDU); err != nil {
		return err
	}

	srandPDU, err := s.waitPDU(ctx, smpPairingRandom)
	if err != nil {
		return err
	}
	if len(srandPDU) < 17 {
		return errors.New("SMP Pairing Random too short")
	}
	var sr [16]byte
	copy(sr[:], reverseBytes(srandPDU[1:17]))

	expected := smpC1(tk, sr, preq, pres, iat, ia, rat, ra)
	if expected != sconfirm {
		_ = s.sendPDU([]byte{smpPairingFailed, 0x04}) // Confirm Value Failed
		return errors.New("SMP Legacy confirm value mismatch")
	}

	stk := smpS1(tk, sr, mr)
	var zeroRand [8]byte
	return s.link.hci.StartEncryption(ctx, s.link.Handle, zeroRand, 0, stk)
}

func (s *SMP) pairSecureConnections(ctx context.Context, preq, pres [7]byte) ([16]byte, error) {
	var ltk [16]byte
	curve := ecdh.P256()
	priv, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		return ltk, err
	}
	pubRaw := priv.PublicKey().Bytes() // 0x04 || X(32B BE) || Y(32B BE)
	if len(pubRaw) != 65 || pubRaw[0] != 0x04 {
		return ltk, errors.New("unexpected P-256 public key format")
	}
	var pkax, pkay [32]byte
	copy(pkax[:], pubRaw[1:33])
	copy(pkay[:], pubRaw[33:65])

	pkPDU := make([]byte, 65)
	pkPDU[0] = smpPairingPublicKey
	copy(pkPDU[1:33], reverseBytes(pkax[:]))
	copy(pkPDU[33:65], reverseBytes(pkay[:]))
	if err := s.sendPDU(pkPDU); err != nil {
		return ltk, err
	}

	peerPKPDU, err := s.waitPDU(ctx, smpPairingPublicKey)
	if err != nil {
		return ltk, err
	}
	if len(peerPKPDU) < 65 {
		return ltk, errors.New("SMP Public Key too short")
	}
	var pkbx, pkby [32]byte
	copy(pkbx[:], reverseBytes(peerPKPDU[1:33]))
	copy(pkby[:], reverseBytes(peerPKPDU[33:65]))

	peerPubBytes := make([]byte, 65)
	peerPubBytes[0] = 0x04
	copy(peerPubBytes[1:33], pkbx[:])
	copy(peerPubBytes[33:65], pkby[:])
	peerPub, err := curve.NewPublicKey(peerPubBytes)
	if err != nil {
		_ = s.sendPDU([]byte{smpPairingFailed, 0x0A}) // Invalid Parameters
		return ltk, fmt.Errorf("invalid peer P-256 public key: %w", err)
	}

	dhBytes, err := priv.ECDH(peerPub)
	if err != nil || len(dhBytes) != 32 {
		return ltk, fmt.Errorf("ECDH failed: %w", err)
	}
	var dhKey [32]byte
	copy(dhKey[:], dhBytes)

	// Authentication Stage 1 (Just Works): Responder sends Cb first, Initiator sends Na, Responder sends Nb.
	cbPDU, err := s.waitPDU(ctx, smpPairingConfirm)
	if err != nil {
		return ltk, err
	}
	if len(cbPDU) < 17 {
		return ltk, errors.New("SMP SC Confirm too short")
	}
	var cb [16]byte
	copy(cb[:], reverseBytes(cbPDU[1:17]))

	var na [16]byte
	if _, err := rand.Read(na[:]); err != nil {
		return ltk, err
	}
	naPDU := make([]byte, 17)
	naPDU[0] = smpPairingRandom
	copy(naPDU[1:17], reverseBytes(na[:]))
	if err := s.sendPDU(naPDU); err != nil {
		return ltk, err
	}

	nbPDU, err := s.waitPDU(ctx, smpPairingRandom)
	if err != nil {
		return ltk, err
	}
	if len(nbPDU) < 17 {
		return ltk, errors.New("SMP SC Random too short")
	}
	var nb [16]byte
	copy(nb[:], reverseBytes(nbPDU[1:17]))

	expectedCb := smpF4(pkbx, pkax, nb, 0)
	if expectedCb != cb {
		_ = s.sendPDU([]byte{smpPairingFailed, 0x04})
		return ltk, errors.New("SMP SC confirm value mismatch")
	}

	// Authentication Stage 2
	var a1, a2 [7]byte
	a1[0] = AddrPublic
	ia := s.link.hci.LocalAddr()
	copy(a1[1:7], ia[:])
	a2[0] = s.link.PeerAddrType & 0x01
	copy(a2[1:7], s.link.PeerAddr[:])

	macKey, computedLTK := smpF5(dhKey, na, nb, a1, a2)
	ltk = computedLTK

	var zero16 [16]byte
	ioCapA := [3]byte{preq[3], preq[2], preq[1]}
	ioCapB := [3]byte{pres[3], pres[2], pres[1]}

	ea := smpF6(macKey, na, nb, zero16, ioCapA, a1, a2)
	eaPDU := make([]byte, 17)
	eaPDU[0] = smpPairingDHKeyCheck
	copy(eaPDU[1:17], reverseBytes(ea[:]))
	if err := s.sendPDU(eaPDU); err != nil {
		return ltk, err
	}

	ebPDU, err := s.waitPDU(ctx, smpPairingDHKeyCheck)
	if err != nil {
		return ltk, err
	}
	if len(ebPDU) < 17 {
		return ltk, errors.New("SMP DHKey Check too short")
	}
	var eb [16]byte
	copy(eb[:], reverseBytes(ebPDU[1:17]))

	expectedEb := smpF6(macKey, nb, na, zero16, ioCapB, a2, a1)
	if expectedEb != eb {
		_ = s.sendPDU([]byte{smpPairingFailed, 0x0B}) // DHKey Check Failed
		return ltk, errors.New("SMP SC DHKey check mismatch")
	}

	var zeroRand [8]byte
	if err := s.link.hci.StartEncryption(ctx, s.link.Handle, zeroRand, 0, ltk); err != nil {
		return ltk, err
	}
	return ltk, nil
}
