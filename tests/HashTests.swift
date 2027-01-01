import Foundation
import XCTest
@testable import ScionicMerkleTree

final class HashTests: XCTestCase {
    func testHashAlgConstantsAndLookups() {
        XCTAssertEqual(HashAlg.default, .sha256)
        XCTAssertEqual(HashAlg.maxDigestBytes, 64)
        XCTAssertLessThan(HashAlg.sha256, HashAlg.sha3_512)

        XCTAssertEqual(HashAlg.sha256.code, 0x12)
        XCTAssertEqual(HashAlg.sha256.name, "sha2-256")
        XCTAssertEqual(HashAlg.sha256.digestLen, 32)
        XCTAssertEqual(HashAlg.sha256.listItemBytes, 36)
        XCTAssertEqual(HashAlg.sha256.minEntryBytes, 46)
        XCTAssertEqual(HashAlg.sha256.maxEntryBytes, 35_244)
        XCTAssertEqual(HashAlg.sha256.recordFixedBytes, 67)
        XCTAssertEqual(HashAlg.sha256.maxRecordBytes, 35_013)
        XCTAssertEqual(HashAlg(code: 0x12), .sha256)
        XCTAssertEqual(HashAlg(name: "sha2-256"), .sha256)

        XCTAssertEqual(HashAlg.sha3_512.code, 0x14)
        XCTAssertEqual(HashAlg.sha3_512.name, "sha3-512")
        XCTAssertEqual(HashAlg.sha3_512.digestLen, 64)
        XCTAssertEqual(HashAlg.sha3_512.listItemBytes, 68)
        XCTAssertEqual(HashAlg.sha3_512.minEntryBytes, 78)
        XCTAssertEqual(HashAlg.sha3_512.maxEntryBytes, 35_276)
        XCTAssertEqual(HashAlg.sha3_512.recordFixedBytes, 99)
        XCTAssertEqual(HashAlg.sha3_512.maxRecordBytes, 35_045)
        XCTAssertEqual(HashAlg(code: 0x14), .sha3_512)
        XCTAssertEqual(HashAlg(name: "sha3-512"), .sha3_512)
        XCTAssertEqual(Scionic.rootHRP, "nsci")
        XCTAssertEqual(Scionic.rootVersion, 0x01)

        for code: UInt8 in [0x00, 0x11, 0x13, 0x15, 0x16, 0x1e, 0xff] {
            XCTAssertNil(HashAlg(code: code), "code 0x\(String(code, radix: 16)) must be rejected")
        }
        for name in ["", "sha256", "sha2-512", "sha3-256", "blake3", "SHA2-256", "SHA3-512"] {
            XCTAssertNil(HashAlg(name: name), "name \(name) must be rejected")
        }
    }

    func testHashesMatchStandardFIPS180AndFIPS202Vectors() {
        // SHA-256 (FIPS 180-4)
        XCTAssertEqual(Hash.sha256(bytes("abc")).hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(Hash.sha256([]).hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(Hash.of(.sha256, bytes("abc")), Hash.sha256(bytes("abc")))

        // SHA3-512 (FIPS 202), including rate-boundary padding edge cases:
        // rate = 72 bytes, so len 71 hits the single-byte 0x86 pad (`0x06 ^ 0x80`),
        // len 72 absorbs one full block then pads an empty block, len 73 spills into a second block.
        let sha3Vectors: [(String, [UInt8], String)] = [
            ("empty", [], "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26"),
            ("abc", bytes("abc"), "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0"),
            ("71 a's (0x86 pad)", [UInt8](repeating: 0x61, count: 71), "070faf98d2a8fddf8ed886408744dc06456096c2e045f26f3c7b010530e6bbb3db535a54d636856f4e0e1e982461cb9a7e8e57ff8895cff1619af9f0e486e28c"),
            ("72 a's (exact block)", [UInt8](repeating: 0x61, count: 72), "a8ae722a78e10cbbc413886c02eb5b369a03f6560084aff566bd597bb7ad8c1ccd86e81296852359bf2faddb5153c0a7445722987875e74287adac21adebe952"),
            ("73 a's (block + 1)", [UInt8](repeating: 0x61, count: 73), "23e6a8815f8201dbbf6a5463be8dcadb1acea9df5f8998954e59ac9565cf6d29b17aa27a5e8b0fc06343db6122d6e544d27583ddc78504d08203217e7e65b6bd"),
            ("144 a's (two blocks)", [UInt8](repeating: 0x61, count: 144), "446cd4d7ba19510dcc776b21045bc68d424b5b840e14685e149bb238b5f473c0356b69e04f0f5785eefce20ff09e678b080d8aac64568c5edf001cd32b2ed7a8"),
        ]
        for (label, input, expected) in sha3Vectors {
            let h = Hash.sha3_512(input)
            XCTAssertEqual(h.alg, .sha3_512, label)
            XCTAssertEqual(h.hex, expected, label)
            XCTAssertEqual(Hash.of(.sha3_512, input), h, label)
            XCTAssertEqual(Hash.sha3_512(input[...]), h, label)
            let viaRaw = input.withUnsafeBytes { Hash.sha3_512($0) }
            XCTAssertEqual(viaRaw, h, label)
            XCTAssertEqual(h.withUnsafeBytes { $0.count }, 64, label)
        }
    }

    func testHashesReadBackFromHexAndIsolateAlgorithms() throws {
        for alg in HashAlg.allCases {
            let hash = Hash.of(alg, bytes("abc"))
            XCTAssertEqual(hash.alg, alg)
            XCTAssertEqual(hash.digestLen, alg.digestLen)
            XCTAssertEqual(hash.bytes.count, alg.digestLen)
            XCTAssertEqual(hash.withUnsafeBytes { Array($0) }, hash.bytes)
            XCTAssertEqual(try Hash(alg, hex: hash.hex), hash)
            XCTAssertEqual(try Hash(alg, bytes: hash.bytes), hash)
            XCTAssertEqual("\(hash)", hash.hex)
            XCTAssertEqual(hash.debugDescription, "Hash(\(alg.name):\(hash.hex))")
            XCTAssertThrowsError(try Hash(alg, hex: hash.hex.uppercased()))
            XCTAssertThrowsError(try Hash(alg, hex: String(hash.hex.dropLast())))
            XCTAssertThrowsError(try Hash(alg, bytes: [UInt8](repeating: 0, count: alg.digestLen - 1)))
            XCTAssertThrowsError(try Hash(alg, bytes: [UInt8](repeating: 0, count: alg.digestLen + 1)))
        }
        XCTAssertNotEqual(Hash.zero(.sha256), Hash.zero(.sha3_512))
        XCTAssertLessThan(Hash.zero(.sha256), Hash.zero(.sha3_512))
        XCTAssertThrowsError(try Hash(.sha3_512, hex: Hash.sha256(bytes("abc")).hex))
        XCTAssertThrowsError(try Hash(.sha256, hex: Hash.sha3_512(bytes("abc")).hex))
    }

    func testHashesCompareAsTheirAlgorithmAndBytesDo() {
        var numbers = Numbers(0x1234_5678_9abc_def1)
        for alg in HashAlg.allCases {
            for _ in 0..<250 {
                let a = (0..<alg.digestLen).map { _ in UInt8(numbers.next(3)) }
                let b = (0..<alg.digestLen).map { _ in UInt8(numbers.next(3)) }
                let ha = try! Hash(alg, bytes: a)
                let hb = try! Hash(alg, bytes: b)
                XCTAssertEqual(ha < hb, a.lexicographicallyPrecedes(b))
                XCTAssertEqual(ha == hb, a == b)
                XCTAssertEqual(ha.bytes, a)
            }
        }
        // Any SHA-256 hash sorts before any SHA3-512 hash, even all-0xFF vs all-0x00.
        let max256 = try! Hash(.sha256, bytes: [UInt8](repeating: 0xFF, count: 32))
        let min512 = Hash.zero(.sha3_512)
        XCTAssertLessThan(max256, min512)
        XCTAssertFalse(min512 < max256)
    }

    func testRootsAreWrittenAsNostrBech32ForBothAlgorithms() throws {
        let sha2Root = Root.of(alg: .sha256, record: bytes("abc"))
        let sha2Text = sha2Root.text
        XCTAssertEqual(sha2Text.utf8.count, 66)
        XCTAssertTrue(sha2Text.hasPrefix("nsci1qyf"), sha2Text)
        let sha2Bytes = sha2Root.bytes
        XCTAssertEqual(sha2Bytes.count, 34)
        XCTAssertEqual(Array(sha2Bytes.prefix(2)), [0x01, 0x12])
        XCTAssertEqual(Array(sha2Bytes.dropFirst(2)), sha2Root.hash.bytes)
        XCTAssertEqual(try Root(bytes: sha2Bytes), sha2Root)
        XCTAssertEqual(try Root(text: sha2Text), sha2Root)
        XCTAssertEqual(sha2Root.alg, .sha256)

        let sha3Root = Root.of(alg: .sha3_512, record: bytes("abc"))
        let sha3Text = sha3Root.text
        XCTAssertEqual(sha3Text.utf8.count, 117)
        XCTAssertTrue(sha3Text.hasPrefix("nsci1qy2"), sha3Text)
        let sha3Bytes = sha3Root.bytes
        XCTAssertEqual(sha3Bytes.count, 66)
        XCTAssertEqual(Array(sha3Bytes.prefix(2)), [0x01, 0x14])
        XCTAssertEqual(Array(sha3Bytes.dropFirst(2)), sha3Root.hash.bytes)
        XCTAssertEqual(try Root(bytes: sha3Bytes), sha3Root)
        XCTAssertEqual(try Root(text: sha3Text), sha3Root)
        XCTAssertEqual(sha3Root.alg, .sha3_512)
        XCTAssertNotEqual(sha2Root, sha3Root)

        // Malformed binary roots are refused strictly.
        XCTAssertThrowsError(try Root(bytes: []))
        XCTAssertThrowsError(try Root(bytes: [0x01]))
        XCTAssertThrowsError(try Root(bytes: Array(sha2Bytes.prefix(33))))
        XCTAssertThrowsError(try Root(bytes: sha2Bytes + [0]))
        var wrongVersion = sha2Bytes
        wrongVersion[0] = 0x02
        XCTAssertThrowsError(try Root(bytes: wrongVersion))
        var wrongAlg = sha2Bytes
        wrongAlg[1] = 0x13 // sha2-512
        XCTAssertThrowsError(try Root(bytes: wrongAlg))
        var wrongLen = [UInt8(0x01), 0x12] + [UInt8](repeating: 0, count: 64)
        XCTAssertThrowsError(try Root(bytes: wrongLen))
        wrongLen = [UInt8(0x01), 0x14] + [UInt8](repeating: 0, count: 32)
        XCTAssertThrowsError(try Root(bytes: wrongLen))

        // Legacy CIDv1, CIDv0, wrong HRP, whitespace, and NUL text forms are refused.
        for bad in [
            "bafkreif2pall7dybz7vecqka3zo24irdwabwdi4wc55jznaq75q7eaavvu",
            "bafkqaaa",
            "QmYwAPJzv5CZsnAzt8auVZRn5W2mN4q8G5n6kM5q9c7x1a",
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg",
            " " + sha2Text,
            sha2Text + "\n",
            sha2Text + "\0",
        ] {
            XCTAssertThrowsError(try Root(text: bad), bad)
        }

        // Oversized invalid root text is truncated to 120 characters in the error.
        let huge = String(repeating: "x", count: 500)
        if case let .invalidRoot(stored)? = assertFails(try Root(text: huge), "invalidRoot") {
            XCTAssertEqual(stored.count, 120)
        }

        // Accidentally pasting a Nostr private key must never echo it into the error text.
        for fakeNsec in [
            "nsec1k4fjezmzu47jcg2rqdmzgexl6xvflmtgg3h394lntekatqe5puqssanuuq",
            "NSEC1K4FJEZMZU47JCG2RQDMZGEXL6XVFLMTGG3H394LNTEKATQE5PUQSSANUUQ",
        ] {
            let err = assertFails(try Root(text: fakeNsec), "invalidRoot")
            let msg = err?.description ?? ""
            XCTAssertFalse(msg.lowercased().contains("k4fjezmzu"), "secret leaked in error: \(msg)")
            XCTAssertTrue(msg.contains("<redacted nsec>"), "unexpected error: \(msg)")
        }

        // Control characters and newlines are escaped in error descriptions.
        let injected = "bad\nfake log\r\t\"\\end\u{00}\u{1b}\u{7f}"
        let err = assertFails(try Root(text: injected), "invalidRoot")
        let msg = err?.description ?? ""
        XCTAssertFalse(msg.contains("\n"), "raw newline in error: \(msg)")
        XCTAssertFalse(msg.contains("\r"), "raw CR in error: \(msg)")
        XCTAssertFalse(msg.contains("\u{00}"), "raw NUL in error: \(msg)")
        XCTAssertTrue(msg.contains("\\n"), msg)
        XCTAssertTrue(msg.contains("\\r"), msg)
        XCTAssertTrue(msg.contains("\\t"), msg)
        XCTAssertTrue(msg.contains("\\\""), msg)
        XCTAssertTrue(msg.contains("\\\\"), msg)
        XCTAssertTrue(msg.contains("\\u{0}"), msg)
        XCTAssertTrue(msg.contains("\\u{1b}"), msg)
        XCTAssertTrue(msg.contains("\\u{7f}"), msg)

        // Truncation counts Unicode scalars (not extended grapheme clusters), so a
        // single character with hundreds of combining marks stays strictly bounded.
        let combiningBomb = "a" + String(repeating: "\u{0301}", count: 500)
        XCTAssertEqual(combiningBomb.count, 1)
        if case let .invalidRoot(stored)? = assertFails(try Root(text: combiningBomb), "invalidRoot") {
            XCTAssertEqual(stored.unicodeScalars.count, 120)
        }
        XCTAssertEqual(quoted(combiningBomb).unicodeScalars.count, 122)
        if case let .invalidName(storedName, _)? = assertFails(try checkName(combiningBomb), "invalidName") {
            XCTAssertEqual(storedName.unicodeScalars.count, 80)
        }
        #if os(Windows)
        do {
            let temp = try TempDir("unwritable-scalars")
            let unwritableBomb = "a:" + String(repeating: "\u{0301}", count: 120)
            let store = MemoryStore()
            let builder = Builder(store: store, chunking: smallChunks())
            let f = try builder.file(bytes: bytes("x"))
            let top = try builder.folder([Entry(name: unwritableBomb, target: f)])
            let r = try builder.finish(top: top)
            if case let .unwritableName(storedUnwritable, _)? = assertFails(try writeToDisk(store, r, to: temp.join("out")), "unwritableName") {
                XCTAssertEqual(storedUnwritable.unicodeScalars.count, 80)
            }
        }
        #endif

        // C1 controls, bidi formatting/override controls, and Unicode line/paragraph
        // separators are escaped in quoted(_:), while printable Unicode stays intact.
        let tricky = "ok\u{0080}\u{0085}\u{009B}\u{009F}\u{200B}\u{2028}\u{2029}\u{202E}\u{2066}café"
        let escaped = quoted(tricky)
        for forbidden: Unicode.Scalar in ["\u{0080}", "\u{0085}", "\u{009B}", "\u{009F}", "\u{200B}", "\u{2028}", "\u{2029}", "\u{202E}", "\u{2066}"] {
            XCTAssertFalse(escaped.unicodeScalars.contains(forbidden), "raw U+\(String(forbidden.value, radix: 16)) in \(escaped)")
        }
        for needle in ["\\u{80}", "\\u{85}", "\\u{9b}", "\\u{9f}", "\\u{200b}", "\\u{2028}", "\\u{2029}", "\\u{202e}", "\\u{2066}", "café"] {
            XCTAssertTrue(escaped.contains(needle), "missing \(needle) in \(escaped)")
        }
    }

    func testOnlyTheOneSpellingOfASupportedRootIsRead() {
        for alg in HashAlg.allCases {
            let text = Root.of(alg: alg, record: bytes("abc")).text
            for other in [
                text.uppercased(),
                "N" + String(text.dropFirst()),
                String(text.dropFirst()),
                String(text.dropLast()),
                text + "q",
                "",
            ] {
                XCTAssertThrowsError(try Root(text: other), "\(alg): \(other)")
            }
            // Flipping any character breaks the Bech32 checksum.
            var letters = Array(text.utf8)
            letters[letters.count - 1] = letters.last == UInt8(ascii: "q") ? UInt8(ascii: "p") : UInt8(ascii: "q")
            let changed = String(decoding: letters, as: UTF8.self)
            XCTAssertThrowsError(try Root(text: changed), "\(alg): \(changed)")
        }

        // Unsupported version / algorithm codes / wrong digest widths encoded in valid Bech32 are refused.
        let badPayloads: [[UInt8]] = [
            [0x01, 0x13] + [UInt8](repeating: 0, count: 64), // sha2-512
            [0x01, 0x16] + [UInt8](repeating: 0, count: 32), // sha3-256
            [0x01, 0x1e] + [UInt8](repeating: 0, count: 32), // blake3
            [0x01, 0x12] + [UInt8](repeating: 0, count: 64), // sha2-256 with 64 bytes
            [0x01, 0x14] + [UInt8](repeating: 0, count: 32), // sha3-512 with 32 bytes
            [0x00, 0x12] + [UInt8](repeating: 0, count: 32), // version 0
            [0x02, 0x12] + [UInt8](repeating: 0, count: 32), // version 2
        ]
        for raw in badPayloads {
            let encoded = bech32Encode(Scionic.rootHRP, raw)
            XCTAssertThrowsError(try Root(text: encoded), encoded)
            XCTAssertThrowsError(try Root(bytes: raw), encoded)
        }
    }

    func testBech32MatchesBIP173AndNIP19AndRoundTripsAtEveryLength() throws {
        // BIP-173 empty-data vector and NIP-19 official npub vector.
        XCTAssertEqual(bech32Encode("a", []), "a12uel5l")
        XCTAssertEqual(try bech32DecodeLower("a", "a12uel5l"), [])
        var nip19PK = [UInt8](repeating: 0, count: 32)
        try hexLowerDecode("7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e", into: &nip19PK)
        let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
        XCTAssertEqual(bech32Encode("npub", nip19PK), npub)
        XCTAssertEqual(try bech32DecodeLower("npub", npub), nip19PK)

        let all = (0..<72).map { UInt8(($0 * 37) % 251) }
        for length in 0..<all.count {
            let text = bech32Encode("nsci", Array(all[..<length]))
            XCTAssertEqual(try bech32DecodeLower("nsci", text), Array(all[..<length]))
        }
    }

    func testBech32RefusesBadChecksumCaseHRPAndLeftoverBits() throws {
        let valid = bech32Encode("nsci", [0x66])
        XCTAssertEqual(try bech32DecodeLower("nsci", valid), [0x66])
        assertFails(try bech32DecodeLower("nsci", valid.uppercased()), "invalidBech32")
        assertFails(try bech32DecodeLower("npub", valid), "invalidBech32")
        assertFails(try bech32DecodeLower("nsci", "nsci1"), "invalidBech32")
        assertFails(try bech32DecodeLower("nsci", "nsci1qqqqq"), "invalidBech32")
        var flipped = Array(valid.utf8)
        flipped[flipped.count - 1] = flipped.last == UInt8(ascii: "q") ? UInt8(ascii: "p") : UInt8(ascii: "q")
        assertFails(try bech32DecodeLower("nsci", String(decoding: flipped, as: UTF8.self)), "invalidBech32")

        // Valid Bech32 checksum with a non-zero trailing 5-to-8 padding bit.
        let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
        let gen: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        func step(_ chk: UInt32, _ v: UInt8) -> UInt32 {
            let top = chk >> 25
            var next = ((chk & 0x01ff_ffff) << 5) ^ UInt32(v)
            for i in 0..<5 where (top >> i) & 1 != 0 { next ^= gen[i] }
            return next
        }
        let hrpBytes = Array("nsci".utf8)
        var chk: UInt32 = 1
        for b in hrpBytes { chk = step(chk, b >> 5) }
        chk = step(chk, 0)
        for b in hrpBytes { chk = step(chk, b & 0x1f) }
        let groups: [UInt8] = [0x66 >> 3, ((0x66 & 0x07) << 2) | 0x01]
        var badPad: [UInt8] = hrpBytes + [UInt8(ascii: "1")]
        for g in groups {
            chk = step(chk, g)
            badPad.append(alphabet[Int(g)])
        }
        for _ in 0..<6 { chk = step(chk, 0) }
        let polymod = chk ^ 1
        for i in 0..<6 {
            badPad.append(alphabet[Int((polymod >> (5 * (5 - i))) & 0x1f)])
        }
        assertFails(try bech32DecodeLower("nsci", String(decoding: badPad, as: UTF8.self)), "invalidBech32")
    }

    func testHexReadsBackWhatItWritesAndRefusesTheRest() throws {
        let all: [UInt8] = [0x00, 0x01, 0x7F, 0x80, 0xAB, 0xFF]
        let text = hexLower(all)
        XCTAssertEqual(text, "00017f80abff")
        var back = [UInt8](repeating: 0, count: 6)
        try hexLowerDecode(text, into: &back)
        XCTAssertEqual(back, all)
        for text in ["00017F80ABFF", "00017f80abf", "00017f80abfff", "00017f80abfg"] {
            XCTAssertThrowsError(try hexLowerDecode(text, into: &back), text)
        }
    }

    func testAnEmptyAndALongInputHashAsSHA256AndSHA3_512Do() {
        let long = [UInt8](repeating: 0x61, count: 1_000_000)
        XCTAssertEqual(Hash.sha256(long).hex, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
        XCTAssertEqual(Hash.sha256(ArraySlice<UInt8>()).hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(
            Hash.sha3_512(long).hex,
            "3c3a876da14034ab60627c077bb98f7e120a2a5370212dffb3385a18d4f38859ed311d0a9d5141ce9cc5c66ee689b266a8aa18ace8282a0e0db596c90b0a7b87"
        )
        XCTAssertEqual(
            Hash.sha3_512(ArraySlice<UInt8>()).hex,
            "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26"
        )
    }

    func testCodableRoundTripsAndRejectsMalformedInputs() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for alg in HashAlg.allCases {
            let algJSON = try encoder.encode(alg)
            XCTAssertEqual(String(decoding: algJSON, as: UTF8.self), "\"\(alg.name)\"")
            XCTAssertEqual(try decoder.decode(HashAlg.self, from: algJSON), alg)

            let hash = Hash.of(alg, bytes("codable-hash"))
            let hashJSON = try encoder.encode(hash)
            XCTAssertEqual(String(decoding: hashJSON, as: UTF8.self), "\"\(hash.hex)\"")
            XCTAssertEqual(try decoder.decode(Hash.self, from: hashJSON), hash)

            let root = Root.of(alg: alg, record: bytes("codable-root"))
            let rootJSON = try encoder.encode(root)
            XCTAssertEqual(String(decoding: rootJSON, as: UTF8.self), "\"\(root.text)\"")
            XCTAssertEqual(try decoder.decode(Root.self, from: rootJSON), root)
        }

        for chunking in [Chunking.fastCDCv1, Chunking.fastCDC256kV1, try Chunking.fixed(16)] {
            let chunkingJSON = try encoder.encode(chunking)
            XCTAssertEqual(String(decoding: chunkingJSON, as: UTF8.self), "\"\(chunking.tag)\"")
            XCTAssertEqual(try decoder.decode(Chunking.self, from: chunkingJSON), chunking)
        }

        // Invalid encodings are strictly refused.
        for badAlg in ["\"sha256\"", "\"SHA2-256\"", "\"blake3\"", "18"] {
            XCTAssertThrowsError(try decoder.decode(HashAlg.self, from: Data(badAlg.utf8)), badAlg)
        }
        let upper256 = "\"\(Hash.sha256(bytes("x")).hex.uppercased())\""
        for badHash in [upper256, "\"abcd\"", "\"\"", "123"] {
            XCTAssertThrowsError(try decoder.decode(Hash.self, from: Data(badHash.utf8)), badHash)
        }
        for badRoot in ["\"not-a-root\"", "\"bafkreif2pall7dybz7vecqka3zo24irdwabwdi4wc55jznaq75q7eaavvu\"", "42"] {
            XCTAssertThrowsError(try decoder.decode(Root.self, from: Data(badRoot.utf8)), badRoot)
        }
        for badChunking in ["\"no-such-chunker\"", "\"fixed-0\"", "\"fixed-016\"", "16"] {
            XCTAssertThrowsError(try decoder.decode(Chunking.self, from: Data(badChunking.utf8)), badChunking)
        }
    }

    func testStructLayoutsAvoidInternalPadding() {
        XCTAssertEqual(MemoryLayout<Hash>.size, 65)
        XCTAssertEqual(MemoryLayout<ChunkRef>.size, 72)
        XCTAssertEqual(MemoryLayout<ChunkRef>.stride, 72)
        XCTAssertEqual(MemoryLayout<Target>.size, 74)
        XCTAssertEqual(MemoryLayout<Target>.stride, 80)
    }
}
