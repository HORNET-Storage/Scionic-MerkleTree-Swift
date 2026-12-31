// Several threads build, take in and check what one thread builds, takes in and
// checks. And a build that fails, or whose store falls over, ends: it is told
// as it happened, nobody is left waiting, and no folder is left held open.

import Foundation
import XCTest
@testable import ScionicMerkleTree

/// A store that will not keep one chunk.
private final class Refusing: Store, @unchecked Sendable {
    let inner = MemoryStore()
    private let refused: Hash

    init(_ refused: Hash) {
        self.refused = refused
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        if kind == .chunk && hash == refused {
            throw ScionicError.invariant("this store will not keep that chunk")
        }
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }
}

/// A store that falls over whenever it is handed a chunk, but takes a while to.
private final class SlowToFall: Store, @unchecked Sendable {
    let inner = MemoryStore()

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        if kind == .chunk {
            Thread.sleep(forTimeInterval: 0.05)
            throw FellOver()
        }
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }
}

/// A store that will not keep one chunk the first time it is handed it.
private final class RefusingOnce: Store, @unchecked Sendable {
    let inner = MemoryStore()
    private let refused: Hash
    private let asked = Shared(false)

    init(_ refused: Hash) {
        self.refused = refused
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        if kind == .chunk && hash == refused && !asked.with({ asked in defer { asked = true }; return asked }) {
            throw ScionicError.invariant("this store will not keep that chunk yet")
        }
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }
}

/// A store that will not keep one file's list.
private final class RefusingList: Store, @unchecked Sendable {
    let inner = MemoryStore()
    private let refused: Hash

    init(_ refused: Hash) {
        self.refused = refused
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        if kind == .fileList && hash == refused {
            throw ScionicError.invariant("this store will not keep that list")
        }
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }
}

/// A tree of one file chunked by content, long enough that its chunks are taken
/// in by several threads at once, and the frames of its bundle.
private func longTree(_ seed: String) throws -> (store: MemoryStore, root: Root, frames: [[UInt8]]) {
    let store = MemoryStore()
    let builder = Builder(store: store, chunking: .fastCDCv1)
    let root = try builder.finish(top: builder.file(bytes: corpusBytes(seed, 12 << 20)))
    let bundle = MemorySink()
    try exportBundle(store, root, to: bundle)
    return (store, root, try framesOf(bundle.bytes[Scionic.bundleMagic.count...]))
}

/// The `SCIONIC\x02` header and framed prefix for `frames`, without an index or
/// trailer (matching what an `exportBundle` that aborts partway through writes).
private func bundlePrefix(_ frames: [[UInt8]]) -> [UInt8] {
    var bundle = Scionic.bundleMagic
    for frame in frames {
        bundle += u32be(UInt32(frame.count)) + frame
    }
    return bundle
}

/// A valid indexed `SCIONIC\x02` bundle built from `frames`. Duplicate frames
/// appear once in the sorted index (pointing to their first occurrence), and
/// forged/unparseable frames still get a well-formed index entry so `importBundle`
/// reaches frame verification cleanly.
private func bundleOf(_ frames: [[UInt8]]) -> [UInt8] {
    var bundle = Scionic.bundleMagic
    let alg: HashAlg = frames.first.flatMap { try? Record(decoding: $0).alg } ?? .sha256
    struct Key: Hashable, Comparable {
        let tag: UInt8
        let hash: Hash
        static func < (a: Key, b: Key) -> Bool {
            if a.tag != b.tag { return a.tag < b.tag }
            return a.hash < b.hash
        }
    }
    var seen: [Key: (offset: UInt64, len: UInt32)] = [:]
    for frame in frames {
        let offset = UInt64(bundle.count)
        let len = UInt32(frame.count)
        bundle += u32be(len) + frame
        let tag = frame.first ?? 0
        let hash: Hash
        switch tag {
        case FrameTag.record:
            hash = Hash.of(alg, frame)
        case FrameTag.fileList:
            hash = (try? FileList(decoding: Array(frame.dropFirst()), alg: alg).hash) ?? Hash.of(alg, frame.dropFirst())
        case FrameTag.folderList:
            hash = (try? FolderList(decoding: Array(frame.dropFirst()), alg: alg).hash) ?? Hash.of(alg, frame.dropFirst())
        case FrameTag.chunk:
            hash = Hash.of(alg, frame.dropFirst())
        default:
            hash = Hash.of(alg, frame)
        }
        let key = Key(tag: tag, hash: hash)
        if seen[key] == nil {
            seen[key] = (offset, len)
        }
    }
    let framesEnd = UInt64(bundle.count)
    let entryCount = UInt64(seen.count)
    bundle += u32be(0)
    bundle += u64be(entryCount)
    let indexOffset = framesEnd + 12
    for key in seen.keys.sorted() {
        let (offset, len) = seen[key]!
        bundle.append(key.tag)
        bundle += key.hash.bytes
        bundle += u64be(offset)
        bundle += u32be(len)
    }
    bundle.append(alg.code)
    bundle += [0, 0, 0]
    bundle += u64be(entryCount)
    bundle += u64be(indexOffset)
    bundle += Scionic.bundleIndexMagic
    return bundle
}

/// Where the chunks' frames are among these frames.
private func chunkPlaces(_ frames: [[UInt8]]) -> [Int] {
    frames.indices.filter { frames[$0].first == FrameTag.chunk }
}

/// A store that holds what `source` holds, with the chunk `hash` damaged: its
/// first byte changed.
private func damagedCopy(_ source: MemoryStore, _ hash: Hash) throws -> MemoryStore {
    let store = MemoryStore()
    for kind in Stored.allCases {
        for held in source.hashes(kind) {
            var bytes = try XCTUnwrap(source.get(kind, held))
            if kind == .chunk && held == hash {
                bytes[0] ^= 1
            }
            try store.put(kind, held, bytes)
        }
    }
    return store
}

/// Bytes that look random, made quickly: a long file for a test.
private func longBytes(_ seed: UInt64, _ length: Int) -> [UInt8] {
    var state = seed | 1
    var out: [UInt8] = []
    out.reserveCapacity(length + 8)
    while out.count < length {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        withUnsafeBytes(of: state.littleEndian) { out.append(contentsOf: $0) }
    }
    out.removeLast(out.count - length)
    return out
}

/// A store that takes a while to look for a thing, as one on disk does, and
/// cannot tell whether it holds the things it is told of.
private final class Slow: Store, @unchecked Sendable {
    let inner: MemoryStore
    private let unsure: [Hash: String]

    init(_ inner: MemoryStore, unsure: [Hash: String] = [:]) {
        self.inner = inner
        self.unsure = unsure
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }

    func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
        let started = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - started < 20_000 {}
        if let detail = unsure[hash] {
            throw ScionicError.invariant(detail)
        }
        return try inner.size(kind, hash)
    }
}

/// A tree of one file of a thousand short chunks, enough that whether a store
/// holds each is asked on several threads at once, and its chunks.
private func manyChunks(_ seed: UInt64) throws -> (store: MemoryStore, root: Root, chunks: [[UInt8]]) {
    let data = longBytes(seed, 16 * 1000)
    let store = MemoryStore()
    let builder = Builder(store: store, chunking: smallChunks())
    let root = try builder.finish(top: builder.file(bytes: data))
    let chunks = stride(from: 0, to: data.count, by: 16).map { Array(data[$0..<min($0 + 16, data.count)]) }
    return (store, root, chunks)
}

/// A store that holds what `source` holds, but for its chunks.
private func listsOf(_ source: MemoryStore) throws -> MemoryStore {
    let store = MemoryStore()
    for kind in Stored.allCases where kind != .chunk {
        for hash in source.hashes(kind) {
            try store.put(kind, hash, try XCTUnwrap(source.get(kind, hash)))
        }
    }
    return store
}

/// A store that notes every thread that asks it anything.
private final class Watched: Store, @unchecked Sendable {
    let inner = MemoryStore()
    private let seen = Shared<Set<ObjectIdentifier>>([])

    var threads: Set<ObjectIdentifier> {
        seen.with { $0 }
    }

    private func note() {
        let thread = ObjectIdentifier(Thread.current)
        seen.with { _ = $0.insert(thread) }
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        note()
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        note()
        return try inner.get(kind, hash)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        note()
        try inner.remove(kind, hash)
    }

    func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
        note()
        return try inner.size(kind, hash)
    }
}

struct DiskWentAway: Error {}

/// A source that gives at most `step` bytes at a time, and fails once it has
/// given `failsAt`.
private final class Stutter: ByteSource {
    private let data: [UInt8]
    private var at = 0
    private let step: Int
    private let failsAt: Int

    init(_ data: [UInt8], step: Int, failsAt: Int = .max) {
        self.data = data
        self.step = step
        self.failsAt = failsAt
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if at >= failsAt {
            throw DiskWentAway()
        }
        let count = min(buffer.count, step, data.count - at)
        data.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[at..<(at + count)])) }
        at += count
        return count
    }
}

/// The hashes of everything a store holds, by kind.
private func held(_ store: MemoryStore) -> [[Hash]] {
    Stored.allCases.map { store.hashes($0) }
}

/// A tree of one file of many short chunks, and the frames of its bundle. Its
/// chunks are taken in in several batches, each while the next comes.
private func manyChunksTree() throws -> (store: MemoryStore, root: Root, frames: [[UInt8]]) {
    // 4,100 chunks of 64 bytes: four batches of 1,024, and a few more.
    let store = MemoryStore()
    let builder = Builder(store: store, chunking: try Chunking.fixed(64))
    let root = try builder.finish(top: builder.file(bytes: longBytes(13, 64 * 4100)))
    let bundle = MemorySink()
    try exportBundle(store, root, to: bundle)
    return (store, root, try framesOf(bundle.bytes[Scionic.bundleMagic.count...]))
}

/// Changes the last byte of a chunk's frame: no list names what it is then.
private func damage(_ frame: inout [UInt8]) {
    frame[frame.count - 1] ^= 1
}

/// A peer that answers from `store`, with the chunk `bad` damaged, and with a
/// frame longer than was asked for after the chunk that starts the request for
/// chunks from `overlongAt` on, when that is given.
private func badPeer(_ store: MemoryStore, bad: Hash?, overlongAt: UInt64? = nil) -> TestPeer {
    TestPeer(store) { request, honest in
        var answer = honest
        for index in answer.indices where answer[index].first == FrameTag.chunk && Hash.sha256(answer[index].dropFirst()) == bad {
            damage(&answer[index])
        }
        if case let .chunks(_, start, _)? = try? Request(decoding: request), start == overlongAt {
            answer.insert([UInt8](repeating: FrameTag.chunk, count: 4096), at: 1)
        }
        return answer
    }
}

/// The frames of a responder's answer to a request for chunks.
private func chunksAnswer(_ responder: Responder, _ file: Hash, _ start: UInt64) throws -> [[UInt8]] {
    var frames: [[UInt8]] = []
    try responder.answer(Request.chunks(file: file, start: start, count: 256).encode()) { frames.append(Array($0)) }
    return frames
}

/// A store that holds what `source` holds.
private func copyOf(_ source: MemoryStore) throws -> MemoryStore {
    let store = MemoryStore()
    for kind in Stored.allCases {
        for held in source.hashes(kind) {
            try store.put(kind, held, try XCTUnwrap(source.get(kind, held)))
        }
    }
    return store
}

/// A store that reads things into the caller's memory itself, as a store on
/// disk does. It can hand out one chunk damaged, say it lacks one that it
/// holds, or say it read one into the caller's memory and write nothing there.
private final class ReadingInto: Store, @unchecked Sendable {
    let inner: MemoryStore
    private let damaged: Hash?
    private let lost: Hash?
    private let unwritten: Hash?
    let reads = Shared(0)

    init(_ inner: MemoryStore, damaged: Hash? = nil, lost: Hash? = nil, unwritten: Hash? = nil) {
        self.inner = inner
        self.damaged = damaged
        self.lost = lost
        self.unwritten = unwritten
    }

    func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        try inner.put(kind, hash, bytes)
    }

    func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try inner.get(kind, hash)
    }

    func readInto(_ kind: Stored, _ hash: Hash, _ into: UnsafeMutableRawBufferPointer) throws -> UInt64? {
        reads.with { $0 += 1 }
        if hash == lost {
            return nil
        }
        guard let bytes = try inner.get(kind, hash) else {
            return nil
        }
        if bytes.count == into.count && hash != unwritten {
            bytes.withUnsafeBytes { into.copyMemory(from: $0) }
            if hash == damaged {
                into[0] ^= 1
            }
        }
        return UInt64(bytes.count)
    }

    func remove(_ kind: Stored, _ hash: Hash) throws {
        try inner.remove(kind, hash)
    }
}

final class ThreadsTests: XCTestCase {
    func testOneFileIsTheSameWhateverNumberOfThreadsKeepItsChunks() throws {
        // 6,250 chunks of 16 bytes: more than a builder hands on at a time.
        let data = corpusBytes("threads-one-file", 100_000)
        var roots: [Root] = []
        var stores: [[String]] = []
        for threads in [1, 2, 8, 0] {
            let store = MemoryStore()
            let builder = Builder(store: store, chunking: smallChunks(), threads: threads)
            let streamed = try builder.file(from: BytesSource(data, awkward: true))
            let inPlace = try builder.file(bytes: data)
            XCTAssertEqual(streamed, inPlace, "\(threads) threads")
            roots.append(try builder.finish(top: streamed))
            stores.append(try contents(store))
        }
        XCTAssertEqual(Set(roots).count, 1)
        XCTAssertTrue(stores.allSatisfy { $0 == stores[0] })
    }

    func testAFileChunkedByContentIsTheSameWithHelp() throws {
        let data = corpusBytes("threads-by-content", 9 << 20)
        var roots: [Root] = []
        for threads in [1, 4] {
            let store = MemoryStore()
            let builder = Builder(store: store, chunking: .fastCDCv1, threads: threads)
            let streamed = try builder.file(from: BytesSource(data))
            XCTAssertEqual(streamed, try builder.file(bytes: data))
            XCTAssertGreaterThan(store.count(.chunk), 2, "several chunks")
            let root = try builder.finish(top: streamed)
            for workers in [1, 4] {
                _ = try verify(store, root, options: VerifyOptions(rechunk: true, workers: workers))
            }
            roots.append(root)
        }
        XCTAssertEqual(roots[0], roots[1])
    }

    func testAFolderIsTheSameWhenThreadsOutnumberItsFiles() throws {
        let temp = try TempDir("threads-folder")
        let folder = try sampleFolder(temp.path, "tree")
        var roots: [Root] = []
        var stores: [[String]] = []
        for workers in [1, 2, 64] {
            let store = MemoryStore()
            var options = smallOptions()
            options.workers = workers
            let root = try build(store, path: folder, options: options)
            _ = try verifyFixed(store, root, workers: workers)
            roots.append(root)
            stores.append(try contents(store))
        }
        XCTAssertEqual(Set(roots).count, 1)
        XCTAssertTrue(stores.allSatisfy { $0 == stores[0] })
    }

    func testAChunkThatCannotBeKeptStopsTheFileWhoeverWasKeepingIt() throws {
        let data = corpusBytes("threads-refused", 100_000)
        let refused = try ChunkRef.of(.sha256, Array(data[64_000..<64_016])).hash
        for threads in [1, 8] {
            let store = Refusing(refused)
            let builder = Builder(store: store, chunking: smallChunks(), threads: threads)
            assertFails(try builder.file(from: BytesSource(data)), "invariant", "\(threads) threads, from a stream")
            assertFails(try builder.file(bytes: data), "invariant", "\(threads) threads, from memory")
            // A file whose chunks are not all kept has no list.
            XCTAssertEqual(store.inner.count(.fileList), 0)
        }
    }

    func testTheFailureThatIsToldIsTheOneThatHappened() throws {
        // A folder of many files, one of which holds a chunk the store refuses.
        // The threads that stop because of it have nothing of their own to tell.
        let temp = try TempDir("threads-failure")
        let folder = temp.join("tree")
        for number in 0..<64 {
            try writeFile(folder + "/file-\(padded(number, 2))", corpusBytes("failure-\(number)", 64))
        }
        let refused = try ChunkRef.of(.sha256, Array(corpusBytes("failure-40", 64).prefix(16))).hash
        for workers in [1, 2, 8] {
            var options = smallOptions()
            options.workers = workers
            let error = assertFails(try build(Refusing(refused), path: folder, options: options), "invariant", "\(workers) workers")
            if case let .invariant(detail)? = error {
                XCTAssertEqual(detail, "this store will not keep that chunk")
            }
            XCTAssertNoThrow(try movable(folder), "\(workers) workers: the folder is still held after the build failed")
        }
    }

    func testAStoreThatFallsOverDoesNotLeaveABuildWaiting() throws {
        // More files than the threads take at once: if every thread that chunks
        // is gone, the one that reads the folder must not wait for them.
        let temp = try TempDir("threads-falling")
        let folder = temp.join("tree")
        for number in 0..<400 {
            try writeFile(folder + "/dir-\(number % 40)/file-\(padded(number, 3))", corpusBytes("falling-\(number)", 16))
        }
        for workers in [1, 2, 8] {
            var options = smallOptions()
            options.workers = workers
            let what = "a build with \(workers) workers"
            // The build ends, and it ends as the store did: by falling over.
            assertFell(endsWithin(what) { [options] in try build(FallingOnPut(), path: folder, options: options) }, what)
            // And it has let go of every folder it held.
            XCTAssertNoThrow(try movable(folder), "\(what): the folder is still held after the build fell over")
        }
    }

    func testAStoreThatFallsOverDoesNotLeaveAFileOrACheckWaiting() throws {
        let data = corpusBytes("threads-falling-file", 100_000)
        for threads in [1, 2, 8] {
            let what = "a file with \(threads) threads"
            assertFell(endsWithin(what) { try Builder(store: FallingOnPut(), chunking: smallChunks(), threads: threads).file(from: BytesSource(data)) }, what)
            assertFell(endsWithin(what) { try Builder(store: FallingOnPut(), chunking: smallChunks(), threads: threads).file(bytes: data) }, what)
        }
        // A check of a held tree, whose store falls over when a chunk is asked for.
        let store = MemoryStore()
        let builder = Builder(store: store, chunking: smallChunks())
        let root = try builder.finish(top: builder.file(bytes: data))
        for workers in [1, 2, 8] {
            let what = "a check with \(workers) workers"
            assertFell(endsWithin(what) { try verifyFixed(FallingOnGet(store), root, workers: workers) }, what)
        }
    }

    func testABuildThatFailsWithFoldersStillWaitingEndsCleanly() throws {
        // The thread that reads the folder runs ahead of the threads that chunk,
        // by up to 16 folders. Here the store is slow to fall over, so that the
        // walk is that far ahead when the build fails, and the folders that wait
        // are let go of at once. A build that lost count of them there ended
        // the whole program, on Linux and on Apple's systems.
        let temp = try TempDir("threads-slow-falling")
        let folder = temp.join("tree")
        for number in 0..<400 {
            try writeFile(folder + "/dir-\(number % 40)/file-\(padded(number, 3))", corpusBytes("slow-falling-\(number)", 16))
        }
        for workers in [2, 8] {
            var options = smallOptions()
            options.workers = workers
            let what = "a build with \(workers) workers"
            assertFell(endsWithin(what) { [options] in try build(SlowToFall(), path: folder, options: options) }, what)
            XCTAssertNoThrow(try movable(folder), "\(what): the folder is still held after the build fell over")
        }
    }

    func testChunksTakenInBySeveralThreadsAreTakenInAsByOne() throws {
        let (source, root, frames) = try longTree("threads-intake")
        let places = chunkPlaces(frames)
        XCTAssertGreaterThan(places.count, 3, "several chunks")
        let imported = MemoryStore()
        try importBundle(imported, root, from: BytesSource(bundleOf(frames)))
        XCTAssertEqual(try contents(imported), try contents(source))
        let fetched = MemoryStore()
        try fetch(fetched, root, from: TestPeer(source))
        XCTAssertEqual(try contents(fetched), try contents(source))

        // A chunk that comes twice in a row is kept once.
        var twice = frames
        twice.insert(frames[places[1]], at: places[1] + 1)
        let store = MemoryStore()
        try importBundle(store, root, from: BytesSource(bundleOf(twice)))
        XCTAssertEqual(try contents(store), try contents(source))
    }

    func testWhatAStoreHoldsOfALongListIsFoundAsOneThreadFindsIt() throws {
        let (source, root, chunks) = try manyChunks(11)
        // The store holds the record, the list and two chunks in three, and one
        // of those it holds cut short: damaged.
        let store = Slow(try listsOf(source))
        var lacking = 0
        for (number, chunk) in chunks.enumerated() {
            if number % 3 == 0 {
                lacking += 1
            } else if number == 500 {
                try store.inner.put(.chunk, Hash.sha256(chunk), Array(chunk.dropFirst()))
            } else {
                try store.inner.put(.chunk, Hash.sha256(chunk), chunk)
            }
        }
        let intake = try intakeFixed(store: store, root: root)
        XCTAssertEqual(intake.outstanding, lacking + 1)
        // What it wants is what it lacks: once that is fetched, the tree is whole.
        try fetchFixed(store, root, from: TestPeer(source))
        XCTAssertEqual(try contents(store.inner), try contents(source))
    }

    func testTheFailureToldOfALongListIsThatOfItsFirstChunkThatFails() throws {
        let (source, root, chunks) = try manyChunks(13)
        let store = Slow(try listsOf(source), unsure: [
            Hash.sha256(chunks[900]): "the second chunk it cannot tell of",
            Hash.sha256(chunks[100]): "the first chunk it cannot tell of",
        ])
        if case let .invariant(detail)? = assertFails(try intakeFixed(store: store, root: root), "invariant") {
            XCTAssertEqual(detail, "the first chunk it cannot tell of")
        }
    }

    func testABuildAndACheckAskedForOneThreadUseOneThread() throws {
        // A long list, whose chunks would be looked for on several threads.
        let store = Watched()
        let builder = Builder(store: store, chunking: smallChunks(), threads: 1)
        let root = try builder.finish(top: builder.file(bytes: longBytes(19, 16 * 1000)))
        _ = try verifyFixed(store, root, workers: 1)
        XCTAssertEqual(store.threads, [ObjectIdentifier(Thread.current)])
    }

    func testAChunkRefusedAmongOthersIsWhatIsToldAndNothingFalseIsKept() throws {
        let (source, root, frames) = try longTree("threads-forged")
        let places = chunkPlaces(frames)
        // The third chunk's last byte is changed: no list names what it is now.
        // The last chunk, taken in with it, holds nothing, which is refused too,
        // and for another reason: the first one is what is told.
        var forged = frames
        forged[places[2]][forged[places[2]].count - 1] ^= 1
        forged[places[places.count - 1]] = [FrameTag.chunk]
        let store = MemoryStore()
        assertFails(try importBundle(store, root, from: BytesSource(bundleOf(forged))), "notWanted")
        // What was kept is the tree's, and so are the chunks that came before.
        for kind in Stored.allCases {
            for hash in store.hashes(kind) {
                XCTAssertEqual(try store.get(kind, hash), try source.get(kind, hash), "\(kind) \(hash)")
            }
        }
        for place in places[..<2] {
            XCTAssertTrue(try store.has(.chunk, Hash.sha256(frames[place].dropFirst())))
        }
        // The tree is made whole from what is held.
        try importBundle(store, root, from: BytesSource(bundleOf(frames)))
        XCTAssertEqual(try contents(store), try contents(source))
    }

    func testABadChunkIsToldBeforeAListThatComesAfterIt() throws {
        // A folder of two files, whose bundle holds the first file's chunks and
        // then the second file's list, which this store will not keep. A chunk
        // before that list is forged, and it is what is told: the chunks that
        // are held are taken in before any frame that comes after them.
        let source = MemoryStore()
        let builder = Builder(store: source, chunking: .fastCDCv1)
        let first = try builder.file(bytes: corpusBytes("threads-order-first", 6 << 20))
        let second = try builder.file(bytes: corpusBytes("threads-order-second", 1 << 20))
        let top = try builder.folder([Entry(name: "first", target: first), Entry(name: "second", target: second)])
        let root = try builder.finish(top: top)
        let bundle = MemorySink()
        try exportBundle(source, root, to: bundle)
        var frames = try framesOf(bundle.bytes[Scionic.bundleMagic.count...])
        let list = try XCTUnwrap(frames.lastIndex { $0.first == FrameTag.fileList })
        let forged = try XCTUnwrap(chunkPlaces(frames).first)
        XCTAssertLessThan(forged, list)
        frames[forged][frames[forged].count - 1] ^= 1
        assertFails(try importBundle(RefusingList(second.hash), root, from: BytesSource(bundleOf(frames))), "notWanted")
    }

    func testAChunkThatAStoreCannotKeepIsWantedStill() throws {
        let (source, root, frames) = try longTree("threads-refused-once")
        let places = chunkPlaces(frames)
        let refused = Hash.sha256(frames[places[1]].dropFirst())
        func notYet<T>(_ body: @autoclosure () throws -> T, _ what: String) {
            if case let .invariant(detail)? = assertFails(try body(), "invariant", what) {
                XCTAssertEqual(detail, "this store will not keep that chunk yet", what)
            }
        }

        // One frame at a time: the chunk is refused, and taken when it comes
        // again.
        var store = RefusingOnce(refused)
        let intake = try Intake(store: store, root: root)
        for frame in frames[..<places[1]] {
            try intake.accept(frame)
        }
        notYet(try intake.accept(frames[places[1]]), "one at a time")
        XCTAssertTrue(try intake.accept(frames[places[1]]).kept)
        for frame in frames[(places[1] + 1)...] {
            try intake.accept(frame)
        }
        _ = try intake.finish()
        XCTAssertEqual(try contents(store.inner), try contents(source))

        // Many at once, from a bundle and from a peer: the tree is made whole
        // from what is held.
        store = RefusingOnce(refused)
        notYet(try importBundle(store, root, from: BytesSource(bundleOf(frames))), "from a bundle")
        XCTAssertFalse(try store.inner.has(.chunk, refused))
        try importBundle(store, root, from: BytesSource(bundleOf(frames)))
        XCTAssertEqual(try contents(store.inner), try contents(source))
        store = RefusingOnce(refused)
        notYet(try fetch(store, root, from: TestPeer(source)), "from a peer")
        try fetch(store, root, from: TestPeer(source))
        XCTAssertEqual(try contents(store.inner), try contents(source))
    }

    func testAStoreThatFallsOverWhileChunksAreTakenInBringsTheFallToTheCaller() throws {
        let (source, root, frames) = try longTree("threads-falling-intake")
        let bundle = bundleOf(frames)
        assertFell(endsWithin("an import") { try importBundle(FallingOnPut(), root, from: BytesSource(bundle)) }, "an import")
        assertFell(endsWithin("a fetch") { try fetch(FallingOnPut(), root, from: TestPeer(source)) }, "a fetch")
    }

    func testABundleEndsAtTheFirstChunkThatIsDamagedOrMissing() throws {
        let (source, root, frames) = try longTree("threads-export")
        let places = chunkPlaces(frames)
        // A bundle holds a file's chunks in the order of the file's list.
        let items = try fileOf(source, recordOf(source, root).top).items
        XCTAssertEqual(places.map { Hash.sha256(frames[$0].dropFirst()) }, items.map(\.hash))
        // The chunks are read and checked ahead, several at once, and written in
        // order: what comes out is the bundle up to the bad chunk.
        for bad in [places[0], places[2], places[places.count - 1]] {
            let hash = Hash.sha256(frames[bad].dropFirst())
            let before = bundlePrefix(Array(frames[..<bad]))

            let damaged = try damagedCopy(source, hash)
            var out = MemorySink()
            assertFails(try exportBundle(damaged, root, to: out), "corrupt", "damaged chunk at frame \(bad)")
            XCTAssertTrue(out.bytes == before, "damaged chunk at frame \(bad)")

            try damaged.remove(.chunk, hash)
            out = MemorySink()
            assertFails(try exportBundle(damaged, root, to: out), "missing", "missing chunk at frame \(bad)")
            XCTAssertTrue(out.bytes == before, "missing chunk at frame \(bad)")
        }
    }

    func testALongFileThatIsReadIsTheFileHeldInMemory() throws {
        // Longer than a window of a builder that works alone, and than the two
        // windows of one that has help.
        let data = longBytes(7, 72 << 20)
        for chunking in [Chunking.fastCDCv1, try Chunking.fixed(3 << 20)] {
            var first: (target: Target, held: [[Hash]])?
            for threads in [1, 3] {
                let store = MemoryStore()
                let builder = Builder(store: store, chunking: chunking, threads: threads)
                let inMemory = try builder.file(bytes: data)
                // Reads that end anywhere, and a window filled in many reads.
                for step in [(1 << 20) + 17, 5_000_011] {
                    let read = try builder.file(from: Stutter(data, step: step))
                    XCTAssertEqual(read, inMemory, "\(chunking), \(threads) threads, step \(step)")
                }
                if let first {
                    XCTAssertEqual(inMemory, first.target, "\(chunking), \(threads) threads")
                    XCTAssertEqual(held(store), first.held, "\(chunking), \(threads) threads")
                } else {
                    first = (inMemory, held(store))
                }
            }
        }
    }

    func testALongFileThatCannotBeReadOrKeptWholeHasNoList() throws {
        let data = longBytes(11, 48 << 20)
        let refused = try ChunkRef.of(.sha256, Array(Chunking.fastCDCv1.cut(data)[2])).hash
        for threads in [1, 3] {
            // The reader fails in the second window, while the first is kept.
            let store = MemoryStore()
            let builder = Builder(store: store, chunking: .fastCDCv1, threads: threads)
            assertFails(try builder.file(from: Stutter(data, step: 1 << 20, failsAt: 40 << 20)), "stream", "\(threads) threads")
            XCTAssertEqual(store.count(.fileList), 0)

            // The store will not keep a chunk of the first window.
            let refusing = Refusing(refused)
            let refusingBuilder = Builder(store: refusing, chunking: .fastCDCv1, threads: threads)
            assertFails(try refusingBuilder.file(from: Stutter(data, step: 1 << 20)), "invariant", "\(threads) threads")
            XCTAssertEqual(refusing.inner.count(.fileList), 0)
        }
    }

    func testALongFileIsReadBackWholeAndStopsAtADamagedChunk() throws {
        let data = corpusBytes("threads-read", 12 << 20)
        let source = MemoryStore()
        let builder = Builder(store: source, chunking: .fastCDCv1)
        let root = try builder.finish(top: builder.file(bytes: data))
        let file = try recordOf(source, root).top
        XCTAssertTrue(try readFile(source, file) == data)
        // A stretch over several chunks.
        let (offset, length) = (1_000_003, 7 << 20)
        let stretch = MemorySink()
        try readRange(source, file, offset: UInt64(offset), length: UInt64(length), to: stretch)
        XCTAssertTrue(stretch.bytes[...] == data[offset..<(offset + length)])

        // Read and checked ahead, written in order: the bytes before the
        // damaged chunk come out, and nothing from it on.
        let items = try fileOf(source, file).items
        XCTAssertGreaterThan(items.count, 3, "several chunks")
        let out = MemorySink()
        assertFails(try readFile(damagedCopy(source, items[2].hash), file, to: out), "corrupt")
        let before = Int(items[0].length) + Int(items[1].length)
        XCTAssertTrue(out.bytes[...] == data[..<before])
    }

    func testChunksTakenInWhileMoreComeAreTakenInAsByOne() throws {
        let (source, root, frames) = try manyChunksTree()
        XCTAssertGreaterThan(chunkPlaces(frames).count, 4 * 1024, "several batches")
        let imported = MemoryStore()
        try importBundleFixed(imported, root, from: BytesSource(bundleOf(frames)))
        XCTAssertEqual(try contents(imported), try contents(source))
        let fetched = MemoryStore()
        try fetchFixed(fetched, root, from: TestPeer(source))
        XCTAssertEqual(try contents(fetched), try contents(source))
    }

    func testABadChunkTakenInWhileMoreComeIsWhatIsTold() throws {
        let (source, root, frames) = try manyChunksTree()
        let places = chunkPlaces(frames)
        // In the first batch, which is taken in while the second comes; in the
        // second; and the last chunk, in the last batch.
        for bad in [100, 2_000, places.count - 1] {
            let hash = Hash.sha256(frames[places[bad]].dropFirst())
            var forged = frames
            damage(&forged[places[bad]])
            let imported = MemoryStore()
            assertFails(try importBundleFixed(imported, root, from: BytesSource(bundleOf(forged))), "notWanted", "chunk \(bad)")
            let fetched = MemoryStore()
            assertFails(try fetchFixed(fetched, root, from: badPeer(source, bad: hash)), "notWanted", "chunk \(bad)")
            for store in [imported, fetched] {
                // What was kept is the tree's, and so are the chunks before the
                // bad one.
                for kind in Stored.allCases {
                    for kept in store.hashes(kind) {
                        XCTAssertEqual(try store.get(kind, kept), try source.get(kind, kept), "chunk \(bad)")
                    }
                }
                for place in places[..<bad] {
                    XCTAssertTrue(try store.has(.chunk, Hash.sha256(frames[place].dropFirst())), "chunk \(bad)")
                }
                XCTAssertFalse(try store.has(.chunk, hash), "chunk \(bad)")
            }
        }
    }

    func testAFailureAfterABadChunkThatIsBeingTakenInIsNotWhatIsTold() throws {
        let (source, root, frames) = try manyChunksTree()
        let places = chunkPlaces(frames)
        // Chunk 100 is in the first batch, which is taken in while the second
        // comes, and the failure comes in the second, at chunk 1,500.
        let bad = Hash.sha256(frames[places[100]].dropFirst())
        var forged = frames
        damage(&forged[places[100]])
        let failsAt = bundlePrefix(Array(frames[..<places[1_500]])).count
        for (sent, damaged) in [(forged, true), (frames, false)] {
            let stream = Stutter(bundleOf(sent), step: 1_000, failsAt: failsAt)
            assertFails(try importBundleFixed(MemoryStore(), root, from: stream), damaged ? "notWanted" : "stream", "damaged \(damaged)")
        }
        // A peer that sends a frame longer than was asked for in the answer for
        // chunks 1,472 to 1,535.
        for (damaged, hash) in [(true, bad as Hash?), (false, nil)] {
            let peer = badPeer(source, bad: hash, overlongAt: 1_472)
            assertFails(try fetchFixed(MemoryStore(), root, from: peer), damaged ? "notWanted" : "limitExceeded", "damaged \(damaged)")
        }
    }

    func testAStoreThatFallsOverWhileMoreChunksComeDoesNotLeaveAFetchWaiting() throws {
        let (source, root, frames) = try manyChunksTree()
        let bundle = bundleOf(frames)
        assertFell(endsWithin("an import") { try importBundleFixed(FallingOnPut(), root, from: BytesSource(bundle)) }, "an import")
        assertFell(endsWithin("a fetch") { try fetchFixed(FallingOnPut(), root, from: TestPeer(source)) }, "a fetch")
    }

    func testAResponderThatReadsChunksAheadAnswersAsOneThatDoesNot() throws {
        let (source, root, frames) = try longTree("threads-responder")
        let chunks = chunkPlaces(frames).map { frames[$0] }
        XCTAssertGreaterThan(chunks.count, 3, "several chunks")
        let file = try recordOf(source, root).top.hash
        let notHeld = refusedFrame(.notHeld)
        // The third chunk is not held: the answer is the two before it and a
        // refusal, and nothing after.
        let third = Hash.sha256(chunks[2].dropFirst())
        let missing = try damagedCopy(source, third)
        try missing.remove(.chunk, third)
        // The third chunk is held with another length than its list gives: it
        // cannot be the chunk, and the answer is the same.
        let shortened = try damagedCopy(source, third)
        try shortened.remove(.chunk, third)
        try shortened.put(.chunk, third, Array(chunks[2].dropFirst().dropLast()))
        let cutShort = Array(chunks[..<2]) + [notHeld]
        for threads in [1, 2, 0] {
            let responder = Responder(source, threads: threads)
            XCTAssertTrue(try chunksAnswer(responder, file, 0) == chunks, "\(threads) threads")
            XCTAssertTrue(try chunksAnswer(responder, file, 1) == Array(chunks[1...]), "\(threads) threads")
            let lacking = Responder(missing, threads: threads)
            XCTAssertTrue(try chunksAnswer(lacking, file, 0) == cutShort, "\(threads) threads")
            XCTAssertTrue(try chunksAnswer(lacking, file, 2) == [notHeld], "\(threads) threads")
            let short = Responder(shortened, threads: threads)
            XCTAssertTrue(try chunksAnswer(short, file, 0) == cutShort, "\(threads) threads")
        }
        // Several threads asking one responder at once are each answered whole.
        let responder = Responder(source)
        let wrong = Shared(0)
        DispatchQueue.concurrentPerform(iterations: 4) { start in
            for _ in 0..<3 where (try? chunksAnswer(responder, file, UInt64(start))) != Array(chunks[start...]) {
                wrong.with { $0 += 1 }
            }
        }
        XCTAssertEqual(wrong.with { $0 }, 0, "answers that were not whole")
    }

    func testChunkFramesTakeNoMoreMemoryThanOneBatchNeeds() throws {
        // In each batch a long frame comes after short ones, at another place
        // each time. Memory that each place kept for the longest frame it held
        // would come to all of them: 128 MiB.
        let intake = try Intake(store: MemoryStore(), root: Root.of(alg: .sha256, record: bytes("no such tree")))
        let long = [UInt8](repeating: FrameTag.chunk, count: (1 << 20) + 1)
        let short: [UInt8] = [FrameTag.chunk, 1]
        let places = 128
        // Room for a batch and the frame that ends it, and what the system adds
        // to it, which an array counts as room too. Linux and Windows add a
        // little. macOS hands over a block it has free when that block is less
        // than twice as large as what is asked for (libmalloc: "limit
        // fragmentation to 50%"), and gave 30.5 MiB for these 24 MiB.
        #if canImport(Darwin)
        let most = 2 * ChunkFrames.room + (64 << 10)
        #else
        let most = ChunkFrames.room + (64 << 10)
        #endif
        XCTAssertGreaterThan(places << 20, most)
        // Held as a fetch holds them.
        let held = ChunkFrames()
        var first = 0
        for place in 0..<places {
            for _ in 0..<place {
                short.withUnsafeBytes { held.holdCopy($0, nil) }
            }
            long.withUnsafeBytes { held.holdCopy($0, nil) }
            // The intake has no record and takes no chunk, and the batch is
            // let go all the same.
            XCTAssertThrowsError(try held.takeIn(intake))
            if place == 0 {
                first = held.memoryHeld
            }
        }
        // The memory taken for the first batch served every batch after it.
        XCTAssertEqual(held.memoryHeld, first)
        XCTAssertLessThanOrEqual(held.memoryHeld, most)
        // Read as an import reads them.
        let read = ChunkFrames()
        for place in 0..<places {
            var stream: [UInt8] = []
            for frame in Array(repeating: short, count: place) + [long] {
                stream.appendU32(UInt32(frame.count))
                stream.append(contentsOf: frame)
            }
            let source = BytesSource(stream)
            while try read.readNext(source, limit: long.count) == .frame {
                XCTAssertTrue(read.nextIsChunk)
                read.hold(nil)
            }
            XCTAssertEqual(read.count, place + 1)
            XCTAssertThrowsError(try read.takeIn(intake))
            if place == 0 {
                first = read.memoryHeld
            }
        }
        XCTAssertEqual(read.memoryHeld, first)
        XCTAssertLessThanOrEqual(read.memoryHeld, most)
    }

    func testAStoreThatSaysItReadAChunkItDidNotReadSendsNothingElse() throws {
        // A store says it read a chunk into the memory it was given, and wrote
        // nothing there. What is sent for it holds nothing that was in that
        // memory before: the receiver finds it is not the chunk, and nothing
        // else is told. Memory of its length that was given back last held
        // something else, and is likely to be handed out again.
        let store = MemoryStore()
        let chunk = [UInt8](repeating: 7, count: 100)
        let item = try ChunkRef.of(.sha256, chunk)
        try store.put(.chunk, item.hash, chunk)
        let lying = ReadingInto(store, unwritten: item.hash)
        let before = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk.count + 1, alignment: 1)
        before.initializeMemory(as: UInt8.self, repeating: 0xAA)
        before.deallocate()
        var given: [[UInt8]?] = []
        try ChunksAhead(threads: 1).frames(lying, [item][...]) { given.append($0.map { Array($0) }) }
        XCTAssertEqual(given, [[FrameTag.chunk] + [UInt8](repeating: 0, count: chunk.count)])
    }

    func testChunksReadAheadTakeNoMoreMemoryThanTheLongestBatch() throws {
        // In each batch a long chunk comes after short ones, at another place
        // each time. Memory that each place kept for the longest chunk it held
        // would come to all of them.
        let store = MemoryStore()
        let longBytes = [UInt8](repeating: 7, count: 1 << 20)
        let long = try ChunkRef.of(.sha256, longBytes)
        try store.put(.chunk, long.hash, longBytes)
        let short = try ChunkRef.of(.sha256, bytes("s"))
        try store.put(.chunk, short.hash, bytes("s"))
        let ahead = ChunksAhead(threads: 4)
        for place in 0..<64 {
            let items = Array(repeating: short, count: place) + [long]
            var given: [Int?] = []
            try ahead.frames(store, items[...]) { given.append($0?.count) }
            XCTAssertEqual(given, items.map { Int($0.length) + 1 })
            // Checked, every eighth time: each check hashes the long chunk.
            if place % 8 == 0 {
                var lent: [Int] = []
                try ahead.lend(store, items[...]) { _, bytes in lent.append(bytes.count) }
                XCTAssertEqual(lent, items.map { Int($0.length) })
            }
        }
        XCTAssertLessThanOrEqual(ahead.memoryHeld, longBytes.count + 1 + 64 * 2)
    }

    func testWhatAStoreReadsIntoMemoryOfItsOwnIsCheckedAsWhatItLends() throws {
        // By default, a thing is read into memory as long as it is, and only its
        // length is told for memory of another length.
        let store = MemoryStore()
        try store.put(.chunk, Hash.sha256(bytes("held")), bytes("held"))
        var into = bytes("....")
        XCTAssertEqual(try into.withUnsafeMutableBytes { try store.readInto(.chunk, Hash.sha256(bytes("held")), $0) }, 4)
        XCTAssertEqual(into, bytes("held"))
        var longer = bytes(".....")
        XCTAssertEqual(try longer.withUnsafeMutableBytes { try store.readInto(.chunk, Hash.sha256(bytes("held")), $0) }, 4)
        XCTAssertEqual(longer, bytes("....."))
        XCTAssertNil(try into.withUnsafeMutableBytes { try store.readInto(.chunk, Hash.sha256(bytes("not held")), $0) })

        let (source, root, frames) = try longTree("threads-read-into")
        let places = chunkPlaces(frames)
        let file = try recordOf(source, root).top
        let bad = Hash.sha256(frames[places[2]].dropFirst())
        let before = bundlePrefix(Array(frames[..<places[2]]))

        // A sound store is read through its own way, and gives what the store in
        // memory gives.
        let reading = ReadingInto(try copyOf(source))
        let out = MemorySink()
        try exportBundle(reading, root, to: out)
        XCTAssertTrue(out.bytes == bundleOf(frames))
        XCTAssertGreaterThanOrEqual(reading.reads.with { $0 }, places.count)
        let fetched = MemoryStore()
        try fetch(fetched, root, from: Responder(reading))
        XCTAssertEqual(try contents(fetched), try contents(source))

        // A chunk it reads damaged is found, whoever reads it.
        let damaged = ReadingInto(try copyOf(source), damaged: bad)
        let damagedOut = MemorySink()
        assertFails(try exportBundle(damaged, root, to: damagedOut), "corrupt")
        XCTAssertTrue(damagedOut.bytes == before)
        assertFails(try readFile(damaged, file, to: MemorySink()), "corrupt")
        assertFails(try fetch(MemoryStore(), root, from: Responder(damaged)), "notWanted")

        // A chunk it cannot find is missing.
        let lost = ReadingInto(try copyOf(source), lost: bad)
        assertFails(try exportBundle(lost, root, to: MemorySink()), "missing")
        assertFails(try readFile(lost, file, to: MemorySink()), "missing")

        // A chunk it holds with another length than its list gives is not read
        // into the memory laid out for it, by it or by default. Read to be
        // checked, it is damaged; to be sent, it is not held. A file that is
        // read out has the lengths of its chunks looked at before any of it is
        // written.
        let shortened = ReadingInto(try copyOf(source))
        try shortened.inner.remove(.chunk, bad)
        try shortened.inner.put(.chunk, bad, Array(frames[places[2]].dropFirst().dropLast()))
        for store in [shortened as any Store, shortened.inner] {
            let out = MemorySink()
            assertFails(try exportBundle(store, root, to: out), "corrupt")
            XCTAssertTrue(out.bytes == before)
            let read = MemorySink()
            assertFails(try readFile(store, file, to: read), "sizeMismatch")
            XCTAssertTrue(read.bytes.isEmpty)
            assertFails(try fetch(MemoryStore(), root, from: Responder(store)), "peer")
        }
    }

    func testHelperQueuesRunConcurrentlyWithoutDeadlocking() throws {
        // F-20: helpers execute on dedicated per-helper serial queues rather
        // than a single shared queue or an unbounded global queue burst, so
        // several helpers working in parallel complete concurrently without
        // blocking on each other.
        let helpers = Helpers(free: 4)
        let queues = helpers.takeQueues(4)
        XCTAssertEqual(queues.count, 4)
        defer { helpers.giveQueues(queues) }

        let group = DispatchGroup()
        let arrived = Shared(0)
        let release = DispatchSemaphore(value: 0)
        for queue in queues {
            group.enter()
            queue.async {
                let count = arrived.with { value -> Int in
                    value += 1
                    return value
                }
                if count == 4 {
                    for _ in 0..<4 {
                        release.signal()
                    }
                }
                release.wait()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success, "per-helper queues deadlocked instead of running concurrently")
    }
}
