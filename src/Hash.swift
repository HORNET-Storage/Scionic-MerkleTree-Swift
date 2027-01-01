/// The hash algorithm used throughout a Scionic Merkle tree.
///
/// Every root carries its algorithm byte (`0x12` for SHA-256, `0x14` for
/// SHA3-512), so every tree self-describes the hash algorithm used across all
/// chunks, classic list Merkle trees, file/folder owner hashes, and the record
/// root.
///
/// `.sha256` is the standard default. `.sha3_512` is the NIST Category 5
/// post-quantum backup.
public enum HashAlg: UInt8, Hashable, Comparable, Sendable, CaseIterable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    /// SHA-256 (code `0x12`, 32-byte digest). Standard default.
    case sha256 = 0x12
    /// SHA3-512 (code `0x14`, 64-byte digest, NIST Category 5 post-quantum backup).
    case sha3_512 = 0x14

    /// The default hash algorithm (`sha2-256`).
    public static let `default`: HashAlg = .sha256

    /// The largest digest length of any supported hash algorithm (SHA3-512: 64 bytes).
    public static let maxDigestBytes = 64

    /// Permanent algorithm code (`0x12` for SHA-256, `0x14` for SHA3-512).
    public var code: UInt8 { rawValue }

    /// Canonical algorithm name (`"sha2-256"` or `"sha3-512"`).
    public var name: String {
        switch self {
        case .sha256: return "sha2-256"
        case .sha3_512: return "sha3-512"
        }
    }

    /// Digest width in bytes: 32 for SHA-256, 64 for SHA3-512.
    public var digestLen: Int {
        switch self {
        case .sha256: return 32
        case .sha3_512: return 64
        }
    }

    /// How many bytes one item of a file's list takes: `digestLen + 4`.
    public var listItemBytes: Int { digestLen + 4 }

    /// The fewest bytes one entry of a folder's list takes: a 1-byte name and
    /// empty extra data (`1 + 8 + digestLen + 2 + 1 + 2`).
    public var minEntryBytes: Int { 14 + digestLen }

    /// The most bytes one entry of a folder's list may take.
    public var maxEntryBytes: Int { 11 + digestLen + Scionic.maxNameBytes + Scionic.maxExtraBytes }

    /// The fixed prefix bytes of a record before extra data (`0x20 + alg + kind
    /// + size + hash + 3 * totals`).
    public var recordFixedBytes: Int { 35 + digestLen }

    /// The most bytes a record using this hash algorithm may take.
    public var maxRecordBytes: Int { recordFixedBytes + Scionic.maxExtraBytes }

    /// Reads a supported algorithm code.
    public init?(code: UInt8) {
        self.init(rawValue: code)
    }

    /// Reads a canonical algorithm name (`"sha2-256"` or `"sha3-512"`).
    public init?(name: String) {
        switch name {
        case "sha2-256": self = .sha256
        case "sha3-512": self = .sha3_512
        default: return nil
        }
    }

    public static func < (a: HashAlg, b: HashAlg) -> Bool {
        a.rawValue < b.rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        guard let alg = HashAlg(name: name) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unsupported hash algorithm: \(quoted(name))"
            )
        }
        self = alg
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }

    public var description: String { name }
    public var debugDescription: String { "HashAlg(\(name))" }
}

/// A content hash tagged with its `HashAlg`: of a chunk's bytes, or of the
/// bytes that describe a file, a folder, a list Merkle node, or a tree record.
///
/// Unused trailing words past `alg.digestLen` are always zero, so equality,
/// hashing, and ordering are canonical and allocation-free.
public struct Hash: Hashable, Comparable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    // The digest bytes as up to eight big-endian UInt64 words, so comparing
    // the words in order compares the bytes. For `.sha256`, `w4..w7` are
    // always zero. Stored before `alg` to avoid 7 bytes of internal padding.
    @usableFromInline let w0: UInt64
    @usableFromInline let w1: UInt64
    @usableFromInline let w2: UInt64
    @usableFromInline let w3: UInt64
    @usableFromInline let w4: UInt64
    @usableFromInline let w5: UInt64
    @usableFromInline let w6: UInt64
    @usableFromInline let w7: UInt64

    /// The hash algorithm that produced this digest.
    public let alg: HashAlg

    @usableFromInline init(
        alg: HashAlg,
        w0: UInt64, w1: UInt64, w2: UInt64, w3: UInt64,
        w4: UInt64 = 0, w5: UInt64 = 0, w6: UInt64 = 0, w7: UInt64 = 0
    ) {
        self.alg = alg
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
        if alg == .sha3_512 {
            self.w4 = w4
            self.w5 = w5
            self.w6 = w6
            self.w7 = w7
        } else {
            self.w4 = 0
            self.w5 = 0
            self.w6 = 0
            self.w7 = 0
        }
    }

    /// What an empty list has in place of a hash for `alg`: `alg.digestLen` zero bytes.
    public static func zero(_ alg: HashAlg) -> Hash {
        Hash(alg: alg, w0: 0, w1: 0, w2: 0, w3: 0)
    }

    /// Digest width in bytes (`32` for SHA-256, `64` for SHA3-512).
    public var digestLen: Int { alg.digestLen }

    /// Reads a hash from `alg.digestLen` bytes. The caller has checked the count.
    @inline(__always)
    init(alg: HashAlg, rawBytes raw: UnsafeRawBufferPointer) {
        precondition(raw.count == alg.digestLen, "a \(alg) hash is \(alg.digestLen) bytes")
        self.alg = alg
        w0 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        w1 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        w2 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        w3 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
        if alg == .sha3_512 {
            w4 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 32, as: UInt64.self))
            w5 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 40, as: UInt64.self))
            w6 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 48, as: UInt64.self))
            w7 = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 56, as: UInt64.self))
        } else {
            w4 = 0
            w5 = 0
            w6 = 0
            w7 = 0
        }
    }

    /// Reads a hash of `alg` from exactly `alg.digestLen` bytes.
    public init<Bytes: Collection>(_ alg: HashAlg, bytes: Bytes) throws where Bytes.Element == UInt8 {
        let expected = alg.digestLen
        guard bytes.count == expected else {
            throw invalid("a \(alg) hash is not \(expected) bytes")
        }
        self = Array(bytes).withUnsafeBytes { Hash(alg: alg, rawBytes: $0) }
    }

    /// The hash of `bytes` under `alg`.
    public static func of(_ alg: HashAlg, _ bytes: [UInt8]) -> Hash {
        hashBytes(alg, bytes)
    }

    /// The hash of `bytes` under `alg`.
    public static func of(_ alg: HashAlg, _ bytes: ArraySlice<UInt8>) -> Hash {
        hashBytes(alg, bytes)
    }

    /// The hash of `bytes` under `alg`.
    public static func of(_ alg: HashAlg, _ bytes: UnsafeRawBufferPointer) -> Hash {
        hashBytes(alg, bytes)
    }

    /// The SHA-256 hash of `bytes`.
    public static func sha256(_ bytes: [UInt8]) -> Hash {
        ScionicMerkleTree.sha256(bytes)
    }

    /// The SHA-256 hash of `bytes`.
    public static func sha256(_ bytes: ArraySlice<UInt8>) -> Hash {
        ScionicMerkleTree.sha256(bytes)
    }

    /// The SHA-256 hash of `bytes`.
    public static func sha256(_ bytes: UnsafeRawBufferPointer) -> Hash {
        ScionicMerkleTree.sha256(bytes)
    }

    /// The SHA3-512 hash of `bytes`.
    public static func sha3_512(_ bytes: [UInt8]) -> Hash {
        ScionicMerkleTree.sha3_512(bytes)
    }

    /// The SHA3-512 hash of `bytes`.
    public static func sha3_512(_ bytes: ArraySlice<UInt8>) -> Hash {
        ScionicMerkleTree.sha3_512(bytes)
    }

    /// The SHA3-512 hash of `bytes`.
    public static func sha3_512(_ bytes: UnsafeRawBufferPointer) -> Hash {
        ScionicMerkleTree.sha3_512(bytes)
    }

    /// Lends the hash's raw digest bytes (`32` for SHA-256, `64` for SHA3-512)
    /// for the length of `body`.
    @inline(__always)
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        var words = (
            w0.bigEndian, w1.bigEndian, w2.bigEndian, w3.bigEndian,
            w4.bigEndian, w5.bigEndian, w6.bigEndian, w7.bigEndian
        )
        let len = alg.digestLen
        return try Swift.withUnsafeBytes(of: &words) { raw in
            try body(UnsafeRawBufferPointer(rebasing: raw[..<len]))
        }
    }

    /// The hash's digest bytes (`32` for SHA-256, `64` for SHA3-512).
    public var bytes: [UInt8] {
        withUnsafeBytes { Array($0) }
    }

    /// The hash as lowercase hex (`64` chars for SHA-256, `128` for SHA3-512).
    public var hex: String {
        withUnsafeBytes { hexLower($0) }
    }

    /// Reads lowercase hex of the exact width required by `alg`.
    public init(_ alg: HashAlg, hex text: String) throws {
        var bytes = [UInt8](repeating: 0, count: alg.digestLen)
        try hexLowerDecode(text, into: &bytes)
        self = bytes.withUnsafeBytes { Hash(alg: alg, rawBytes: $0) }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        let alg: HashAlg
        switch text.utf8.count {
        case HashAlg.sha256.digestLen * 2:
            alg = .sha256
        case HashAlg.sha3_512.digestLen * 2:
            alg = .sha3_512
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "hash hex must be 64 or 128 lowercase hex characters"
            )
        }
        do {
            self = try Hash(alg, hex: text)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "\(error)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }

    public static func < (a: Hash, b: Hash) -> Bool {
        if a.alg != b.alg { return a.alg < b.alg }
        if a.w0 != b.w0 { return a.w0 < b.w0 }
        if a.w1 != b.w1 { return a.w1 < b.w1 }
        if a.w2 != b.w2 { return a.w2 < b.w2 }
        if a.w3 != b.w3 { return a.w3 < b.w3 }
        if a.w4 != b.w4 { return a.w4 < b.w4 }
        if a.w5 != b.w5 { return a.w5 < b.w5 }
        if a.w6 != b.w6 { return a.w6 < b.w6 }
        return a.w7 < b.w7
    }

    public var description: String { hex }
    public var debugDescription: String { "Hash(\(alg.name):\(hex))" }
}

/// The root of a tree: the hash of its record. It is what a tree is known by.
///
/// Written out, a root is a canonical lowercase Nostr-native Bech32 identifier
/// with HRP `"nsci"` encoding `[0x01, alg, digest...]`: `nsci1qyf...` (66
/// characters) for a SHA-256 tree, or `nsci1qy2...` (117 characters) for a
/// SHA3-512 tree.
public struct Root: Hashable, Comparable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let hash: Hash

    /// The hash algorithm used by this tree.
    public var alg: HashAlg { hash.alg }

    public init(hash: Hash) {
        self.hash = hash
    }

    /// The root of the tree whose record is `record`, hashed with `alg`.
    public static func of(alg: HashAlg, record: [UInt8]) -> Root {
        Root(hash: Hash.of(alg, record))
    }

    /// The root as canonical binary bytes (`[0x01, alg, digest...]`: 34 bytes
    /// for SHA-256, 66 bytes for SHA3-512).
    public var bytes: [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(2 + hash.digestLen)
        out.append(Scionic.rootVersion)
        out.append(alg.code)
        out.append(hash)
        return out
    }

    /// Reads a root from canonical binary bytes (`[0x01, alg, digest...]`: 34
    /// bytes for SHA-256, 66 bytes for SHA3-512).
    public init(bytes: [UInt8]) throws {
        let wrong = invalid("not a supported binary Scionic root identifier")
        guard bytes.count >= 2,
              bytes[0] == Scionic.rootVersion,
              let alg = HashAlg(code: bytes[1]),
              bytes.count == 2 + alg.digestLen else {
            throw wrong
        }
        self.hash = try Hash(alg, bytes: bytes[2...])
    }

    /// The root as canonical Nostr-native Bech32 text (`nsci1qyf...` for
    /// SHA-256, `nsci1qy2...` for SHA3-512).
    public var text: String {
        bech32Encode(Scionic.rootHRP, bytes)
    }

    /// Reads a root from its Bech32 text. Only canonical lowercase `nsci1...`
    /// strings for a supported hash algorithm (`sha2-256` or `sha3-512`) are
    /// accepted.
    public init(text: String) throws {
        func wrong() -> ScionicError {
            if containsASCIINsec1(text) {
                return .invalidRoot("<redacted nsec>")
            }
            return .invalidRoot(String(text.unicodeScalars.prefix(120)))
        }
        let count = text.utf8.count
        guard count == 66 || count == 117 else {
            throw wrong()
        }
        guard let decoded = try? bech32DecodeLower(Scionic.rootHRP, text),
              let root = try? Root(bytes: decoded),
              root.text == text else {
            throw wrong()
        }
        self = root
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        do {
            self = try Root(text: text)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "\(error)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    public static func < (a: Root, b: Root) -> Bool {
        a.hash < b.hash
    }

    public var description: String { text }
    public var debugDescription: String { "Root(\(text))" }
}

// MARK: - Text

/// ASCII case-insensitive check for `"nsec1"` without importing `Foundation`.
private func containsASCIINsec1(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    let needle: [UInt8] = [
        UInt8(ascii: "n"), UInt8(ascii: "s"), UInt8(ascii: "e"),
        UInt8(ascii: "c"), UInt8(ascii: "1"),
    ]
    guard bytes.count >= needle.count else {
        return false
    }
    for start in 0...(bytes.count - needle.count) {
        var matched = true
        for offset in 0..<needle.count {
            var b = bytes[start + offset]
            if b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") {
                b += 32
            }
            if b != needle[offset] {
                matched = false
                break
            }
        }
        if matched {
            return true
        }
    }
    return false
}

private let bech32Alphabet: [UInt8] = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
private let bech32Gen: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
private let bech32Const: UInt32 = 1
private let bech32Rev: [Int8] = [
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    15, -1, 10, 17, 21, 20, 26, 30,  7,  5, -1, -1, -1, -1, -1, -1,
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    -1, 29, -1, 24, 13, 25,  9,  8, 23, -1, 18, 22, 31, 27, 19, -1,
     1,  0,  3, 16, 11, 28, 12, 14,  6,  4,  2, -1, -1, -1, -1, -1,
]
private let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)

@inline(__always)
private func bech32PolymodStep(_ chk: UInt32, _ value: UInt8) -> UInt32 {
    let top = chk >> 25
    var next = ((chk & 0x01ff_ffff) << 5) ^ UInt32(value)
    for i in 0..<5 {
        if (top >> i) & 1 != 0 {
            next ^= bech32Gen[i]
        }
    }
    return next
}

private func bech32HrpExpandPolymod(_ hrp: [UInt8]) -> UInt32 {
    var chk: UInt32 = 1
    for byte in hrp {
        chk = bech32PolymodStep(chk, byte >> 5)
    }
    chk = bech32PolymodStep(chk, 0)
    for byte in hrp {
        chk = bech32PolymodStep(chk, byte & 0x1f)
    }
    return chk
}

/// Canonical lowercase Bech32 (BIP-173 / Nostr NIP-19, `const = 1`, no 90-char
/// cap) over 8-bit `data` converted MSB-first to 5-bit groups with zero right
/// padding.
func bech32Encode(_ hrp: String, _ data: [UInt8]) -> String {
    let hrpBytes = Array(hrp.utf8)
    let dataChars = (data.count * 8 + 4) / 5
    var output: [UInt8] = []
    output.reserveCapacity(hrpBytes.count + 1 + dataChars + 6)
    output.append(contentsOf: hrpBytes)
    output.append(UInt8(ascii: "1"))
    var chk = bech32HrpExpandPolymod(hrpBytes)
    var accumulator: UInt32 = 0
    var bits: UInt32 = 0
    for byte in data {
        accumulator = (accumulator << 8) | UInt32(byte)
        bits += 8
        while bits >= 5 {
            bits -= 5
            let value = UInt8((accumulator >> bits) & 0x1f)
            chk = bech32PolymodStep(chk, value)
            output.append(bech32Alphabet[Int(value)])
        }
    }
    if bits != 0 {
        let value = UInt8((accumulator << (5 - bits)) & 0x1f)
        chk = bech32PolymodStep(chk, value)
        output.append(bech32Alphabet[Int(value)])
    }
    for _ in 0..<6 {
        chk = bech32PolymodStep(chk, 0)
    }
    let polymod = chk ^ bech32Const
    for i in 0..<6 {
        let value = Int((polymod >> (5 * (5 - i))) & 0x1f)
        output.append(bech32Alphabet[value])
    }
    return String(decoding: output, as: UTF8.self)
}

/// Reads canonical lowercase Bech32 (BIP-173 / Nostr NIP-19, `const = 1`) for
/// `expectedHRP`. Uppercase or mixed-case input, wrong HRP, invalid checksum,
/// non-alphabet characters, or non-zero leftover 5-to-8 padding bits are
/// refused.
func bech32DecodeLower(_ expectedHRP: String, _ input: String) throws -> [UInt8] {
    let hrpBytes = Array(expectedHRP.utf8)
    let inputBytes = Array(input.utf8)
    guard inputBytes.count >= hrpBytes.count + 7,
          inputBytes.starts(with: hrpBytes),
          inputBytes[hrpBytes.count] == UInt8(ascii: "1") else {
        throw ScionicError.invalidBech32
    }
    let rest = inputBytes[(hrpBytes.count + 1)...]
    let dataLen = rest.count - 6
    var chk = bech32HrpExpandPolymod(hrpBytes)
    var output: [UInt8] = []
    output.reserveCapacity(dataLen * 5 / 8)
    var accumulator: UInt32 = 0
    var bits: UInt32 = 0
    for (idx, byte) in rest.enumerated() {
        guard byte < 128 else {
            throw ScionicError.invalidBech32
        }
        let rev = bech32Rev[Int(byte)]
        guard rev >= 0 else {
            throw ScionicError.invalidBech32
        }
        let value = UInt8(rev)
        chk = bech32PolymodStep(chk, value)
        if idx < dataLen {
            accumulator = (accumulator << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8(truncatingIfNeeded: accumulator >> bits))
                accumulator &= bits == 0 ? 0 : (UInt32(1) << bits) - 1
            }
        }
    }
    guard chk == bech32Const, bits < 5, !(bits != 0 && accumulator != 0) else {
        throw ScionicError.invalidBech32
    }
    return output
}

func hexLower(_ input: UnsafeRawBufferPointer) -> String {
    var output: [UInt8] = []
    output.reserveCapacity(input.count * 2)
    for byte in input {
        output.append(hexAlphabet[Int(byte >> 4)])
        output.append(hexAlphabet[Int(byte & 0x0f)])
    }
    return String(decoding: output, as: UTF8.self)
}

func hexLower(_ input: [UInt8]) -> String {
    input.withUnsafeBytes { hexLower($0) }
}

/// Reads lowercase hex into `output`, which it must fill exactly.
func hexLowerDecode(_ input: String, into output: inout [UInt8]) throws {
    let digits = Array(input.utf8)
    guard digits.count == output.count * 2 else {
        throw ScionicError.invalidHex
    }
    for slot in 0..<output.count {
        output[slot] = try hexValue(digits[slot * 2]) << 4 | hexValue(digits[slot * 2 + 1])
    }
}

private func hexValue(_ byte: UInt8) throws -> UInt8 {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"):
        return byte - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"):
        return byte - UInt8(ascii: "a") + 10
    default:
        throw ScionicError.invalidHex
    }
}
