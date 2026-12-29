/// The hash algorithm used throughout a Scionic Merkle tree.
///
/// Raw values are the permanent IPFS multihash codes, so every root CID
/// self-describes the hash algorithm used for the entire tree — chunks,
/// classic list Merkle trees, file and folder owner hashes, and the record root.
public enum HashAlg: UInt8, Hashable, Comparable, Sendable, CaseIterable, CustomStringConvertible, CustomDebugStringConvertible {
    /// SHA-256 (multihash `0x12`, 32-byte digest). Default.
    case sha256 = 0x12
    /// SHA3-512 (multihash `0x14`, 64-byte digest, NIST Category 5).
    case sha3_512 = 0x14

    /// The default hash algorithm (`sha2-256`).
    public static let `default`: HashAlg = .sha256

    /// The largest digest length of any supported hash algorithm (SHA3-512: 64 bytes).
    public static let maxDigestBytes = 64

    /// Permanent multihash code (`0x12` for SHA-256, `0x14` for SHA3-512).
    public var code: UInt8 { rawValue }

    /// Canonical multihash name (`"sha2-256"` or `"sha3-512"`).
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

    /// Four-byte CIDv1 raw + multihash header (`[0x01, 0x55, code, digestLen]`).
    public var cidPrefix: [UInt8] { [0x01, 0x55, code, UInt8(digestLen)] }

    /// Reads a supported multihash code.
    public init?(code: UInt8) {
        self.init(rawValue: code)
    }

    /// Reads a canonical multihash name (`"sha2-256"` or `"sha3-512"`).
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

    public var description: String { name }
    public var debugDescription: String { "HashAlg(\(name))" }
}

/// A content hash tagged with its `HashAlg`: of a chunk's bytes, or of the
/// bytes that describe a file, a folder, a list Merkle node, or a tree record.
///
/// Unused trailing words past `alg.digestLen` are always zero, so equality,
/// hashing, and ordering are canonical and allocation-free.
public struct Hash: Hashable, Comparable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The hash algorithm that produced this digest.
    public let alg: HashAlg

    // The digest bytes as up to eight big-endian UInt64 words, so comparing
    // the words in order compares the bytes. For `.sha256`, `w4..w7` are
    // always zero.
    @usableFromInline let w0: UInt64
    @usableFromInline let w1: UInt64
    @usableFromInline let w2: UInt64
    @usableFromInline let w3: UInt64
    @usableFromInline let w4: UInt64
    @usableFromInline let w5: UInt64
    @usableFromInline let w6: UInt64
    @usableFromInline let w7: UInt64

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

    /// Encodes this hash as a canonical CIDv1 raw string (`bafkrei...` for
    /// SHA-256, `bafkriq...` for SHA3-512).
    public var cid: String {
        var bytes = alg.cidPrefix
        bytes.reserveCapacity(4 + alg.digestLen)
        bytes.append(self)
        return "b" + base32Lower(bytes)
    }

    /// Parses a canonical CIDv1 raw string into its self-describing `Hash`.
    /// Only canonical lowercase unpadded base32 with a supported multihash code
    /// (`0x12` SHA-256 or `0x14` SHA3-512) and exact digest length is accepted.
    public init(cid text: String) throws {
        let wrong = ScionicError.invalidRoot(text)
        guard text.utf8.first == UInt8(ascii: "b") else {
            throw wrong
        }
        guard let bytes = try? base32LowerDecode(text.utf8.dropFirst()),
              bytes.count >= 4,
              bytes[0] == 0x01, bytes[1] == 0x55,
              let alg = HashAlg(code: bytes[2]),
              Int(bytes[3]) == alg.digestLen,
              bytes.count == 4 + alg.digestLen else {
            throw wrong
        }
        let hash = try Hash(alg, bytes: bytes[4...])
        guard hash.cid == text else {
            throw wrong
        }
        self = hash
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
/// Written out, a root is a CIDv1 raw identifier: `bafkrei...` (59 characters)
/// for a SHA-256 tree, or `bafkriq...` (110 characters) for a SHA3-512 tree.
public struct Root: Hashable, Comparable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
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

    /// The root as text (canonical CIDv1 raw).
    public var text: String { hash.cid }

    /// Reads a root from its CID text. Only the one canonical spelling for a
    /// supported hash algorithm (`sha2-256` or `sha3-512`) is accepted.
    public init(text: String) throws {
        self.hash = try Hash(cid: text)
    }

    public static func < (a: Root, b: Root) -> Bool {
        a.hash < b.hash
    }

    public var description: String { text }
    public var debugDescription: String { "Root(\(text))" }
}

// MARK: - Text

private let base32Alphabet: [UInt8] = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
private let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)

/// Lowercase base32 with no padding.
func base32Lower(_ input: [UInt8]) -> String {
    var output: [UInt8] = []
    output.reserveCapacity((input.count * 8 + 4) / 5)
    var accumulator: UInt32 = 0
    var bits: UInt32 = 0
    for byte in input {
        accumulator = (accumulator << 8) | UInt32(byte)
        bits += 8
        while bits >= 5 {
            bits -= 5
            output.append(base32Alphabet[Int((accumulator >> bits) & 0x1f)])
        }
    }
    if bits != 0 {
        output.append(base32Alphabet[Int((accumulator << (5 - bits)) & 0x1f)])
    }
    return String(decoding: output, as: UTF8.self)
}

/// Reads lowercase base32 with no padding. A letter outside the alphabet is an
/// error, and so are bits left over that are not zero.
func base32LowerDecode<Letters: Sequence>(_ input: Letters) throws -> [UInt8] where Letters.Element == UInt8 {
    var output: [UInt8] = []
    var accumulator: UInt32 = 0
    var bits: UInt32 = 0
    for byte in input {
        let value: UInt8
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            value = byte - UInt8(ascii: "a")
        case UInt8(ascii: "2")...UInt8(ascii: "7"):
            value = byte - UInt8(ascii: "2") + 26
        default:
            throw ScionicError.invalidBase32
        }
        accumulator = (accumulator << 5) | UInt32(value)
        bits += 5
        if bits >= 8 {
            bits -= 8
            output.append(UInt8(truncatingIfNeeded: accumulator >> bits))
            accumulator &= bits == 0 ? 0 : (UInt32(1) << bits) - 1
        }
    }
    if bits != 0 && accumulator != 0 {
        throw ScionicError.invalidBase32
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
