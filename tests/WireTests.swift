import XCTest
@testable import ScionicMerkleTree

private func everyRequest(_ alg: HashAlg) -> [Request] {
    let hash = Hash.of(alg, bytes("x"))
    return [
        .record(Root(hash: hash)),
        .folder(hash),
        .folderBranch(folder: hash, start: 3, count: 9),
        .folderName(folder: hash, name: "model.safetensors"),
        .file(hash),
        .fileBranch(file: hash, start: 100, count: 100),
        .fileBytes(file: hash, offset: 500 << 30, length: 1 << 30),
        .chunks(file: hash, start: 100, count: 101),
        .chunk(hash),
        .have(hash),
    ]
}

final class WireTests: XCTestCase {
    func testEveryRequestReadsBackAndIsReadInOneWayOnly() throws {
        for alg in HashAlg.allCases {
            for request in everyRequest(alg) {
                let encoded = request.encode()
                XCTAssertEqual(try Request(decoding: encoded), request)
                for cut in 0..<encoded.count {
                    XCTAssertThrowsError(try Request(decoding: Array(encoded[..<cut])), "\(alg) \(request) cut at \(cut)")
                }
                XCTAssertThrowsError(try Request(decoding: encoded + [0]))
            }
            var tags: [UInt8] = []
            for request in everyRequest(alg) where tags.last != request.encode()[0] {
                tags.append(request.encode()[0])
            }
            XCTAssertEqual(tags, Array(0x30...0x39))
            // "Chunks 100 to 200 of this file" is 14 + digestLen bytes (46 for SHA-256, 78 for SHA3-512).
            XCTAssertEqual(everyRequest(alg)[7].encode().count, 14 + alg.digestLen)
        }
        // Longest valid request: folderName with SHA3-512 + 255-byte name = 323 bytes.
        let longest = Request.folderName(folder: Hash.sha3_512(bytes("x")), name: String(repeating: "a", count: 255))
        XCTAssertEqual(longest.encode().count, Scionic.maxRequestBytes)
        XCTAssertEqual(Scionic.maxRequestBytes, 323)
        XCTAssertEqual(try Request(decoding: longest.encode()), longest)
    }

    func testARequestForNothingOrForANameNoFolderHoldsIsRefused() throws {
        for alg in HashAlg.allCases {
            let hash = Hash.of(alg, bytes("x"))
            let tagged = [alg.rawValue] + hash.bytes
            func ranged(_ tag: UInt8, _ start: UInt64, _ count: UInt32) throws -> Request {
                var data: [UInt8] = [tag]
                data += tagged
                data += u64be(start)
                data += u32be(count)
                return try Request(decoding: data)
            }
            for tag: UInt8 in [0x32, 0x35, 0x37] {
                XCTAssertNoThrow(try ranged(tag, 0, 1))
                XCTAssertThrowsError(try ranged(tag, 0, 0))
                XCTAssertThrowsError(try ranged(tag, Scionic.maxListItems, 1))
            }
            func named(_ name: [UInt8]) throws -> Request {
                var data: [UInt8] = [0x33]
                data += tagged
                data += u16be(UInt16(name.count))
                data += name
                return try Request(decoding: data)
            }
            XCTAssertNoThrow(try named(bytes("a")))
            for name: [UInt8] in [[], bytes("."), bytes(".."), bytes("a/b"), bytes("a") + [0], [0xFF]] {
                XCTAssertThrowsError(try named(name), "\(alg) \(name)")
            }
            func stretch(_ offset: UInt64, _ length: UInt64) throws -> Request {
                var data: [UInt8] = [0x36]
                data += tagged
                data += u64be(offset)
                data += u64be(length)
                return try Request(decoding: data)
            }
            XCTAssertNoThrow(try stretch(0, 1))
            XCTAssertThrowsError(try stretch(0, 0))
            XCTAssertThrowsError(try stretch(UInt64.max, 1))
            XCTAssertThrowsError(try Request(decoding: [0x3A] + tagged))
        }
        // Unknown hash algorithm codes are refused in requests.
        let digest32 = Hash.sha256(bytes("x")).bytes
        for badAlg: UInt8 in [0x00, 0x13, 0x16, 0x1e, 0xff] {
            XCTAssertThrowsError(try Request(decoding: [0x30, badAlg] + digest32))
        }
        // SHA3-512 code with only 32 digest bytes is refused.
        XCTAssertThrowsError(try Request(decoding: [0x30, HashAlg.sha3_512.rawValue] + digest32))
    }

    func testAMapOfHeldChunksHasOneBitAChunk() throws {
        var map = try HaveMap(count: 11)
        XCTAssertEqual(map.encode().count, 8 + 2)
        for index: UInt64 in [0, 3, 10] {
            try map.set(index)
        }
        XCTAssertThrowsError(try map.set(11))
        XCTAssertEqual(map.held, 3)
        XCTAssertEqual((0..<16).filter { map.get($0) }, [0, 3, 10])
        let encoded = map.encode()
        XCTAssertEqual(Array(encoded[8...]), [0b1001_0000, 0b0010_0000])
        XCTAssertEqual(try HaveMap(decoding: encoded), map)

        // A bit past the count, a byte too many and a byte too few.
        var past = encoded
        past[9] |= 0b0001_0000
        XCTAssertThrowsError(try HaveMap(decoding: past))
        XCTAssertThrowsError(try HaveMap(decoding: encoded + [0]))
        XCTAssertThrowsError(try HaveMap(decoding: Array(encoded[..<9])))
        // A terabyte file's map is about 60 KB.
        XCTAssertEqual(try HaveMap(count: 500_000).encode().count, 8 + 62_500)
        XCTAssertEqual(try HaveMap(decoding: HaveMap(count: 0).encode()).count, 0)
        XCTAssertEqual(try HaveMap(decoding: HaveMap(count: 8).encode()).count, 8)
        XCTAssertThrowsError(try HaveMap(count: Scionic.maxListItems + 1))
    }

    func testFramesAreToldApartByTheirFirstByte() throws {
        XCTAssertEqual(try Frame(decoding: chunkFrame(bytes("abc"))), .chunk(bytes("abc")[...]))
        let list = [UInt8](repeating: 7, count: 36)
        XCTAssertEqual(try Frame(decoding: fileListFrame(list)), .fileList(list[...]))
        XCTAssertEqual(try Frame(decoding: folderListFrame([])), .folderList([][...]))
        XCTAssertEqual(try Frame(decoding: refusedFrame(.notHeld)), .refused(.notHeld))
        XCTAssertEqual(try Frame(decoding: refusedFrame(.outOfRange)), .refused(.outOfRange))
        XCTAssertEqual(try Frame(decoding: refusedFrame(.notSupported)), .refused(.notSupported))
        let map = try HaveMap(count: 3)
        XCTAssertEqual(try Frame(decoding: haveFrame(map)), .have(map))
        XCTAssertEqual(try Frame(decoding: [0x20, 0x12, 1]), .record([0x20, 0x12, 1][...]))
        let bad: [[UInt8]] = [[], [0x25], [0x27], [0x27, 0], [0x27, 4], [0x27, 1, 1], [0x28], [0x1F]]
        for frame in bad {
            XCTAssertThrowsError(try Frame(decoding: frame), "\(frame)")
        }
        XCTAssertThrowsError(try Frame(decoding: chunkFrame([UInt8](repeating: 0, count: Scionic.maxChunkBytes + 1))))
        XCTAssertNoThrow(try Frame(decoding: chunkFrame([UInt8](repeating: 0, count: Scionic.maxChunkBytes))))
    }

    func testNonExhaustiveWireEnumsAcceptUnknownDefault() throws {
        func code(of refusal: Refusal) -> UInt8 {
            switch refusal {
            case .notHeld: return 1
            case .outOfRange: return 2
            case .notSupported: return 3
            @unknown default: return 0
            }
        }
        XCTAssertEqual([Refusal.notHeld, .outOfRange, .notSupported].map(code), [1, 2, 3])

        let frame = try Frame(decoding: refusedFrame(.notSupported))
        let isNotSupported: Bool
        switch frame {
        case .record, .fileList, .folderList, .fileBranch, .folderBranch, .chunk, .have:
            isNotSupported = false
        case let .refused(why):
            isNotSupported = why == .notSupported
        @unknown default:
            isNotSupported = false
        }
        XCTAssertTrue(isNotSupported)

        let req = try Request(decoding: Request.record(Root(hash: Hash.sha256(bytes("x")))).encode())
        let isRecord: Bool
        switch req {
        case .record: isRecord = true
        case .folder, .folderBranch, .folderName, .file, .fileBranch, .fileBytes, .chunks, .chunk, .have:
            isRecord = false
        @unknown default:
            isRecord = false
        }
        XCTAssertTrue(isRecord)
    }

    func testFramesGoThroughAStreamWholeOrNotAtAll() throws {
        let stream = BytesSink()
        try writeFrame(stream, bytes("one"))
        try writeFrame(stream, bytes("three"))
        let input = BytesSource(stream.bytes)
        XCTAssertEqual(try readFrame(input, limit: 16), bytes("one"))
        XCTAssertEqual(try readFrame(input, limit: 16), bytes("three"))
        XCTAssertNil(try readFrame(input, limit: 16))

        // A frame over the limit is refused before it is read.
        XCTAssertThrowsError(try readFrame(BytesSource(stream.bytes), limit: 2)) { error in
            guard case ScionicError.limitExceeded = error else {
                return XCTFail("\(error)")
            }
        }
        // A stream that ends inside a length or inside a frame.
        for cut in [1, 3, 5, 6] {
            XCTAssertThrowsError(try readFrame(BytesSource(Array(stream.bytes[..<cut])), limit: 16), "cut at \(cut)")
        }
        XCTAssertThrowsError(try readFrame(BytesSource([0, 0, 0, 0]), limit: 16))
    }
}
