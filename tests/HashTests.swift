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
        XCTAssertEqual(HashAlg.sha256.cidPrefix, [0x01, 0x55, 0x12, 0x20])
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
        XCTAssertEqual(HashAlg.sha3_512.cidPrefix, [0x01, 0x55, 0x14, 0x40])
        XCTAssertEqual(HashAlg(code: 0x14), .sha3_512)
        XCTAssertEqual(HashAlg(name: "sha3-512"), .sha3_512)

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

    func testRootsAreWrittenAsCIDsForBothAlgorithms() throws {
        let sha2Root = Root.of(alg: .sha256, record: bytes("abc"))
        let sha2Text = sha2Root.text
        XCTAssertEqual(sha2Text.utf8.count, 59)
        XCTAssertTrue(sha2Text.hasPrefix("bafkrei"), sha2Text)
        // The CID of the raw bytes "abc", as other tools write it.
        XCTAssertEqual(sha2Text, "bafkreif2pall7dybz7vecqka3zo24irdwabwdi4wc55jznaq75q7eaavvu")
        XCTAssertEqual(try Root(text: sha2Text), sha2Root)
        XCTAssertEqual(try Hash(cid: sha2Text), sha2Root.hash)
        XCTAssertEqual(sha2Root.alg, .sha256)

        let sha3Root = Root.of(alg: .sha3_512, record: bytes("abc"))
        let sha3Text = sha3Root.text
        XCTAssertEqual(sha3Text.utf8.count, 110)
        XCTAssertTrue(sha3Text.hasPrefix("bafkriq"), sha3Text)
        XCTAssertEqual(try Root(text: sha3Text), sha3Root)
        XCTAssertEqual(try Hash(cid: sha3Text), sha3Root.hash)
        XCTAssertEqual(sha3Root.alg, .sha3_512)
        XCTAssertNotEqual(sha2Root, sha3Root)
    }

    func testOnlyTheOneSpellingOfASupportedRootIsRead() {
        for alg in HashAlg.allCases {
            let text = Root.of(alg: alg, record: bytes("abc")).text
            for other in [
                text.uppercased(),
                String(text.dropFirst()),
                String(text.dropLast()),
                text + "a",
                text + "=",
                "",
            ] {
                XCTAssertThrowsError(try Root(text: other), "\(alg): \(other)")
            }
            // Non-zero trailing padding bits in the final base32 letter are refused.
            var letters = Array(text.utf8)
            letters[letters.count - 1] = letters.last == UInt8(ascii: "b") ? UInt8(ascii: "c") : UInt8(ascii: "b")
            let changed = String(decoding: letters, as: UTF8.self)
            XCTAssertThrowsError(try Root(text: changed), "\(alg): \(changed)")
        }

        let oldLayout = "bafirei" + Root.of(alg: .sha256, record: bytes("abc")).text.dropFirst(7)
        XCTAssertThrowsError(try Root(text: oldLayout))

        // Unsupported multihash codes (sha2-512 0x13, sha3-256 0x16, blake3 0x1e)
        // and mismatched digest lengths / wrong codec / CIDv2 are refused.
        let badRawCIDs: [[UInt8]] = [
            [0x01, 0x55, 0x13, 0x40] + [UInt8](repeating: 0, count: 64), // sha2-512
            [0x01, 0x55, 0x16, 0x20] + [UInt8](repeating: 0, count: 32), // sha3-256
            [0x01, 0x55, 0x1e, 0x20] + [UInt8](repeating: 0, count: 32), // blake3
            [0x01, 0x55, 0x12, 0x40] + [UInt8](repeating: 0, count: 64), // sha2-256 claiming 64 bytes
            [0x01, 0x55, 0x14, 0x20] + [UInt8](repeating: 0, count: 32), // sha3-512 claiming 32 bytes
            [0x01, 0x70, 0x12, 0x20] + [UInt8](repeating: 0, count: 32), // dag-pb codec
            [0x02, 0x55, 0x12, 0x20] + [UInt8](repeating: 0, count: 32), // CIDv2
        ]
        for raw in badRawCIDs {
            let cid = "b" + base32Lower(raw)
            XCTAssertThrowsError(try Root(text: cid), cid)
            XCTAssertThrowsError(try Hash(cid: cid), cid)
        }
    }

    func testBase32ReadsBackWhatItWritesAtEveryLength() throws {
        let all = (0..<68).map { UInt8(($0 * 37) % 251) }
        for length in 0..<all.count {
            let text = base32Lower(Array(all[..<length]))
            XCTAssertEqual(try base32LowerDecode(text.utf8), Array(all[..<length]))
        }
        XCTAssertEqual(base32Lower(bytes("foobar")), "mzxw6ytboi")
    }

    func testBase32RefusesOtherLettersAndLeftoverBits() throws {
        for text in ["MZXW6", "mzxw1", "mzxw=", "mz xw", "mzxw6ytbo1"] {
            XCTAssertThrowsError(try base32LowerDecode(text.utf8), text)
        }
        // "my" is one byte and two bits that are zero; "mz" leaves a bit set.
        XCTAssertEqual(try base32LowerDecode("my".utf8), [0x66])
        XCTAssertEqual(base32Lower([0x66]), "my")
        XCTAssertThrowsError(try base32LowerDecode("mz".utf8))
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
}
