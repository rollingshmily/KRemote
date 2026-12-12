package ble

import (
	"crypto/aes"
	"encoding/binary"
)

// All cryptographic primitives in this file follow Bluetooth Core Spec Vol 3 Part H:
// inputs and outputs are big-endian (MSB at index 0).

func aes128(key, plaintext [16]byte) [16]byte {
	block, err := aes.NewCipher(key[:])
	if err != nil {
		panic(err)
	}
	var out [16]byte
	block.Encrypt(out[:], plaintext[:])
	return out
}

func xor16(a, b [16]byte) [16]byte {
	var out [16]byte
	for i := 0; i < 16; i++ {
		out[i] = a[i] ^ b[i]
	}
	return out
}

func leftShiftOneBit(in [16]byte) [16]byte {
	var out [16]byte
	var overflow byte
	for i := 15; i >= 0; i-- {
		out[i] = (in[i] << 1) | overflow
		overflow = (in[i] >> 7) & 1
	}
	return out
}

func cmacSubkeys(key [16]byte) (k1, k2 [16]byte) {
	var zero [16]byte
	l := aes128(key, zero)
	k1 = leftShiftOneBit(l)
	if l[0]&0x80 != 0 {
		k1[15] ^= 0x87
	}
	k2 = leftShiftOneBit(k1)
	if k1[0]&0x80 != 0 {
		k2[15] ^= 0x87
	}
	return k1, k2
}

// aesCMAC computes RFC 4493 AES-CMAC with a 128-bit key on a big-endian message.
func aesCMAC(key [16]byte, msg []byte) [16]byte {
	k1, k2 := cmacSubkeys(key)
	n := (len(msg) + 15) / 16
	flag := true
	if n == 0 {
		n = 1
		flag = false
	} else if len(msg)%16 != 0 {
		flag = false
	}

	var lastBlock [16]byte
	if flag {
		var blk [16]byte
		copy(blk[:], msg[(n-1)*16:n*16])
		lastBlock = xor16(blk, k1)
	} else {
		var padded [16]byte
		rem := msg[(n-1)*16:]
		copy(padded[:], rem)
		padded[len(rem)] = 0x80
		lastBlock = xor16(padded, k2)
	}

	var x [16]byte
	var y [16]byte
	for i := 0; i < n-1; i++ {
		var m [16]byte
		copy(m[:], msg[i*16:(i+1)*16])
		y = xor16(x, m)
		x = aes128(key, y)
	}
	y = xor16(x, lastBlock)
	return aes128(key, y)
}

// smpC1 implements Bluetooth Core Spec c1(k, r, preq, pres, iat, ia, rat, ra).
// preqWire and presWire are the 7-byte SMP Pairing Request/Response PDUs as sent on the wire (LSB first).
// ia and ra are big-endian 6-byte device addresses.
func smpC1(k, r [16]byte, preqWire, presWire [7]byte, iat uint8, ia Addr, rat uint8, ra Addr) [16]byte {
	var p1 [16]byte
	// p1 = pres || preq || rat || iat (big-endian)
	presBE := reverseBytes(presWire[:])
	preqBE := reverseBytes(preqWire[:])
	copy(p1[0:7], presBE)
	copy(p1[7:14], preqBE)
	p1[14] = rat & 0x01
	p1[15] = iat & 0x01

	var p2 [16]byte
	// p2 = padding(4B 0x00) || ia || ra (big-endian)
	copy(p2[4:10], ia[:])
	copy(p2[10:16], ra[:])

	t := aes128(k, xor16(r, p1))
	return aes128(k, xor16(t, p2))
}

// smpS1 implements s1(k, r1, r2) = e(k, r1'[64..127] || r2'[0..63]).
func smpS1(k, r1, r2 [16]byte) [16]byte {
	var r [16]byte
	copy(r[0:8], r1[8:16])
	copy(r[8:16], r2[8:16])
	return aes128(k, r)
}

// smpAH implements ah(k, r) = e(k, 0^104 || r) mod 2^24.
// r is 3 bytes big-endian (prand).
func smpAH(k [16]byte, r [3]byte) [3]byte {
	var in [16]byte
	copy(in[13:16], r[:])
	out := aes128(k, in)
	return [3]byte{out[13], out[14], out[15]}
}

// ResolveRPA checks whether rpa matches irk (big-endian 16 bytes) using ah(IRK, prand) == hash.
func ResolveRPA(irk [16]byte, rpa Addr) bool {
	if !rpa.IsResolvablePrivate() {
		return false
	}
	var prand [3]byte
	copy(prand[:], rpa[0:3])
	hash := smpAH(irk, prand)
	return hash[0] == rpa[3] && hash[1] == rpa[4] && hash[2] == rpa[5]
}

// smpF4 implements f4(U, V, X, Z) = AES-CMAC_X(U || V || Z).
func smpF4(u, v [32]byte, x [16]byte, z uint8) [16]byte {
	msg := make([]byte, 65)
	copy(msg[0:32], u[:])
	copy(msg[32:64], v[:])
	msg[64] = z
	return aesCMAC(x, msg)
}

var f5Salt = [16]byte{
	0x6C, 0x88, 0x83, 0x91, 0xAA, 0xF5, 0xA5, 0x38,
	0x60, 0x37, 0x0B, 0xDB, 0x5A, 0x60, 0x83, 0xBE,
}

// smpF5 implements f5(W, N1, N2, A1, A2) -> (MacKey, LTK).
// A1 and A2 are 7-byte big-endian [addrType, addr[0..5]].
func smpF5(w [32]byte, n1, n2 [16]byte, a1, a2 [7]byte) (macKey, ltk [16]byte) {
	t := aesCMAC(f5Salt, w[:])
	msg := make([]byte, 53)
	// counter(1B) || "btle"(4B) || N1(16B) || N2(16B) || A1(7B) || A2(7B) || length=0x0100(2B)
	msg[1] = 'b'
	msg[2] = 't'
	msg[3] = 'l'
	msg[4] = 'e'
	copy(msg[5:21], n1[:])
	copy(msg[21:37], n2[:])
	copy(msg[37:44], a1[:])
	copy(msg[44:51], a2[:])
	msg[51] = 0x01
	msg[52] = 0x00

	msg[0] = 0x00
	macKey = aesCMAC(t, msg)
	msg[0] = 0x01
	ltk = aesCMAC(t, msg)
	return macKey, ltk
}

// smpF6 implements f6(W, N1, N2, R, IOcap, A1, A2).
// iocapBE is 3 bytes big-endian: [AuthReq, OOB, IOCapability].
func smpF6(w, n1, n2, r [16]byte, iocapBE [3]byte, a1, a2 [7]byte) [16]byte {
	msg := make([]byte, 65)
	copy(msg[0:16], n1[:])
	copy(msg[16:32], n2[:])
	copy(msg[32:48], r[:])
	copy(msg[48:51], iocapBE[:])
	copy(msg[51:58], a1[:])
	copy(msg[58:65], a2[:])
	return aesCMAC(w, msg)
}

// smpG2 implements g2(U, V, X, Y) -> 6-digit numeric comparison code.
func smpG2(u, v [32]byte, x, y [16]byte) uint32 {
	msg := make([]byte, 80)
	copy(msg[0:32], u[:])
	copy(msg[32:64], v[:])
	copy(msg[64:80], y[:])
	res := aesCMAC(x, msg)
	return binary.BigEndian.Uint32(res[12:16]) % 1000000
}
