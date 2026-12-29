// FIPS 202 SHA3-512 in pure Swift, with no extra package dependencies.
//
// Keccak-f[1600] over 25 UInt64 stack lanes, rate r = 72 bytes (9 lanes),
// capacity c = 128 bytes (1024 bits), 24 rounds, SHA-3 domain separation
// padding (0x06 .. 0x80), squeezing 8 little-endian lanes = 64 bytes.

private let sha3_512Rate = 72

private let keccakRC: [UInt64] = [
    0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000,
    0x0000_0000_0000_808B, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009,
    0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A,
    0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003,
    0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800A, 0x8000_0000_8000_000A,
    0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
]

@inline(__always)
private func rotl64(_ x: UInt64, _ n: UInt64) -> UInt64 {
    (x &<< n) | (x &>> (64 &- n))
}

private struct KeccakState {
    var a0: UInt64 = 0
    var a1: UInt64 = 0
    var a2: UInt64 = 0
    var a3: UInt64 = 0
    var a4: UInt64 = 0
    var a5: UInt64 = 0
    var a6: UInt64 = 0
    var a7: UInt64 = 0
    var a8: UInt64 = 0
    var a9: UInt64 = 0
    var a10: UInt64 = 0
    var a11: UInt64 = 0
    var a12: UInt64 = 0
    var a13: UInt64 = 0
    var a14: UInt64 = 0
    var a15: UInt64 = 0
    var a16: UInt64 = 0
    var a17: UInt64 = 0
    var a18: UInt64 = 0
    var a19: UInt64 = 0
    var a20: UInt64 = 0
    var a21: UInt64 = 0
    var a22: UInt64 = 0
    var a23: UInt64 = 0
    var a24: UInt64 = 0

    @inline(__always)
    mutating func absorbBlock(_ base: UnsafeRawPointer) {
        a0 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        a1 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        a2 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        a3 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
        a4 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 32, as: UInt64.self))
        a5 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 40, as: UInt64.self))
        a6 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 48, as: UInt64.self))
        a7 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 56, as: UInt64.self))
        a8 ^= UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 64, as: UInt64.self))
        permute()
    }

    mutating func permute() {
        var s0 = a0, s1 = a1, s2 = a2, s3 = a3, s4 = a4
        var s5 = a5, s6 = a6, s7 = a7, s8 = a8, s9 = a9
        var s10 = a10, s11 = a11, s12 = a12, s13 = a13, s14 = a14
        var s15 = a15, s16 = a16, s17 = a17, s18 = a18, s19 = a19
        var s20 = a20, s21 = a21, s22 = a22, s23 = a23, s24 = a24

        keccakRC.withUnsafeBufferPointer { rc in
            for round in 0..<24 {
                // Theta
                let c0 = s0 ^ s5 ^ s10 ^ s15 ^ s20
                let c1 = s1 ^ s6 ^ s11 ^ s16 ^ s21
                let c2 = s2 ^ s7 ^ s12 ^ s17 ^ s22
                let c3 = s3 ^ s8 ^ s13 ^ s18 ^ s23
                let c4 = s4 ^ s9 ^ s14 ^ s19 ^ s24

                let d0 = c4 ^ rotl64(c1, 1)
                let d1 = c0 ^ rotl64(c2, 1)
                let d2 = c1 ^ rotl64(c3, 1)
                let d3 = c2 ^ rotl64(c4, 1)
                let d4 = c3 ^ rotl64(c0, 1)

                s0 ^= d0; s5 ^= d0; s10 ^= d0; s15 ^= d0; s20 ^= d0
                s1 ^= d1; s6 ^= d1; s11 ^= d1; s16 ^= d1; s21 ^= d1
                s2 ^= d2; s7 ^= d2; s12 ^= d2; s17 ^= d2; s22 ^= d2
                s3 ^= d3; s8 ^= d3; s13 ^= d3; s18 ^= d3; s23 ^= d3
                s4 ^= d4; s9 ^= d4; s14 ^= d4; s19 ^= d4; s24 ^= d4

                // Rho and Pi
                let b0 = s0
                let b10 = rotl64(s1, 1)
                let b7 = rotl64(s10, 3)
                let b11 = rotl64(s7, 6)
                let b17 = rotl64(s11, 10)
                let b18 = rotl64(s17, 15)
                let b3 = rotl64(s18, 21)
                let b5 = rotl64(s3, 28)
                let b16 = rotl64(s5, 36)
                let b8 = rotl64(s16, 45)
                let b21 = rotl64(s8, 55)
                let b24 = rotl64(s21, 2)
                let b4 = rotl64(s24, 14)
                let b15 = rotl64(s4, 27)
                let b23 = rotl64(s15, 41)
                let b19 = rotl64(s23, 56)
                let b13 = rotl64(s19, 8)
                let b12 = rotl64(s13, 25)
                let b2 = rotl64(s12, 43)
                let b20 = rotl64(s2, 62)
                let b14 = rotl64(s20, 18)
                let b22 = rotl64(s14, 39)
                let b9 = rotl64(s22, 61)
                let b6 = rotl64(s9, 20)
                let b1 = rotl64(s6, 44)

                // Chi
                s0 = b0 ^ (~b1 & b2)
                s1 = b1 ^ (~b2 & b3)
                s2 = b2 ^ (~b3 & b4)
                s3 = b3 ^ (~b4 & b0)
                s4 = b4 ^ (~b0 & b1)

                s5 = b5 ^ (~b6 & b7)
                s6 = b6 ^ (~b7 & b8)
                s7 = b7 ^ (~b8 & b9)
                s8 = b8 ^ (~b9 & b5)
                s9 = b9 ^ (~b5 & b6)

                s10 = b10 ^ (~b11 & b12)
                s11 = b11 ^ (~b12 & b13)
                s12 = b12 ^ (~b13 & b14)
                s13 = b13 ^ (~b14 & b10)
                s14 = b14 ^ (~b10 & b11)

                s15 = b15 ^ (~b16 & b17)
                s16 = b16 ^ (~b17 & b18)
                s17 = b17 ^ (~b18 & b19)
                s18 = b18 ^ (~b19 & b15)
                s19 = b19 ^ (~b15 & b16)

                s20 = b20 ^ (~b21 & b22)
                s21 = b21 ^ (~b22 & b23)
                s22 = b22 ^ (~b23 & b24)
                s23 = b23 ^ (~b24 & b20)
                s24 = b24 ^ (~b20 & b21)

                // Iota
                s0 ^= rc[round]
            }
        }

        a0 = s0; a1 = s1; a2 = s2; a3 = s3; a4 = s4
        a5 = s5; a6 = s6; a7 = s7; a8 = s8; a9 = s9
        a10 = s10; a11 = s11; a12 = s12; a13 = s13; a14 = s14
        a15 = s15; a16 = s16; a17 = s17; a18 = s18; a19 = s19
        a20 = s20; a21 = s21; a22 = s22; a23 = s23; a24 = s24
    }
}

/// The FIPS 202 SHA3-512 of `bytes`.
func sha3_512(_ bytes: UnsafeRawBufferPointer) -> Hash {
    var state = KeccakState()
    let total = bytes.count
    var offset = 0
    if let base = bytes.baseAddress {
        while total - offset >= sha3_512Rate {
            state.absorbBlock(base + offset)
            offset += sha3_512Rate
        }
    }
    let rem = total - offset
    var tail: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0, 0)
    withUnsafeMutableBytes(of: &tail) { buf in
        if rem > 0, let base = bytes.baseAddress {
            buf.baseAddress!.copyMemory(from: base + offset, byteCount: rem)
        }
        buf[rem] ^= 0x06
        buf[sha3_512Rate - 1] ^= 0x80
        state.absorbBlock(buf.baseAddress!)
    }
    return Hash(
        alg: .sha3_512,
        w0: state.a0.byteSwapped,
        w1: state.a1.byteSwapped,
        w2: state.a2.byteSwapped,
        w3: state.a3.byteSwapped,
        w4: state.a4.byteSwapped,
        w5: state.a5.byteSwapped,
        w6: state.a6.byteSwapped,
        w7: state.a7.byteSwapped
    )
}

/// The FIPS 202 SHA3-512 of `bytes`.
@inline(__always)
func sha3_512(_ bytes: [UInt8]) -> Hash {
    bytes.withUnsafeBytes { sha3_512($0) }
}

/// The FIPS 202 SHA3-512 of `bytes`.
@inline(__always)
func sha3_512(_ bytes: ArraySlice<UInt8>) -> Hash {
    bytes.withUnsafeBytes { sha3_512($0) }
}

/// Hashes `bytes` using `alg`.
@inline(__always)
func hashBytes(_ alg: HashAlg, _ bytes: UnsafeRawBufferPointer) -> Hash {
    switch alg {
    case .sha256:
        return sha256(bytes)
    case .sha3_512:
        return sha3_512(bytes)
    }
}

/// Hashes `bytes` using `alg`.
@inline(__always)
func hashBytes(_ alg: HashAlg, _ bytes: [UInt8]) -> Hash {
    bytes.withUnsafeBytes { hashBytes(alg, $0) }
}

/// Hashes `bytes` using `alg`.
@inline(__always)
func hashBytes(_ alg: HashAlg, _ bytes: ArraySlice<UInt8>) -> Hash {
    bytes.withUnsafeBytes { hashBytes(alg, $0) }
}
