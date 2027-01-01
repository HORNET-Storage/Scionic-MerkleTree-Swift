// Syncing by file hash and chunk number: a whole tree into a store, parts of a
// tree straight from a peer, and a tree as one stream.

import Foundation
import XCTest
@testable import ScionicMerkleTree

func targetAt(_ store: MemoryStore, _ root: Root, _ path: String) throws -> Target {
    guard let entry = try lookup(store, root, path: path) else {
        throw TestFailure("\(path) is not in the tree")
    }
    return entry.target
}

final class SyncTests: XCTestCase {
    func testATreeIsFetchedWholeIntoAnEmptyStore() throws {
        let (_, source, root) = try sampleTree("sync-whole")
        let dest = MemoryStore()
        let peer = TestPeer(source)
        let summary = try fetchFixed(dest, root, from: peer)
        XCTAssertEqual(summary, try verifyFixed(dest, root))
        XCTAssertEqual(try contents(dest), try contents(source))

        // Each thing came once: the record, 5 folders, 6 files, 76 chunks.
        XCTAssertEqual(peer.wire.framesOf(FrameTag.record), 1)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.folderList), 5)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.fileList), 6)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.chunk), 76)
        XCTAssertEqual(peer.wire.frames.count, 88)

        // From the top down. The record is asked for first, a list only once the
        // list that names it is in, and chunks only by their file's hash and
        // their numbers in it.
        var known = [root.hash]
        var askedChunks: UInt64 = 0
        for request in peer.wire.requests {
            switch try Request(decoding: request) {
            case let .record(asked):
                XCTAssertEqual(asked, root)
            case let .folder(folder):
                XCTAssertTrue(known.contains(folder))
                let list = try FolderList(decoding: XCTUnwrap(dest.get(.folderList, folder)), alg: .sha256)
                known.append(contentsOf: list.entries.map(\.hash))
            case let .file(file):
                XCTAssertTrue(known.contains(file))
            case let .chunks(file, _, count):
                XCTAssertTrue(known.contains(file))
                askedChunks += UInt64(count)
            case let other:
                XCTFail("a whole tree is not fetched by \(other)")
            }
            if known.count == 1 {
                known.append(try recordOf(dest, root).top.hash)
            }
        }
        XCTAssertEqual(askedChunks, 76)
    }

    func testChunksAreAskedForByTheirFileAndTheirNumbers() throws {
        let (_, source, root) = try sampleTree("sync-numbers")
        let peer = TestPeer(source)
        try fetchFixed(MemoryStore(), root, from: peer)
        let model = try targetAt(source, root, "weights/model.bin")
        // The file has 63 chunks, and two names. All of its chunks are asked for
        // once, in one request of 46 bytes (tag + alg + 32-byte hash + start + count).
        let forModel = try peer.wire.requests.filter { request in
            if case let .chunks(file, _, _) = try Request(decoding: request) {
                return file == model.hash
            }
            return false
        }
        XCTAssertEqual(forModel.count, 1)
        XCTAssertEqual(forModel.first?.count, 46)
        XCTAssertEqual(try Request(decoding: forModel[0]), .chunks(file: model.hash, start: 0, count: 63))
    }

    func testWhatAReceiverHoldsIsNotAskedForAgain() throws {
        let temp = try TempDir("sync-held")
        let folder = try sampleFolder(temp.path, "sample")
        let source = MemoryStore()
        let first = try build(source, path: folder, options: smallOptions())
        let dest = MemoryStore()
        try fetchFixed(dest, first, from: TestPeer(source))

        // A second tree: one chunk of one file changed, a file that is there
        // already under another name, and one new file of two chunks.
        var model = corpusBytes("model", 1_000)
        model.replaceSubrange(320..<336, with: corpusBytes("changed", 16))
        try writeFile(folder + "/weights/model.bin", model)
        try writeFile(folder + "/weights/a-again.bin", corpusBytes("shard-a", 100))
        try writeFile(folder + "/new.txt", corpusBytes("new", 20))
        let second = try build(source, path: folder, options: smallOptions())

        let peer = TestPeer(source)
        try fetchFixed(dest, second, from: peer)
        // The record, the two folders on the way to the changes, the lists of the
        // changed file and the new one, and three chunks.
        XCTAssertEqual(peer.wire.framesOf(FrameTag.record), 1)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.folderList), 2)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.fileList), 2)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.chunk), 3)
        // The one changed chunk of the file was asked for by its number.
        let changed = try targetAt(source, second, "weights/model.bin")
        XCTAssertTrue(peer.wire.requests.contains(Request.chunks(file: changed.hash, start: 20, count: 1).encode()))
        _ = try verifyFixed(dest, first)
        _ = try verifyFixed(dest, second)

        // A tree that is held whole is not asked about at all.
        let idle = TestPeer(source)
        try fetchFixed(dest, second, from: idle)
        XCTAssertTrue(idle.wire.requests.isEmpty)
    }

    func testChunksHeldFromAnywhereElseAreSkippedByTheirHash() throws {
        let (_, source, root) = try sampleTree("sync-elsewhere")
        let model = try targetAt(source, root, "weights/model.bin")
        let dest = MemoryStore()
        // The receiver has the file's bytes from somewhere else, as bare chunks.
        for item in try fileOf(source, model).items {
            try dest.put(.chunk, item.hash, XCTUnwrap(source.get(.chunk, item.hash)))
        }
        let peer = TestPeer(source)
        try fetchFixed(dest, root, from: peer)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.chunk), 76 - 63)
        _ = try verifyFixed(dest, root)
    }

    func testAFetchThatStopsGoesOnFromWhatIsHeld() throws {
        let (_, source, root) = try sampleTree("sync-resume")
        let dest = MemoryStore()
        // A peer that goes silent after 30 frames.
        var left = 30
        let flaky = TestPeer(source) { _, frames in
            let keep = min(frames.count, left)
            left -= keep
            return Array(frames.prefix(keep))
        }
        assertFails(try fetchFixed(dest, root, from: flaky), "peer")
        XCTAssertEqual(flaky.wire.frames.count, 30)
        assertFails(try verifyFixed(dest, root), "missing")

        let peer = TestPeer(source)
        try fetchFixed(dest, root, from: peer)
        XCTAssertEqual(peer.wire.frames.count, 88 - 30, "nothing came twice")
        XCTAssertEqual(peer.wire.framesOf(FrameTag.record), 0)
        _ = try verifyFixed(dest, root)
    }

    func testOneNameIsLookedUpWithoutTheFolder() throws {
        let (_, source, root) = try sampleTree("sync-name")
        let peer = TestPeer(source)
        let remote = try openRemoteFixed(peer: peer, root: root)
        XCTAssertEqual(remote.record, try recordOf(source, root))
        for path in ["readme.txt", "weights", "weights/model.bin", "weights/shards/a.bin", "nothing-here"] {
            XCTAssertEqual(try remote.lookup(path), try lookup(source, root, path: path), path)
            XCTAssertNotNil(try remote.lookup(path), path)
        }
        for path in ["a", "zzz", "readme.txs", "weights/shards/aa.bin", "weights/model.bin/x", "nothing-here/x", "Weights"] {
            XCTAssertNil(try remote.lookup(path), path)
        }
        assertFails(try remote.lookup("weights/../readme.txt"))
        // The record, and one small frame for each name on the way: no folder's
        // whole list, no file's list, and no chunk.
        XCTAssertEqual(peer.wire.framesOf(FrameTag.record), 1)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.folderBranch), peer.wire.frames.count - 1)
        XCTAssertTrue(peer.wire.frames.allSatisfy { $0.count < 600 })
    }

    func testAStretchOfAFileIsReadWithoutTheRest() throws {
        let (_, source, root) = try sampleTree("sync-stretch")
        let model = try targetAt(source, root, "weights/model.bin")
        let content = corpusBytes("model", 1_000)
        var peer = TestPeer(source)
        var remote = try openRemoteFixed(peer: peer, root: root)
        var out = BytesSink()
        try remote.read(model, offset: 100, length: 333, to: out)
        XCTAssertEqual(out.bytes, Array(content[100..<433]))
        // Bytes 100 to 432 lie in chunks 6 to 27. The record, one branch of the
        // file's list, and those 22 chunks came, and nothing else.
        XCTAssertEqual(peer.wire.framesOf(FrameTag.fileBranch), 1)
        XCTAssertEqual(peer.wire.framesOf(FrameTag.chunk), 22)
        XCTAssertEqual(peer.wire.frames.count, 24)
        XCTAssertTrue(peer.wire.requests.contains(Request.chunks(file: model.hash, start: 6, count: 22).encode()))

        peer = TestPeer(source)
        remote = try openRemoteFixed(peer: peer, root: root)
        for (offset, length): (UInt64, UInt64) in [(0, 1), (0, 16), (15, 2), (16, 16), (999, 1), (992, 8), (0, 1_000), (500, 0), (1_000, 0)] {
            out = BytesSink()
            try remote.read(model, offset: offset, length: length, to: out)
            XCTAssertEqual(out.bytes, Array(content[Int(offset)..<Int(offset + length)]), "\(offset)+\(length)")
        }
        out = BytesSink()
        assertFails(try remote.read(model, offset: 0, length: 1_001, to: out))
        assertFails(try remote.read(model, offset: 1_001, length: 0, to: out))
        let weights = try targetAt(source, root, "weights")
        assertFails(try remote.read(weights, offset: 0, length: 1, to: out))
        XCTAssertTrue(out.bytes.isEmpty)
    }

    func testEveryStretchOfASmallFileReadsBackFromAPeer() throws {
        let (_, source, root) = try sampleTree("sync-every-stretch")
        let shard = try targetAt(source, root, "weights/shards/a.bin")
        let content = corpusBytes("shard-a", 100)
        let remote = try openRemoteFixed(peer: TestPeer(source), root: root)
        for offset in 0..<100 {
            for length in 1...(100 - offset) {
                let out = BytesSink()
                try remote.read(shard, offset: UInt64(offset), length: UInt64(length), to: out)
                XCTAssertEqual(out.bytes, Array(content[offset..<(offset + length)]), "\(offset)+\(length)")
            }
        }
    }

    func testABranchOfAFoldersEntriesIsListed() throws {
        let (_, source, root) = try sampleTree("sync-entries")
        let weights = try targetAt(source, root, "weights")
        let nothing = try targetAt(source, root, "nothing-here")
        let model = try targetAt(source, root, "weights/model.bin")
        let all = try folderOf(source, weights)
        XCTAssertEqual(all.count, 3)
        let remote = try openRemoteFixed(peer: TestPeer(source), root: root)

        let listed = try remote.entries(weights, start: 0, count: 10)
        XCTAssertEqual([listed.total, listed.start], [3, 0])
        XCTAssertEqual(listed.entries, all.entries)
        let one = try remote.entries(weights, start: 1, count: 1)
        XCTAssertEqual([one.total, one.start], [3, 1])
        XCTAssertEqual(one.entries, Array(all.entries[1..<2]))
        XCTAssertEqual(one.entries.first?.name, "model.bin")
        assertFails(try remote.entries(weights, start: 3, count: 1), "peer")
        let empty = try remote.entries(nothing, start: 0, count: 5)
        XCTAssertEqual(empty.total, 0)
        XCTAssertTrue(empty.entries.isEmpty)
        assertFails(try remote.entries(model, start: 0, count: 1))
        assertFails(try remote.entry(model, name: "x"))
        XCTAssertNil(try remote.entry(nothing, name: "x"))
    }

    func testAPeerSaysWhichChunksItHolds() throws {
        let (_, source, root) = try sampleTree("sync-have")
        let model = try targetAt(source, root, "weights/model.bin")
        let list = try fileOf(source, model)
        for gone in [3, 7, 62] {
            try source.remove(.chunk, list.items[gone].hash)
        }
        let remote = try openRemoteFixed(peer: TestPeer(source), root: root)
        let map = try remote.have(model)
        XCTAssertEqual([map.count, map.held], [63, 60])
        XCTAssertEqual((0..<63).filter { !map.get($0) }, [3, 7, 62])
        // 63 bits take 8 bytes, after the count.
        XCTAssertEqual(map.encode().count, 16)
    }

    func testATreeGoesThroughABundleAndBack() throws {
        let (temp, source, root) = try sampleTree("sync-bundle")
        let bundle = BytesSink()
        try exportBundle(source, root, to: bundle)
        XCTAssertEqual(Array(bundle.bytes.prefix(8)), Scionic.bundleMagic)
        // Each thing once: 88 frames (with 4-byte length each, 87 1-byte tags),
        // followed by 4-byte sentinel + 8-byte count + 88*45-byte index + 28-byte trailer.
        let bytesKept = Stored.allCases.reduce(UInt64(0)) { $0 + source.bytes($1) }
        let footerBytes: UInt64 = 12 + 88 * 45 + UInt64(Scionic.bundleTrailerBytes)
        XCTAssertEqual(UInt64(bundle.bytes.count), 8 + bytesKept + 88 * 4 + 87 + footerBytes)

        let dest = MemoryStore()
        let summary = try importBundleFixed(dest, root, from: BytesSource(bundle.bytes))
        XCTAssertEqual(summary, try verifyFixed(dest, root))
        XCTAssertEqual(try contents(dest), try contents(source))
        // Into a store that holds it all already: nothing is kept twice.
        try importBundleFixed(dest, root, from: BytesSource(bundle.bytes))
        XCTAssertEqual(try contents(dest), try contents(source))

        // A bundle as a file on disk.
        let path = temp.join("tree.bundle")
        try exportBundle(source, root, to: createFileAt(path))
        let fromDisk = MemoryStore()
        try importBundleFixed(fromDisk, root, from: openFileAt(path))
        XCTAssertEqual(try contents(fromDisk), try contents(source))

        // A bundle that stops early leaves a tree that is not whole, and says so.
        for cut in [0, 7, 8, 9, 200, bundle.bytes.count - 1] {
            assertFails(try importBundleFixed(MemoryStore(), root, from: BytesSource(Array(bundle.bytes[..<cut]))), nil, "cut at \(cut)")
        }
        // A stream that is no bundle.
        var other = bundle.bytes
        other[0] ^= 1
        assertFails(try importBundleFixed(MemoryStore(), root, from: BytesSource(other)))
        // A bundle of one tree is not taken for another.
        let wrong = Root.of(alg: .sha256, record: bytes("another tree"))
        assertFails(try importBundleFixed(MemoryStore(), wrong, from: BytesSource(bundle.bytes)), "hashMismatch")
    }

    func testAResponderSaysWhatItDoesNotHoldAndWhatLiesOutside() throws {
        let (_, source, root) = try sampleTree("sync-refusals")
        let model = try targetAt(source, root, "weights/model.bin")
        let weights = try targetAt(source, root, "weights")
        let unknown = Hash.sha256(bytes("nobody holds this"))
        let responder = Responder(source)
        func answer(_ request: Request) throws -> [[UInt8]] {
            var frames: [[UInt8]] = []
            try responder.answer(request.encode()) { frames.append(Array($0)) }
            return frames
        }
        func refused(_ request: Request, _ why: Refusal) throws {
            let frames = try answer(request)
            XCTAssertEqual(frames.count, 1, "\(request)")
            XCTAssertEqual(try Frame(decoding: frames[0]), .refused(why), "\(request)")
        }
        let notHeld: [Request] = [
            .record(Root(hash: unknown)),
            .folder(unknown),
            .file(unknown),
            .chunk(unknown),
            .have(unknown),
            .folderBranch(folder: unknown, start: 0, count: 1),
            .folderName(folder: unknown, name: "a"),
            .fileBranch(file: unknown, start: 0, count: 1),
            .fileBytes(file: unknown, offset: 0, length: 1),
            .chunks(file: unknown, start: 0, count: 1),
            // A folder is not found as a file, nor a file as a folder.
            .file(weights.hash),
            .folder(model.hash),
        ]
        for request in notHeld {
            try refused(request, .notHeld)
        }
        let outside: [Request] = [
            .folderBranch(folder: weights.hash, start: 3, count: 1),
            .fileBranch(file: model.hash, start: 63, count: 1),
            .fileBytes(file: model.hash, offset: 1_000, length: 1),
            .chunks(file: model.hash, start: 63, count: 1),
        ]
        for request in outside {
            try refused(request, .outOfRange)
        }

        // What reaches past the end is cut off at the end.
        XCTAssertEqual(try answer(.chunks(file: model.hash, start: 60, count: 10)).count, 3)
        let frames = try answer(.fileBytes(file: model.hash, offset: 990, length: 10_000))
        guard case let .fileBranch(branch) = try Frame(decoding: frames[0]) else {
            return XCTFail("no branch")
        }
        XCTAssertEqual(branch.start, 61)
        XCTAssertEqual(branch.items.count, 2)
        XCTAssertEqual(try branch.check(file: model, chunking: nil), 976)

        // Chunks come in order, up to the first one that is not held.
        try source.remove(.chunk, fileOf(source, model).items[12].hash)
        let some = try answer(.chunks(file: model.hash, start: 10, count: 5))
        XCTAssertEqual(some.count, 3)
        XCTAssertEqual(some.first?.first, FrameTag.chunk)
        XCTAssertEqual(some.dropFirst().first?.first, FrameTag.chunk)
        XCTAssertEqual(try Frame(decoding: some[2]), .refused(.notHeld))

        // An unknown request tag within Scionic.maxRequestBytes gets Refusal.notSupported.
        let maxUnknown = [UInt8](repeating: 0xFF, count: Scionic.maxRequestBytes)
        for unknownReq: [UInt8] in [[0x3A], [UInt8](repeating: 0x3A, count: 33), maxUnknown] {
            var got: [[UInt8]] = []
            try responder.answer(unknownReq) { got.append(Array($0)) }
            XCTAssertEqual(got.count, 1)
            XCTAssertEqual(try Frame(decoding: got[0]), .refused(.notSupported))
        }
        // A client receiving Refusal.notSupported surfaces a distinct Peer error.
        let unsupportedPeer = ScriptedPeer { _ in [[0x27, 3]] }
        if case let .peer(detail)? = assertFails(try openRemoteFixed(peer: unsupportedPeer, root: root), "peer") {
            XCTAssertTrue(detail.contains("does not support"), detail)
        }

        // A request that is empty, too long, or a malformed known request is an error, and gets no frame.
        let overlongUnknown = [UInt8](repeating: 0x3A, count: Scionic.maxRequestBytes + 1)
        var count = 0
        for request: [UInt8] in [
            [],
            [0x30],
            [UInt8](repeating: 0x30, count: 33),
            [UInt8](repeating: 0x37, count: 44),
            overlongUnknown,
        ] {
            assertFails(try responder.answer(request) { _ in count += 1 })
        }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(weights.kind, .folder)
    }

    func testASHA3_512TreeSyncsRemotesAndBundlesEndToEnd() throws {
        let (_, source, root) = try sampleTree("sync-sha3", hash: .sha3_512)
        XCTAssertEqual(root.alg, .sha3_512)

        // Whole-tree fetch over TestPeer.
        let dest = MemoryStore()
        let peer = TestPeer(source)
        let summary = try fetchFixed(dest, root, from: peer)
        XCTAssertEqual(summary, try verifyFixed(dest, root, rechunk: true))
        XCTAssertEqual(try contents(dest), try contents(source))

        // SHA3-512 chunks request is 78 bytes (tag + alg + 64-byte hash + start + count).
        let model = try targetAt(source, root, "weights/model.bin")
        let forModel = try peer.wire.requests.filter { request in
            if case let .chunks(file, _, _) = try Request(decoding: request) {
                return file == model.hash
            }
            return false
        }
        XCTAssertEqual(forModel.count, 1)
        XCTAssertEqual(forModel.first?.count, 78)

        // Remote lookup, byte-range read, entries listing, and have map.
        let remote = try openRemoteFixed(peer: TestPeer(source), root: root)
        XCTAssertEqual(try remote.lookup("weights/model.bin")?.target, model)
        XCTAssertNil(try remote.lookup("weights/absent"))
        let out = BytesSink()
        try remote.read(model, offset: 100, length: 333, to: out)
        XCTAssertEqual(out.bytes, Array(corpusBytes("model", 1_000)[100..<433]))
        XCTAssertEqual(try remote.have(model).held, 63)
        let weights = try targetAt(source, root, "weights")
        XCTAssertEqual(try remote.entries(weights, start: 0, count: 10).total, 3)

        // Bundle export & import.
        let bundle = BytesSink()
        try exportBundle(source, root, to: bundle)
        XCTAssertEqual(Array(bundle.bytes.prefix(8)), Scionic.bundleMagic)
        let imported = MemoryStore()
        let importedSummary = try importBundleFixed(imported, root, from: BytesSource(bundle.bytes))
        XCTAssertEqual(importedSummary, summary)
        XCTAssertEqual(try contents(imported), try contents(source))
    }

    func testIndexedBundleStoreServesRandomAccessAndRejectsCorruption() throws {
        let temp = try TempDir("bundle-store")
        let payload = corpusBytes("bundle-store-payload", 3 << 20)
        for (alg, chunking) in [
            (HashAlg.sha256, Chunking.fastCDCv1),
            (HashAlg.sha256, Chunking.fastCDC256kV1),
            (HashAlg.sha3_512, Chunking.fastCDC256kV1),
        ] {
            let source = MemoryStore()
            let builder = Builder(store: source, chunking: chunking, hash: alg)
            let small = try builder.file(bytes: bytes("hello scionic"))
            let big = try builder.file(bytes: payload)
            let empty = try builder.file(bytes: [])
            let top = try builder.folder([
                Entry(name: "big.bin", target: big),
                Entry(name: "empty.bin", target: empty),
                Entry(name: "hello.txt", target: small),
            ])
            let root = try builder.finish(top: top)

            let path = temp.join("\(alg.name)-\(chunking.tag).bundle")
            let sink = try createFileAt(path)
            try exportBundle(source, root, to: sink)
            sink.close()

            // Open directly from disk with zero unpacking.
            let bundleStore = try BundleStore(path: path)
            XCTAssertEqual(bundleStore.root, root)
            XCTAssertEqual(bundleStore.alg, alg)
            let summary = try verify(bundleStore, root)
            XCTAssertEqual(bundleStore.entryCount, 1 + summary.folders + summary.files + summary.record.totals.chunks)

            // Lookup, whole-file read, and range read straight from BundleStore.
            let found = try XCTUnwrap(lookup(bundleStore, root, path: "big.bin"))
            XCTAssertEqual(try readFile(bundleStore, found.target), payload)
            let slice = BytesSink()
            try readRange(bundleStore, found.target, offset: 700_000, length: 123_456, to: slice)
            XCTAssertEqual(slice.bytes, Array(payload[700_000..<823_456]))
            let foundEmpty = try XCTUnwrap(lookup(bundleStore, root, path: "empty.bin"))
            XCTAssertTrue(try readFile(bundleStore, foundEmpty.target).isEmpty)

            // Serve a Responder directly from BundleStore to both Remote and fetch.
            let peer = Responder(bundleStore)
            let remote = try Remote(peer: peer, root: root)
            let remoteSlice = BytesSink()
            try remote.read(found.target, offset: 1_000_000, length: 4096, to: remoteSlice)
            XCTAssertEqual(remoteSlice.bytes, Array(payload[1_000_000..<1_004_096]))

            let mirror = MemoryStore()
            let fetched = try fetch(mirror, root, from: peer)
            XCTAssertEqual(fetched, summary)
            XCTAssertEqual(try contents(mirror), try contents(source))

            // BundleStore is strictly read-only.
            assertFails(try bundleStore.put(.chunk, Hash.of(alg, bytes("x")), bytes("x")), "invalidData")
            assertFails(try bundleStore.remove(.record, root.hash), "invalidData")

            // Closing a BundleStore is idempotent and subsequent reads fail cleanly.
            bundleStore.close()
            bundleStore.close()
            assertFails(try bundleStore.get(.record, root.hash), "invalidData")

            // Also test in-memory BundleStore(bytes:) and corruptions.
            let raw = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
            let memStore = try BundleStore(bytes: raw)
            XCTAssertEqual(memStore.root, root)
            XCTAssertEqual(try verify(memStore, root), summary)

            // Trailing garbage byte refused by both importBundle and BundleStore.
            var withTail = raw
            withTail.append(0)
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(withTail)), "invalidData")
            assertFails(try BundleStore(bytes: withTail), "invalidData")

            // Corrupt trailer magic refused.
            var badMagic = raw
            badMagic[badMagic.count - 1] ^= 1
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(badMagic)), "invalidData")
            assertFails(try BundleStore(bytes: badMagic), "invalidData")

            // Corrupt reserved byte in trailer refused.
            var badReserved = raw
            let trailerStart = badReserved.count - Scionic.bundleTrailerBytes
            badReserved[trailerStart + 1] = 1
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(badReserved)), "invalidData")
            assertFails(try BundleStore(bytes: badReserved), "invalidData")

            // Unsorted index entries refused on streaming import.
            if memStore.entryCount >= 3 {
                let entryWidth = 1 + alg.digestLen + 8 + 4
                let indexOffset = Int(raw[(trailerStart + 12)..<(trailerStart + 20)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
                var unsorted = raw
                let e1 = indexOffset + entryWidth
                let e2 = indexOffset + 2 * entryWidth
                let copy1 = Array(unsorted[e1..<e2])
                let copy2 = Array(unsorted[e2..<(e2 + entryWidth)])
                unsorted.replaceSubrange(e1..<e2, with: copy2)
                unsorted.replaceSubrange(e2..<(e2 + entryWidth), with: copy1)
                assertFails(try importBundle(MemoryStore(), root, from: BytesSource(unsorted)), "invalidData")
            }
        }
    }

    func testFetchFileSyncsSingleFilesVerifiesChunksAndSkipsHeld() throws {
        let data = corpusBytes("fetch-file-data", 2 << 20)
        for (alg, chunking) in [
            (HashAlg.sha256, Chunking.fastCDCv1),
            (HashAlg.sha256, Chunking.fastCDC256kV1),
            (HashAlg.sha3_512, Chunking.fastCDC256kV1),
        ] {
            let source = MemoryStore()
            let builder = Builder(store: source, chunking: chunking, hash: alg)
            let file = try builder.file(bytes: data)
            let empty = try builder.file(bytes: [])
            let sourceList = try fileOf(source, file)

            // Full fetch of a single file into an empty store (no root needed!).
            let dest = MemoryStore()
            let peer = TestPeer(source)
            let fetched = try fetchFile(dest, file, chunking: chunking, from: peer)
            XCTAssertEqual(fetched, sourceList)
            XCTAssertEqual(try readFile(dest, file), data)
            XCTAssertEqual(dest.count(.record), 0)
            XCTAssertEqual(dest.count(.folderList), 0)

            // Empty file fetch works cleanly.
            let emptyList = try fetchFile(dest, empty, chunking: chunking, from: peer)
            XCTAssertTrue(emptyList.items.isEmpty)
            XCTAssertTrue(try readFile(dest, empty).isEmpty)

            // Partial store skips already-held chunks and fetches only missing ones.
            let partial = MemoryStore()
            let firstChunk = sourceList.items[0]
            let firstBytes = try XCTUnwrap(source.get(.chunk, firstChunk.hash))
            try partial.put(.chunk, firstChunk.hash, firstBytes)
            let partialPeer = TestPeer(source)
            try fetchFile(partial, file, chunking: chunking, from: partialPeer)
            XCTAssertEqual(try readFile(partial, file), data)
            let askedStart0 = try partialPeer.wire.requests.contains { raw in
                if case .chunks(_, let start, _) = try Request(decoding: raw) {
                    return start == 0
                }
                return false
            }
            XCTAssertFalse(askedStart0)
        }

        // Repeated chunks within a file (fixed-16 opt-in vs default refusal).
        let fixed = try Chunking.fixed(16)
        let source = MemoryStore()
        let builder = Builder(store: source, chunking: fixed)
        let block = corpusBytes("repeat-chunk", 16)
        let repeatedData = block + block + bytes("tail")
        let repeated = try builder.file(bytes: repeatedData)
        let peer = TestPeer(source)
        assertFails(try fetchFile(MemoryStore(), repeated, chunking: fixed, from: peer), "invalidData")
        let dest = MemoryStore()
        try fetchFile(dest, repeated, chunking: fixed, from: peer, options: fixedIntake)
        XCTAssertEqual(try readFile(dest, repeated), repeatedData)

        // Tampered chunk from peer is rejected and never stored.
        let badPeer = ScriptedPeer { raw in
            switch try! Request(decoding: raw) {
            case let .file(h):
                return [fileListFrame(try! source.get(.fileList, h)!)]
            case .chunks:
                return [chunkFrame([UInt8](repeating: 0xff, count: 16))]
            default:
                return []
            }
        }
        let clean = MemoryStore()
        assertFails(try fetchFile(clean, repeated, chunking: fixed, from: badPeer, options: fixedIntake))
        XCTAssertEqual(clean.count(.chunk), 0)

        // A lying file list that claims a different length for an already-held sound
        // chunk must fail with sizeMismatch WITHOUT deleting the sound chunk.
        let soundStore = MemoryStore()
        let soundBytes = bytes("0123456789abcdef")
        let soundHash = Hash.sha256(soundBytes)
        try soundStore.put(.chunk, soundHash, soundBytes)
        let lyingList = try FileList(alg: .sha256, items: [ChunkRef(hash: soundHash, length: 8)])
        let lyingBytes = lyingList.encode()
        let lyingPeer = ScriptedPeer { _ in [fileListFrame(lyingBytes)] }
        assertFails(
            try fetchFile(soundStore, lyingList.target, chunking: fixed, from: lyingPeer, options: fixedIntake),
            "sizeMismatch"
        )
        XCTAssertEqual(try soundStore.get(.chunk, soundHash), soundBytes)
        XCTAssertFalse(try soundStore.has(.fileList, lyingList.hash))
    }

    func testFetchFileDoesNotPersistRejectedFileList() throws {
        let fixed = try Chunking.fixed(16)
        let chunkA = bytes("0123456789abcdef")
        let hashA = Hash.sha256(chunkA)

        // 1. A FileList naming the same chunk twice with different lengths must
        //    fail with sizeMismatch and must not be persisted in the store.
        let dupList = try FileList(
            alg: .sha256,
            items: [ChunkRef(hash: hashA, length: 16), ChunkRef(hash: hashA, length: 8)]
        )
        let dupBytes = dupList.encode()
        let dupPeer = ScriptedPeer { _ in [fileListFrame(dupBytes)] }
        let dupStore = MemoryStore()
        assertFails(
            try fetchFile(dupStore, dupList.target, chunking: fixed, from: dupPeer, options: fixedIntake),
            "sizeMismatch"
        )
        XCTAssertFalse(try dupStore.has(.fileList, dupList.hash))

        // 2. If the store held a corrupt FileList and the replacement fetched
        //    from the peer fails Step 2, the corrupt list is removed and the
        //    rejected replacement is not persisted.
        let corruptStore = MemoryStore()
        try corruptStore.put(.fileList, dupList.hash, bytes("corrupt-bytes"))
        var peerCalls = 0
        let countingPeer = ScriptedPeer { _ in
            peerCalls += 1
            return [fileListFrame(dupBytes)]
        }
        assertFails(
            try fetchFile(corruptStore, dupList.target, chunking: fixed, from: countingPeer, options: fixedIntake),
            "sizeMismatch"
        )
        XCTAssertEqual(peerCalls, 1)
        XCTAssertFalse(try corruptStore.has(.fileList, dupList.hash))
    }

    func testStreamingImportRejectsLyingBundleIndexAndExportFlushes() throws {
        for alg in [HashAlg.sha256, HashAlg.sha3_512] {
            let source = MemoryStore()
            let builder = Builder(store: source, chunking: .fastCDC256kV1, hash: alg)
            let a = try builder.file(bytes: bytes("alpha"))
            let b = try builder.file(bytes: bytes("bravo"))
            let top = try builder.folder([
                Entry(name: "a.txt", target: a),
                Entry(name: "b.txt", target: b),
            ])
            let root = try builder.finish(top: top)

            let sink = BytesSink()
            try exportBundle(source, root, to: sink)
            let raw = sink.bytes

            // Valid bundle imports cleanly into both empty and pre-populated stores.
            let dest = MemoryStore()
            _ = try importBundle(dest, root, from: BytesSource(raw))
            _ = try importBundle(dest, root, from: BytesSource(raw))

            let dlen = alg.digestLen
            let entryWidth = 1 + dlen + 8 + 4
            let trailerStart = raw.count - Scionic.bundleTrailerBytes
            let entryCount = Int(raw[(trailerStart + 4)..<(trailerStart + 12)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            let indexOffset = Int(raw[(trailerStart + 12)..<(trailerStart + 20)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            XCTAssertGreaterThanOrEqual(entryCount, 5)

            // 1. Entry 0 claims one extra byte of record length (within framesEnd).
            var badRecLen = raw
            let lenPos = indexOffset + 1 + dlen + 8
            let origLen = UInt32(badRecLen[lenPos]) << 24
                | UInt32(badRecLen[lenPos + 1]) << 16
                | UInt32(badRecLen[lenPos + 2]) << 8
                | UInt32(badRecLen[lenPos + 3])
            badRecLen.replaceSubrange(lenPos..<(lenPos + 4), with: u32be(origLen + 1))
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(badRecLen)), "invalidData")
            assertFails(try importBundle(dest, root, from: BytesSource(badRecLen)), "invalidData")

            // 2. Last two chunk rows swap offsets (stays strictly sorted by key!).
            var swapped = raw
            let r1 = indexOffset + (entryCount - 2) * entryWidth + 1 + dlen
            let r2 = indexOffset + (entryCount - 1) * entryWidth + 1 + dlen
            let meta1 = Array(swapped[r1..<(r1 + 12)])
            let meta2 = Array(swapped[r2..<(r2 + 12)])
            swapped.replaceSubrange(r1..<(r1 + 12), with: meta2)
            swapped.replaceSubrange(r2..<(r2 + 12), with: meta1)
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(swapped)), "invalidData")
            assertFails(try importBundle(dest, root, from: BytesSource(swapped)), "invalidData")

            // 3. Last index row lies about its digest (replacing with 0xff..ff, still sorted).
            var badDigest = raw
            let dPos = indexOffset + (entryCount - 1) * entryWidth + 1
            badDigest.replaceSubrange(dPos..<(dPos + dlen), with: repeatElement(UInt8(0xff), count: dlen))
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(badDigest)), "invalidData")
            assertFails(try importBundle(dest, root, from: BytesSource(badDigest)), "invalidData")

            // 4. Last index row shifts offset by -1 (still within framesEnd).
            var badOffset = raw
            let oPos = indexOffset + (entryCount - 1) * entryWidth + 1 + dlen
            let origOff = badOffset[oPos..<(oPos + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            badOffset.replaceSubrange(oPos..<(oPos + 8), with: u64be(origOff - 1))
            assertFails(try importBundle(MemoryStore(), root, from: BytesSource(badOffset)), "invalidData")
            assertFails(try importBundle(dest, root, from: BytesSource(badOffset)), "invalidData")
        }

        // exportBundle must flush its sink and propagate flush errors.
        struct FlushFailed: Error {}
        final class FailOnFlushSink: ByteSink {
            func write(_ bytes: UnsafeRawBufferPointer) throws {}
            func flush() throws { throw FlushFailed() }
        }
        let source = MemoryStore()
        let builder = Builder(store: source, chunking: .fastCDCv1)
        let f = try builder.file(bytes: bytes("flush check"))
        let root = try builder.finish(top: f)
        assertFails(try exportBundle(source, root, to: FailOnFlushSink()), "stream")
    }

    func testFetchFileHandlesOneChunkPerReplyInOrder() throws {
        let source = MemoryStore()
        let fixed = try Chunking.fixed(16)
        let builder = Builder(store: source, chunking: fixed)
        let payload = corpusBytes("slow-peer-file", 16 * 150 + 5)
        let file = try builder.file(bytes: payload)
        let list = try fileOf(source, file)
        XCTAssertEqual(list.count, 151)

        final class OneChunkPeer: Peer {
            let source: MemoryStore
            let list: FileList
            var requests = 0

            init(source: MemoryStore, list: FileList) {
                self.source = source
                self.list = list
            }

            func ask(_ request: [UInt8], limit: Int, onFrame: (UnsafeRawBufferPointer) throws -> Void) throws {
                requests += 1
                switch try Request(decoding: request) {
                case let .file(h):
                    let raw = try source.get(.fileList, h)!
                    try fileListFrame(raw).withUnsafeBytes(onFrame)
                case let .chunks(_, start, _):
                    let item = list.items[Int(start)]
                    let raw = try source.get(.chunk, item.hash)!
                    try chunkFrame(raw).withUnsafeBytes(onFrame)
                default:
                    break
                }
            }
        }

        let dest = MemoryStore()
        let peer = OneChunkPeer(source: source, list: list)
        let got = try fetchFile(dest, file, chunking: fixed, from: peer, options: fixedIntake)
        XCTAssertEqual(got.count, 151)
        XCTAssertEqual(try readFile(dest, file), payload)
        XCTAssertEqual(peer.requests, 152)
    }

    func testBundleStoreHandlesManyTinyFilesAcrossBlocksAndParallelVerify() throws {
        let temp = try TempDir("bundle-many-tiny")
        for (alg, fileCount) in [
            (HashAlg.sha256, 1_200),
            (HashAlg.sha3_512, 400),
        ] {
            let source = MemoryStore()
            let builder = Builder(store: source, chunking: .fastCDCv1, hash: alg)
            var entries: [Entry] = []
            entries.reserveCapacity(fileCount)
            for i in 0..<fileCount {
                let tag = padded(i, 5)
                let content = bytes("tiny-file-\(alg.name)-\(tag)-payload")
                let target = try builder.file(bytes: content)
                try entries.append(Entry(name: "f\(tag).txt", target: target))
            }
            let top = try builder.folder(entries)
            let root = try builder.finish(top: top)

            let path = temp.join("many-\(alg.name).bundle")
            let sink = try createFileAt(path)
            try exportBundle(source, root, to: sink)
            sink.close()

            // File-backed BundleStore (positioned reads + sharded block cache).
            let bs = try BundleStore(path: path)
            defer { bs.close() }
            XCTAssertGreaterThanOrEqual(bs.entryCount, UInt64(1 + 1 + fileCount * 2))
            let summary = try verify(bs, root, options: VerifyOptions(workers: 0))
            XCTAssertEqual(summary.files, UInt64(fileCount))

            // Spot-check random reads, readInto, size, has, and missing keys.
            for idx in [0, 1, fileCount / 3, fileCount / 2, fileCount - 1] {
                let tag = padded(idx, 5)
                let name = "f\(tag).txt"
                let found = try XCTUnwrap(lookup(bs, root, path: name))
                let expected = bytes("tiny-file-\(alg.name)-\(tag)-payload")
                XCTAssertEqual(try readFile(bs, found.target), expected)
                let chunkHash = Hash.of(alg, expected)
                XCTAssertEqual(try bs.size(.chunk, chunkHash), UInt64(expected.count))
                var into = [UInt8](repeating: 0, count: expected.count)
                let readLen = try into.withUnsafeMutableBytes { dest in
                    try bs.readInto(.chunk, chunkHash, dest)
                }
                XCTAssertEqual(readLen, UInt64(expected.count))
                XCTAssertEqual(into, expected)
            }
            let missing = Hash.of(alg, bytes("definitely-not-in-bundle"))
            XCTAssertFalse(try bs.has(.chunk, missing))
            XCTAssertFalse(try bs.has(.fileList, missing))
            XCTAssertFalse(try bs.has(.folderList, missing))
            XCTAssertFalse(try bs.has(.record, missing))
            XCTAssertTrue(try bs.has(.record, root.hash))

            // In-memory BundleStore(bytes:) produces identical results.
            let raw = try fileBytes(path)
            let memStore = try BundleStore(bytes: raw)
            defer { memStore.close() }
            let memSummary = try verify(memStore, root, options: VerifyOptions(workers: 0))
            XCTAssertEqual(memSummary, summary)
        }
    }

    func testBundleStoreSkewedIndexBinaryFallback() throws {
        // Construct a synthetic valid SCIONIC\x02 bundle with 600 Chunk entries
        // whose digests are heavily skewed near 0x0000... (with one at 0xfe...)
        // so uniform interpolation probes miss and exercise binary fallback
        // across multiple 8 KiB index blocks.
        let mem = MemoryStore()
        let builder = Builder(store: mem, chunking: .fastCDCv1)
        let empty = try builder.file(bytes: [])
        let root = try builder.finish(top: empty)
        let recBytes = try XCTUnwrap(mem.get(.record, root.hash))

        var raw: [UInt8] = []
        raw.append(contentsOf: Scionic.bundleMagic)
        let recOff = UInt64(raw.count)
        let recLen = UInt32(recBytes.count)
        raw.append(contentsOf: u32be(recLen))
        raw.append(contentsOf: recBytes)

        let chunkCount: UInt32 = 600
        var entries: [(tag: UInt8, digest: [UInt8], offset: UInt64, frameLen: UInt32)] = []
        entries.reserveCapacity(1 + Int(chunkCount))
        entries.append((FrameTag.record, root.hash.bytes, recOff, recLen))

        for i in 0..<chunkCount {
            let off = UInt64(raw.count)
            let payload = u32be(i)
            let frameLen = UInt32(1 + payload.count)
            raw.append(contentsOf: u32be(frameLen))
            raw.append(FrameTag.chunk)
            raw.append(contentsOf: payload)

            var digest = [UInt8](repeating: 0, count: 32)
            if i == chunkCount - 1 {
                digest[0] = 0xfe
            }
            let odd = u32be(i * 2 + 1)
            digest.replaceSubrange(28..<32, with: odd)
            entries.append((FrameTag.chunk, digest, off, frameLen))
        }

        // End-of-frames sentinel + entryCount + sorted index + 28-byte trailer.
        raw.append(contentsOf: u32be(0))
        let entryCount = UInt64(entries.count)
        raw.append(contentsOf: u64be(entryCount))
        let indexOffset = UInt64(raw.count)
        for entry in entries {
            raw.append(entry.tag)
            raw.append(contentsOf: entry.digest)
            raw.append(contentsOf: u64be(entry.offset))
            raw.append(contentsOf: u32be(entry.frameLen))
        }
        raw.append(HashAlg.sha256.code)
        raw.append(contentsOf: [0, 0, 0])
        raw.append(contentsOf: u64be(entryCount))
        raw.append(contentsOf: u64be(indexOffset))
        raw.append(contentsOf: Scionic.bundleIndexMagic)

        let bs = try BundleStore(bytes: raw)
        defer { bs.close() }
        XCTAssertEqual(try bs.get(.record, root.hash), recBytes)
        for (i, entry) in entries.dropFirst().enumerated() {
            let h = try Hash(.sha256, bytes: entry.digest)
            let got = try XCTUnwrap(bs.get(.chunk, h))
            XCTAssertEqual(got, u32be(UInt32(i)))

            // Adjacent absent key (even number immediately before each odd key).
            var absent = entry.digest
            let v = (UInt32(i) * 2 + 1) - 1
            absent.replaceSubrange(28..<32, with: u32be(v))
            let hAbsent = try Hash(.sha256, bytes: absent)
            XCTAssertNil(try bs.get(.chunk, hAbsent))
        }
        // Key greater than all entries and key smaller than all entries.
        let hiMissing = try Hash(.sha256, bytes: [UInt8](repeating: 0xff, count: 32))
        XCTAssertNil(try bs.get(.chunk, hiMissing))
        XCTAssertNil(try bs.get(.record, hiMissing))
        let loMissing = try Hash(.sha256, bytes: [UInt8](repeating: 0x00, count: 32))
        XCTAssertNil(try bs.get(.chunk, loMissing))
    }

    func testBundleStoreAndIntakeDrainRejectOversizedListsAgainstRecordBudget() throws {
        // Direct boundary checks on maxFrameLen / validateFrameBounds.
        XCTAssertEqual(maxFrameLen(.sha256, FrameTag.fileList, listBytes: 64), 65)
        XCTAssertEqual(maxFrameLen(.sha256, FrameTag.folderList, listBytes: 64), 65)
        XCTAssertEqual(maxFrameLen(.sha256, FrameTag.folderList, listBytes: UInt64.max), UInt64.max)
        XCTAssertNoThrow(
            try validateFrameBounds(
                alg: .sha256, framesEnd: 1000, listBytes: 64,
                tag: FrameTag.folderList, frameOffset: 8, frameLen: 65
            )
        )
        assertFails(
            try validateFrameBounds(
                alg: .sha256, framesEnd: 1000, listBytes: 64,
                tag: FrameTag.folderList, frameOffset: 8, frameLen: 66
            ),
            "invalidData"
        )

        // 1. BundleStore refuses an indexed list frame longer than record.totals.listBytes + 1.
        let mem = MemoryStore()
        let builder = Builder(store: mem, chunking: .fastCDCv1)
        let emptyFile = try builder.file(bytes: [])
        let topFolder = try builder.folder([Entry(name: "a", target: emptyFile)])
        let root = try builder.finish(top: topFolder)
        let rec = try recordOf(mem, root)
        let recBytes = try XCTUnwrap(mem.get(.record, root.hash))
        let budget = rec.totals.listBytes
        XCTAssertGreaterThan(budget, 0)

        var raw: [UInt8] = []
        raw.append(contentsOf: Scionic.bundleMagic)
        let recOff = UInt64(raw.count)
        let recLen = UInt32(recBytes.count)
        raw.append(contentsOf: u32be(recLen))
        raw.append(contentsOf: recBytes)

        // Emit an oversized folderList frame (payload = budget + 10 bytes -> frameLen = budget + 11 > budget + 1).
        let bigOff = UInt64(raw.count)
        let bigPayload = [UInt8](repeating: 0, count: Int(budget) + 10)
        let bigFrameLen = UInt32(1 + bigPayload.count)
        raw.append(contentsOf: u32be(bigFrameLen))
        raw.append(FrameTag.folderList)
        raw.append(contentsOf: bigPayload)

        raw.append(contentsOf: u32be(0))
        let entryCount: UInt64 = 2
        raw.append(contentsOf: u64be(entryCount))
        let indexOffset = UInt64(raw.count)
        // Entry 0: record
        raw.append(FrameTag.record)
        raw.append(contentsOf: root.hash.bytes)
        raw.append(contentsOf: u64be(recOff))
        raw.append(contentsOf: u32be(recLen))
        // Entry 1: oversized folderList under topFolder.hash
        raw.append(FrameTag.folderList)
        raw.append(contentsOf: topFolder.hash.bytes)
        raw.append(contentsOf: u64be(bigOff))
        raw.append(contentsOf: u32be(bigFrameLen))
        // Trailer
        raw.append(HashAlg.sha256.code)
        raw.append(contentsOf: [0, 0, 0])
        raw.append(contentsOf: u64be(entryCount))
        raw.append(contentsOf: u64be(indexOffset))
        raw.append(contentsOf: Scionic.bundleIndexMagic)

        let bs = try BundleStore(bytes: raw)
        defer { bs.close() }
        assertFails(try bs.size(.folderList, topFolder.hash), "invalidData")
        assertFails(try bs.get(.folderList, topFolder.hash), "invalidData")
        assertFails(try verify(bs, root), "invalidData")

        // 2. Intake.drain() checks store.size before store.get and refuses an
        //    oversized stored folderList or fileList with totalsMismatch without
        //    reading/allocating or deleting it.
        final class OversizedListStore: Store, @unchecked Sendable {
            let inner: MemoryStore
            let targetKind: Stored
            let targetHash: Hash
            let reportedSize: UInt64
            let state = Shared((getCalled: false, removeCalled: false))

            init(inner: MemoryStore, targetKind: Stored, targetHash: Hash, reportedSize: UInt64) {
                self.inner = inner
                self.targetKind = targetKind
                self.targetHash = targetHash
                self.reportedSize = reportedSize
            }

            func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
                try inner.put(kind, hash, bytes)
            }

            func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
                if kind == targetKind && hash == targetHash {
                    state.with { $0.getCalled = true }
                    XCTFail("store.get must not be called for an oversized list")
                    return nil
                }
                return try inner.get(kind, hash)
            }

            func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
                if kind == targetKind && hash == targetHash {
                    return reportedSize
                }
                return try inner.size(kind, hash)
            }

            func remove(_ kind: Stored, _ hash: Hash) throws {
                if kind == targetKind && hash == targetHash {
                    state.with { $0.removeCalled = true }
                    XCTFail("store.remove must not be called for an oversized list")
                }
                try inner.remove(kind, hash)
            }
        }

        // Test both folderList and fileList oversizing in Intake.drain().
        let folderWrapper = OversizedListStore(
            inner: mem,
            targetKind: .folderList,
            targetHash: topFolder.hash,
            reportedSize: budget + 1
        )
        let folderErr = assertFails(
            try verify(folderWrapper, root, options: VerifyOptions(discardDamaged: true)),
            "totalsMismatch"
        )
        if case let .totalsMismatch(field, recorded, counted)? = folderErr {
            XCTAssertEqual(field, "list bytes")
            XCTAssertEqual(recorded, budget)
            XCTAssertEqual(counted, budget + 1)
        }
        let folderState = folderWrapper.state.with { $0 }
        XCTAssertFalse(folderState.getCalled)
        XCTAssertFalse(folderState.removeCalled)

        let fileWrapper = OversizedListStore(
            inner: mem,
            targetKind: .fileList,
            targetHash: emptyFile.hash,
            reportedSize: 1 << 40
        )
        let fileErr = assertFails(
            try Intake(store: fileWrapper, root: root),
            "totalsMismatch"
        )
        if case let .totalsMismatch(field, recorded, counted)? = fileErr {
            XCTAssertEqual(field, "list bytes")
            XCTAssertEqual(recorded, budget)
            XCTAssertEqual(counted, budget + (1 << 40))
        }
        let fileState = fileWrapper.state.with { $0 }
        XCTAssertFalse(fileState.getCalled)
        XCTAssertFalse(fileState.removeCalled)
    }
}
