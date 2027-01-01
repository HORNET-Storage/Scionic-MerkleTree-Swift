// Taking a tree in, and checking a tree that is held.
//
// There is one set of checks, and it is here. A tree that arrives from a peer,
// a tree read from a bundle and a tree that already sits in a store all go
// through an `Intake`:
//
// * the record must hash to the root that was asked for;
// * a list is taken only when a list that is already checked names it, and
//   only when it has the hash, the size and the chunk lengths it has to;
// * a chunk is taken only when a file's list that is already checked names it,
//   and only with the bytes and the length that list gives it;
// * at the end nothing may be missing, folders may not sit too deep, and the
//   record's totals must be those of the tree.
//
// So parents come first, and nothing is kept before it is tied to the root. A
// frame never says which hash it belongs under. Its hash is worked out from its
// bytes.

import Dispatch

/// The most chunks one request asks for.
private let chunksPerRequest: UInt32 = 64

/// How many chunks one thread looks for in a store before another thread
/// helps. A store on disk looks at a file for each, which takes tens of
/// microseconds, and handing work to another thread takes about one.
private let looksByEach = 64

/// Whether `store` holds the chunk that `item` names. The chunk's bytes are
/// counted here, not hashed. What it holds under the hash and is not what the
/// hash says is damaged, as `damaged(in:discard:_:_:_:)` says.
private func storeHolds(_ store: any Store, _ item: ChunkRef, discard: Bool) throws -> Bool {
    guard let size = try store.size(.chunk, item.hash) else {
        return false
    }
    if size == UInt64(item.length) {
        return true
    }
    // Either the store's bytes are damaged, or the list gives the chunk a
    // length it does not have. Only damaged bytes are ever removed: a list
    // that names a sound chunk wrongly must not cost the store it.
    guard let bytes = try store.get(.chunk, item.hash) else {
        return false
    }
    if Hash.of(item.alg, bytes) == item.hash {
        throw ScionicError.sizeMismatch(what: "a held chunk", expected: UInt64(item.length), actual: size)
    }
    try damaged(in: store, discard: discard, .chunk, item.hash, "a stored chunk")
    return false
}

/// The store holds, under `hash`, bytes that are not what the hash says. They
/// are removed when `discard` allows it, so that they are wanted again.
/// Otherwise they are an error that names them.
private func damaged(in store: any Store, discard: Bool, _ kind: Stored, _ hash: Hash, _ what: String) throws {
    if discard {
        try store.remove(kind, hash)
    } else {
        throw ScionicError.corrupt(what: what, hash: hash)
    }
}

/// What a frame turned out to be, once its hash was worked out.
public enum Arrived: Hashable, Sendable {
    case record
    case folderList(Hash)
    case fileList(Hash)
    case chunk(Hash)
}

/// What became of a frame that an intake accepted.
public struct Accepted: Hashable, Sendable {
    public let what: Arrived
    /// Whether it was kept now. It is not when it was held already.
    public let kept: Bool
}

/// A tree that is whole and checked.
public struct Summary: Hashable, Sendable {
    public let record: Record
    /// How many different folders the tree has.
    public let folders: UInt64
    /// How many different files the tree has.
    public let files: UInt64
}

/// Options for taking in or reading a tree from a peer or bundle.
public struct IntakeOptions: Hashable, Sendable {
    /// Accepts trees chunked with `fixed-<n>`, which is for tests and refused
    /// by default.
    public var allowFixedChunking: Bool

    public init(allowFixedChunking: Bool = false) {
        self.allowFixedChunking = allowFixedChunking
    }
}

/// How a held tree is checked, beyond what is always checked.
public struct VerifyOptions: Hashable, Sendable {
    /// Also chunks every file's bytes again, and refuses a file whose list is not
    /// the one the chunker gives. With this, the same bytes always have the same
    /// file hash. It costs one more pass over the bytes.
    public var rechunk: Bool
    /// Removes from the store what is damaged there: a chunk, a list or a record
    /// whose bytes are not what its hash says. The check then ends with one of
    /// them as missing, and a fetch of the tree brings them all again. Without
    /// this the check stops at a damaged thing and names it, and the store is
    /// left as it is.
    public var discardDamaged: Bool
    /// How many threads check the tree at once: they hash its chunks, and look
    /// in the store for the chunks of a long list. Zero is one for each core.
    public var workers: Int
    /// Accepts trees chunked with `fixed-<n>`, which is for tests and refused
    /// by default.
    public var allowFixedChunking: Bool

    public init(
        rechunk: Bool = false,
        discardDamaged: Bool = false,
        workers: Int = 0,
        allowFixedChunking: Bool = false
    ) {
        self.rechunk = rechunk
        self.discardDamaged = discardDamaged
        self.workers = workers
        self.allowFixedChunking = allowFixedChunking
    }
}

struct Mode {
    /// Chunk again the files that are held whole.
    var rechunk = false
    /// Remove from the store what is damaged there, and want it again.
    var discard = false
    /// How many threads look in the store at once for the chunks of a list.
    /// Zero is one for each core.
    var threads = 0
    /// Whether `fixed-<n>` test chunking is accepted.
    var allowFixed = false
}

/// Constant-memory keyed multiset accumulator verifying that a streamed
/// `SCIONIC\x02` bundle's sorted index matches the exact `(tag, digest,
/// frameOffset, frameLen)` of every unique first-occurrence frame seen on the
/// stream.
struct BundleStreamCheck: Sendable {
    private let key: [UInt8]
    private var acc: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    private(set) var uniqueFrames: UInt64 = 0
    var recordFrameLen: UInt32? = nil

    init() {
        var rng = SystemRandomNumberGenerator()
        var key = [UInt8](repeating: 0, count: 32)
        for i in 0..<4 {
            let word = rng.next()
            withUnsafeBytes(of: word.littleEndian) { raw in
                for j in 0..<8 {
                    key[i * 8 + j] = raw[j]
                }
            }
        }
        self.key = key
    }

    private func rowWords(
        tag: UInt8,
        digest: UnsafeRawBufferPointer,
        offset: UInt64,
        frameLen: UInt32
    ) -> (UInt64, UInt64, UInt64, UInt64) {
        let total = 32 + 1 + digest.count + 8 + 4
        let h = withUnsafeTemporaryAllocation(byteCount: total, alignment: 8) { buffer -> Hash in
            var out = RawWriter(buffer)
            out.bytes(key)
            out.u8(tag)
            out.bytes(digest)
            out.u64(offset)
            out.u32(frameLen)
            return Hash.of(.sha256, UnsafeRawBufferPointer(buffer))
        }
        return h.withUnsafeBytes { b in
            (
                UInt64(littleEndian: b.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
                UInt64(littleEndian: b.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
                UInt64(littleEndian: b.loadUnaligned(fromByteOffset: 16, as: UInt64.self)),
                UInt64(littleEndian: b.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
            )
        }
    }

    mutating func addFrame(tag: UInt8, digest: UnsafeRawBufferPointer, offset: UInt64, frameLen: UInt32) {
        let (w0, w1, w2, w3) = rowWords(tag: tag, digest: digest, offset: offset, frameLen: frameLen)
        var carry: UInt64 = 0
        func addWord(_ slot: inout UInt64, _ word: UInt64) {
            let (s1, c1) = slot.addingReportingOverflow(word)
            let (s2, c2) = s1.addingReportingOverflow(carry)
            slot = s2
            carry = (c1 || c2) ? 1 : 0
        }
        addWord(&acc.0, w0)
        addWord(&acc.1, w1)
        addWord(&acc.2, w2)
        addWord(&acc.3, w3)
        uniqueFrames += 1
    }

    mutating func subIndex(tag: UInt8, digest: UnsafeRawBufferPointer, offset: UInt64, frameLen: UInt32) {
        let (w0, w1, w2, w3) = rowWords(tag: tag, digest: digest, offset: offset, frameLen: frameLen)
        var borrow: UInt64 = 0
        func subWord(_ slot: inout UInt64, _ word: UInt64) {
            let (d1, b1) = slot.subtractingReportingOverflow(word)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            slot = d2
            borrow = (b1 || b2) ? 1 : 0
        }
        subWord(&acc.0, w0)
        subWord(&acc.1, w1)
        subWord(&acc.2, w2)
        subWord(&acc.3, w3)
    }

    var isBalanced: Bool {
        acc.0 == 0 && acc.1 == 0 && acc.2 == 0 && acc.3 == 0
    }
}

private struct FolderSlot {
    var size: UInt64
    var order: UInt64
    var held: Bool
    var streamed: Bool
    /// The folders directly inside this one.
    var inside: [Hash]
}

private struct FileSlot {
    var size: UInt64
    var order: UInt64
    var held: Bool
    var streamed: Bool
}

/// Where a chunk was first listed: the file, by the order it was named in, and
/// the chunk's number there.
struct Place: Hashable, Comparable {
    let order: UInt64
    let number: UInt64

    static func < (a: Place, b: Place) -> Bool {
        (a.order, a.number) < (b.order, b.number)
    }
}

private struct ChunkSlot {
    var length: UInt32
    var streamed: Bool
    /// Where the chunk was first listed, while it is not held.
    var wantedAt: Place?
}

func saturatingAdd(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? Int.max : sum
}

func saturatingMultiply(_ a: Int, _ b: Int) -> Int {
    let (product, overflow) = a.multipliedReportingOverflow(by: b)
    return overflow ? Int.max : product
}

func saturatingAddU64(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? UInt64.max : sum
}

func saturatingSubtractU64(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (diff, overflow) = a.subtractingReportingOverflow(b)
    return overflow ? 0 : diff
}

func saturatingMultiplyU64(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (product, overflow) = a.multipliedReportingOverflow(by: b)
    return overflow ? UInt64.max : product
}

/// Takes one tree into a store, checking every part as it arrives.
///
/// An intake is given frames in any order that puts parents first. What the
/// store holds already is found when it is named, and is not asked for.
///
/// A frame that is refused at the door leaves the intake as it was: one that
/// nothing names, one that is malformed, one that was not asked for. A list that
/// is named and then fails a check shows that the tree itself is wrong. The list
/// is not kept, and the intake is done: every later call gives
/// `ScionicError.intakeFailed`. A new intake picks up from what the store holds.
///
/// What the store holds under a hash and is not what the hash says is damaged.
/// An intake removes it from the store and wants it again, so a tree that was
/// harmed where it is kept is made whole by fetching it once more. Nothing a
/// peer sends can make an intake remove what is sound.
public final class Intake {
    let store: any Store
    public let root: Root
    private let mode: Mode
    /// The tree's record, once it is in. Its totals say how much the tree will
    /// take before any of it is taken, and an intake stops as soon as a tree
    /// turns out to hold more than its record says.
    public private(set) var record: Record?
    /// How the files are chunked, for a tree that has no record yet.
    private var measuring: Chunking?
    private var folders: [Hash: FolderSlot] = [:]
    private var files: [Hash: FileSlot] = [:]
    private var chunks: [Hash: ChunkSlot] = [:]
    /// Lists that are named and not held, in the order they were named.
    private var wantedLists = SortedMap<UInt64, Target>()
    /// Chunks that are named and not held, by where they were first listed.
    private var wantedChunks = SortedMap<Place, Hash>()
    private var fileByOrder: [UInt64: Hash] = [:]
    private var nextOrder: UInt64 = 0
    private(set) var counted = Totals()
    private var pending: [Target] = []
    /// The files to chunk again, once their chunks are hashed.
    private var toRechunk: [Hash] = []
    private var chunker: StreamChunker?
    /// A step that changes what the intake knows failed half way.
    private var failed = false
    /// Constant-memory index-to-frame check active during streaming bundle import.
    private var bundleCheck: BundleStreamCheck?

    func enableBundleCheck() {
        bundleCheck = BundleStreamCheck()
    }

    func takeBundleCheck() -> BundleStreamCheck? {
        defer { bundleCheck = nil }
        return bundleCheck
    }

    /// Starts taking in the tree with this root. If the store holds the tree's
    /// record, everything else it holds of the tree is found now.
    public convenience init(store: any Store, root: Root, options: IntakeOptions = IntakeOptions()) throws {
        try self.init(store: store, root: root, mode: Mode(rechunk: false, discard: true, allowFixed: options.allowFixedChunking))
    }

    private init(bare store: any Store, root: Root, mode: Mode) {
        self.store = store
        self.root = root
        self.mode = mode
    }

    convenience init(store: any Store, root: Root, mode: Mode) throws {
        self.init(bare: store, root: root, mode: mode)
        let held: Record?
        do {
            held = try loadRecord(store, root)
        } catch ScionicError.corrupt where mode.discard {
            // A record that is damaged where it is kept is fetched again.
            try store.remove(.record, root.hash)
            held = nil
        }
        if let held {
            try begin(held)
        }
    }

    /// Checks every list under `top` as an intake checks it, for a tree that has
    /// no record yet, and counts what its record has to say: each different
    /// chunk and each different list, once. The store must hold every list.
    /// This is how a builder comes by a record's totals, so a tree that is built
    /// has passed the checks of a tree that is taken in. Up to `threads` threads
    /// look in the store at once.
    static func measure(_ store: any Store, top: Target, chunking: Chunking, threads: Int) throws -> Totals {
        let intake = Intake(bare: store, root: Root(hash: .zero(top.alg)), mode: Mode(threads: threads, allowFixed: true))
        intake.measuring = chunking
        try intake.refer(top)
        try intake.drain()
        try intake.listsHeld()
        try intake.checkDepth(top)
        return intake.counted
    }

    /// How many lists and chunks are named and not held yet. The record counts
    /// as one while it is not in.
    public var outstanding: Int {
        (record == nil ? 1 : 0) + wantedLists.count + wantedChunks.count
    }

    /// How many bytes of lists the record still leaves room for.
    private var listsLeft: Int {
        guard let record else {
            return 0
        }
        let (left, overflow) = record.totals.listBytes.subtractingReportingOverflow(counted.listBytes)
        return overflow ? 0 : Int(clamping: left)
    }

    /// The longest chunk the tree's way of chunking allows.
    private var longestChunk: Int {
        record?.chunking.maxChunkBytes ?? Scionic.maxChunkBytes
    }

    /// The longest frame that a stream of this tree can hold, whatever comes
    /// next: for a reader of a stream that was not asked frame by frame, as a
    /// bundle is. Before the record it is the longest record. After it, it is
    /// the longest of a record, a chunk, and all the bytes of lists that the
    /// record gives the tree. What the store holds already may come too, and is
    /// passed over, so this does not shrink as lists come.
    public var frameLimit: Int {
        let recordMax = root.alg.maxRecordBytes
        guard let record else {
            return recordMax
        }
        let longest = max(Int(clamping: record.totals.listBytes), longestChunk)
        return max(saturatingAdd(longest, 1), recordMax)
    }

    /// The longest frame that can answer one of this intake's requests. A peer
    /// that sends a longer one is not answering what was asked, and its frame
    /// need not be read: a file's list is no longer than the file's size allows,
    /// no list is longer than the record leaves room for, and a chunk is no
    /// longer than the tree's way of chunking allows.
    public func answerLimit(_ request: Request) -> Int {
        let limit: Int
        switch request {
        case .record:
            limit = root.alg.maxRecordBytes
        case .folder:
            limit = saturatingAdd(listsLeft, 1)
        case let .file(file):
            var most: UInt64 = 0
            if let record, let slot = files[file] {
                most = min(record.chunking.countBounds(size: slot.size).most, Scionic.maxListItems)
            }
            limit = saturatingAdd(min(saturatingMultiply(Int(clamping: most), root.alg.listItemBytes), listsLeft), 1)
        case .chunks, .chunk:
            limit = longestChunk + 1
        default:
            limit = 0
        }
        // A refusal takes two bytes, and is always let through.
        return max(limit, 2)
    }

    private func checkChunkingAllowed(_ chunking: Chunking) throws {
        if !mode.allowFixed && !chunking.isContentDefined {
            throw invalid("fixed chunking is for tests and is not enabled")
        }
    }

    private func begin(_ record: Record) throws {
        try checkChunkingAllowed(record.chunking)
        self.record = record
        try refer(record.top)
        try drain()
    }

    private func recorded() throws -> Record {
        guard let record else {
            throw ScionicError.notWanted(what: "a frame that comes before the record")
        }
        return record
    }

    /// How the tree's files are chunked.
    private func chunking() throws -> Chunking {
        if let measuring {
            return measuring
        }
        return try recorded().chunking
    }

    /// Every list that is named has to be held.
    private func listsHeld() throws {
        if let (_, target) = wantedLists.first {
            throw missing(target.kind == .folder ? "the list of the folder" : "the list of the file", target.hash)
        }
    }

    /// The store holds, under `hash`, bytes that are not what the hash says.
    /// They are removed when this intake may do that, so that they are wanted
    /// again. Otherwise they are an error that names them.
    private func damaged(_ kind: Stored, _ hash: Hash, _ what: String) throws {
        try ScionicMerkleTree.damaged(in: store, discard: mode.discard, kind, hash, what)
    }

    /// Whether the store holds the chunk of each of `items`, in their order:
    /// asked on several threads at once where there are enough of them to share.
    private func heldOf(_ items: [ChunkRef]) -> [Result<Bool, any Error>] {
        let store = self.store
        let discard = mode.discard
        let threads = mode.threads == 0 ? processorCount() : mode.threads
        let workers = max(1, min(items.count / looksByEach, threads))
        if workers == 1 {
            return items.map { item in Result { try storeHolds(store, item, discard: discard) } }
        }
        let found = Shared([Result<Bool, any Error>](repeating: .success(false), count: items.count))
        let dealer = Dealer(count: items.count)
        onWorkers(workers) { _ in
            while let index = dealer.take() {
                let held = Result { try storeHolds(store, items[index], discard: discard) }
                found.with { $0[index] = held }
            }
        }
        return found.with { $0 }
    }

    /// Notes that a checked parent names `target`.
    private func refer(_ target: Target) throws {
        let known = target.kind == .folder ? folders[target.hash]?.size : files[target.hash]?.size
        if let size = known {
            guard size == target.size else {
                throw ScionicError.sizeMismatch(what: "a file or folder that is named twice", expected: size, actual: target.size)
            }
            return
        }
        let order = nextOrder
        nextOrder += 1
        switch target.kind {
        case .folder:
            folders[target.hash] = FolderSlot(size: target.size, order: order, held: false, streamed: false, inside: [])
        case .file:
            files[target.hash] = FileSlot(size: target.size, order: order, held: false, streamed: false)
            fileByOrder[order] = target.hash
        }
        pending.append(target)
    }

    /// Looks in the store for every list that was newly named. A list that is
    /// there is checked like one that arrives, and the lists it names are looked
    /// for in turn. A list that is not there is wanted, and so is one that is
    /// damaged there.
    private func drain() throws {
        let alg = root.alg
        while let target = pending.popLast() {
            if let record {
                let kind: Stored = target.kind == .folder ? .folderList : .fileList
                if let size = try store.size(kind, target.hash), size > record.totals.listBytes {
                    throw ScionicError.totalsMismatch(
                        field: "list bytes",
                        recorded: record.totals.listBytes,
                        counted: saturatingAddU64(counted.listBytes, size)
                    )
                }
            }
            switch target.kind {
            case .folder:
                guard let bytes = try store.get(.folderList, target.hash) else {
                    want(target)
                    continue
                }
                if let list = try? FolderList(decoding: bytes, alg: alg), list.hash == target.hash {
                    try admitFolder(list)
                } else {
                    try damaged(.folderList, target.hash, "a stored folder's list")
                    want(target)
                }
            case .file:
                guard let bytes = try store.get(.fileList, target.hash) else {
                    want(target)
                    continue
                }
                if let list = try? FileList(decoding: bytes, alg: alg), list.hash == target.hash {
                    try admitFile(list)
                } else {
                    try damaged(.fileList, target.hash, "a stored file's list")
                    want(target)
                }
            }
        }
    }

    private func want(_ target: Target) {
        let order = target.kind == .folder ? folders[target.hash]?.order : files[target.hash]?.order
        if let order {
            wantedLists.insert(order, target)
        }
    }

    private func countListBytes(_ bytes: UInt64) throws {
        let (sum, overflow) = counted.listBytes.addingReportingOverflow(bytes)
        if overflow {
            throw ScionicError.sizeOverflow(field: "list bytes")
        }
        counted.listBytes = sum
        // A tree that is being measured has no record to be held to yet.
        guard let record else {
            return
        }
        if counted.listBytes > record.totals.listBytes {
            throw ScionicError.totalsMismatch(field: "list bytes", recorded: record.totals.listBytes, counted: counted.listBytes)
        }
    }

    private func countChunk(_ length: UInt32) throws {
        let (chunks, chunksOverflow) = counted.chunks.addingReportingOverflow(1)
        if chunksOverflow {
            throw ScionicError.sizeOverflow(field: "chunks")
        }
        let (bytes, bytesOverflow) = counted.chunkBytes.addingReportingOverflow(UInt64(length))
        if bytesOverflow {
            throw ScionicError.sizeOverflow(field: "chunk bytes")
        }
        counted.chunks = chunks
        counted.chunkBytes = bytes
        guard let record else {
            return
        }
        if counted.chunks > record.totals.chunks {
            throw ScionicError.totalsMismatch(field: "chunks", recorded: record.totals.chunks, counted: counted.chunks)
        }
        if counted.chunkBytes > record.totals.chunkBytes {
            throw ScionicError.totalsMismatch(field: "chunk bytes", recorded: record.totals.chunkBytes, counted: counted.chunkBytes)
        }
    }

    /// Takes a folder's list that is named, and notes what it names.
    private func admitFolder(_ list: FolderList) throws {
        guard var slot = folders[list.hash] else {
            throw ScionicError.invariant("a folder is admitted before it is named")
        }
        guard slot.size == list.size else {
            throw ScionicError.sizeMismatch(what: "a folder", expected: slot.size, actual: list.size)
        }
        slot.held = true
        var inside = list.entries.filter { $0.kind == .folder }.map(\.hash)
        inside.sort()
        slot.inside = inside.enumerated().filter { $0.offset == 0 || inside[$0.offset - 1] != $0.element }.map(\.element)
        folders[list.hash] = slot
        wantedLists.remove(slot.order)
        try countListBytes(list.encodedCount)
        for entry in list.entries {
            try refer(entry.target)
        }
    }

    /// Takes a file's list that is named, and notes the chunks it names.
    private func admitFile(_ list: FileList) throws {
        let chunking = try self.chunking()
        try list.checkChunking(chunking)
        guard var slot = files[list.hash] else {
            throw ScionicError.invariant("a file is admitted before it is named")
        }
        guard slot.size == list.size else {
            throw ScionicError.sizeMismatch(what: "a file", expected: slot.size, actual: list.size)
        }
        slot.held = true
        files[list.hash] = slot
        let order = slot.order
        wantedLists.remove(order)
        try countListBytes(list.encodedCount)
        // The chunks that this list names for the first time are counted in
        // their order, up to the first that is wrong.
        var first: [Hash: UInt32] = [:]
        var fresh: [(number: Int, item: ChunkRef)] = []
        var wrong: (any Error)?
        for (number, item) in list.items.enumerated() {
            if let length = chunks[item.hash]?.length ?? first[item.hash] {
                guard length == item.length else {
                    wrong = ScionicError.sizeMismatch(
                        what: "a chunk that is listed with two lengths",
                        expected: UInt64(length),
                        actual: UInt64(item.length)
                    )
                    break
                }
                continue
            }
            do {
                try countChunk(item.length)
            } catch {
                wrong = error
                break
            }
            first[item.hash] = item.length
            fresh.append((number, item))
        }
        // Whether the store holds each of them is asked on several threads at
        // once: a store on disk looks at a file for each, and a list can name a
        // great many. Only the chunks before the first that is wrong are asked
        // about, and the answers are taken in their order, so the error is that
        // of the first chunk that is wrong, as it would be if each were asked
        // about in turn.
        let held = heldOf(fresh.map(\.item))
        for (place, (number, item)) in fresh.enumerated() {
            let wantedAt = try held[place].get() ? nil : Place(order: order, number: UInt64(number))
            if let wantedAt {
                wantedChunks.insert(wantedAt, item.hash)
            }
            chunks[item.hash] = ChunkSlot(length: item.length, streamed: false, wantedAt: wantedAt)
        }
        if let wrong {
            throw wrong
        }
        if mode.rechunk && chunking.isContentDefined {
            toRechunk.append(list.hash)
        }
    }

    /// Hashes again every chunk of this tree that the store holds, several at
    /// once. A chunk whose bytes are not what its hash says is damaged.
    fileprivate func rehashHeld(workers: Int) throws {
        let held = chunks.compactMap { hash, slot in
            slot.wantedAt == nil ? ChunkRef(hash: hash, length: slot.length) : nil
        }.sorted { $0.hash < $1.hash }
        let store = self.store
        let dealer = Dealer(count: held.count)
        let spoiled = Shared<[Int]>([])
        onWorkers(workerCount(workers, work: held.count)) { _ in
            while let index = dealer.take() {
                do {
                    let item = held[index]
                    var sound = false
                    guard try lent(store, .chunk, item.hash, to: { sound = item.matches($0) }) else {
                        throw missing("the chunk", item.hash)
                    }
                    if !sound {
                        spoiled.with { $0.append(index) }
                    }
                } catch {
                    dealer.fail(error)
                }
            }
        }
        try dealer.check()
        let places = spoiled.with { $0 }.sorted()
        for index in places {
            try damaged(.chunk, held[index].hash, "a stored chunk")
        }
        if let first = places.first {
            throw missing("the chunk", held[first].hash)
        }
    }

    /// Chunks again every file that is held whole, and holds the result against
    /// the file's list. The chunks were hashed before this.
    fileprivate func rechunkHeld() throws {
        let alg = root.alg
        let lists = toRechunk
        toRechunk = []
        for file in lists {
            guard let bytes = try store.get(.fileList, file) else {
                continue
            }
            let list = try FileList(decoding: bytes, alg: alg)
            let whole = list.items.allSatisfy { item in
                chunks[item.hash].map { $0.wantedAt == nil } ?? false
            }
            if whole {
                try rechunk(list)
            }
        }
    }

    /// Chunks a file's bytes again, and holds the result against its list.
    private func rechunk(_ list: FileList) throws {
        let profile = try chunking()
        let chunker = self.chunker ?? StreamChunker()
        self.chunker = chunker
        let store = self.store
        var unread = list.items.makeIterator()
        var current: [UInt8] = []
        var at = 0
        var unchunked = list.items.makeIterator()
        let mischunked = invalid("the chunks of a file do not end where its bytes say they end")
        try chunker.cut(profile, room: 2 * profile.maxChunkBytes, read: { buffer in
            while true {
                if at < current.count {
                    let count = min(buffer.count, current.count - at)
                    current.withUnsafeBytes { bytes in
                        buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[at..<(at + count)]))
                    }
                    at += count
                    return count
                }
                guard let item = unread.next() else {
                    return 0
                }
                guard let bytes = try store.get(.chunk, item.hash), UInt64(bytes.count) == UInt64(item.length) else {
                    throw missing("the chunk", item.hash)
                }
                current = bytes
                at = 0
            }
        }, onChunks: { pieces in
            for chunk in pieces {
                guard let item = unchunked.next(), UInt64(item.length) == UInt64(chunk.count) else {
                    throw mischunked
                }
            }
        })
        if unchunked.next() != nil {
            throw mischunked
        }
    }

    /// Takes one frame: a record, a whole list, or a chunk.
    ///
    /// A frame is accepted when it is what a checked parent names. A frame that
    /// is named and held already is accepted and not kept again. Any other frame
    /// is an error: one that nothing names, one that is malformed, and one that
    /// does not have the size it was given.
    @discardableResult
    public func accept(_ frame: [UInt8]) throws -> Accepted {
        try accept(frame, expected: nil, frameOffset: nil)
    }

    @discardableResult
    func acceptAt(_ frame: [UInt8], offset: UInt64) throws -> Accepted {
        try accept(frame, expected: nil, frameOffset: offset)
    }

    /// Takes one frame, which has to be exactly `expected`: the answer to what
    /// was asked. Anything else is refused, and nothing of it is kept.
    @discardableResult
    public func accept(_ frame: [UInt8], expected: Arrived?) throws -> Accepted {
        try accept(frame, expected: expected, frameOffset: nil)
    }

    private func accept(_ frame: [UInt8], expected: Arrived?, frameOffset: UInt64?) throws -> Accepted {
        if failed {
            throw ScionicError.intakeFailed
        }
        guard let tag = frame.first else {
            throw invalid("a frame is empty")
        }
        let body = frame[1...]
        func asAsked(_ arrived: Arrived, _ what: String) throws {
            if let expected, expected != arrived {
                throw ScionicError.notWanted(what: what)
            }
        }
        let alg = root.alg
        switch tag {
        case FrameTag.record:
            let what = Arrived.record
            try asAsked(what, "a record")
            guard Root.of(alg: alg, record: frame) == root else {
                throw ScionicError.hashMismatch(what: "a record")
            }
            let kept: Bool
            if record != nil {
                kept = false
            } else {
                let decoded = try Record(decoding: frame)
                guard decoded.alg == alg else {
                    throw invalid("a record uses another hash algorithm than its root")
                }
                try checkChunkingAllowed(decoded.chunking)
                try store.put(.record, root.hash, frame)
                try taking { try $0.begin(decoded) }
                kept = true
            }
            if let offset = frameOffset, bundleCheck != nil, bundleCheck?.recordFrameLen == nil {
                let frameLen = UInt32(frame.count)
                bundleCheck?.recordFrameLen = frameLen
                root.hash.withUnsafeBytes { digest in
                    bundleCheck?.addFrame(tag: FrameTag.record, digest: digest, offset: offset, frameLen: frameLen)
                }
            }
            return Accepted(what: what, kept: kept)
        case FrameTag.folderList:
            _ = try recorded()
            let list = try FolderList(decoding: Array(body), alg: alg)
            let what = Arrived.folderList(list.hash)
            try asAsked(what, "a folder's list")
            guard let slot = folders[list.hash] else {
                throw ScionicError.notWanted(what: "a folder's list")
            }
            let kept: Bool
            if slot.held {
                kept = false
            } else {
                guard slot.size == list.size else {
                    throw ScionicError.sizeMismatch(what: "a folder", expected: slot.size, actual: list.size)
                }
                // The list is kept only once all it says has passed.
                try taking { intake in
                    try intake.admitFolder(list)
                    try intake.store.put(.folderList, list.hash, body)
                    try intake.drain()
                }
                kept = true
            }
            if let offset = frameOffset, var updated = folders[list.hash], !updated.streamed {
                updated.streamed = true
                folders[list.hash] = updated
                if bundleCheck != nil {
                    let frameLen = UInt32(frame.count)
                    list.hash.withUnsafeBytes { digest in
                        bundleCheck?.addFrame(tag: FrameTag.folderList, digest: digest, offset: offset, frameLen: frameLen)
                    }
                }
            }
            return Accepted(what: what, kept: kept)
        case FrameTag.fileList:
            _ = try recorded()
            let list = try FileList(decoding: Array(body), alg: alg)
            let what = Arrived.fileList(list.hash)
            try asAsked(what, "a file's list")
            guard let slot = files[list.hash] else {
                throw ScionicError.notWanted(what: "a file's list")
            }
            let kept: Bool
            if slot.held {
                kept = false
            } else {
                guard slot.size == list.size else {
                    throw ScionicError.sizeMismatch(what: "a file", expected: slot.size, actual: list.size)
                }
                // The list is kept only once all it says has passed.
                try taking { intake in
                    try intake.admitFile(list)
                    try intake.store.put(.fileList, list.hash, body)
                }
                kept = true
            }
            if let offset = frameOffset, var updated = files[list.hash], !updated.streamed {
                updated.streamed = true
                files[list.hash] = updated
                if bundleCheck != nil {
                    let frameLen = UInt32(frame.count)
                    list.hash.withUnsafeBytes { digest in
                        bundleCheck?.addFrame(tag: FrameTag.fileList, digest: digest, offset: offset, frameLen: frameLen)
                    }
                }
            }
            return Accepted(what: what, kept: kept)
        case FrameTag.chunk:
            _ = try recorded()
            let (hash, kept) = try withSlots { try takeChunk(store, alg, $0, frame[...], expected) }
            if let at = kept {
                wantedChunks.remove(at)
            }
            if let offset = frameOffset, var updated = chunks[hash], !updated.streamed {
                updated.streamed = true
                chunks[hash] = updated
                if bundleCheck != nil {
                    let frameLen = UInt32(frame.count)
                    hash.withUnsafeBytes { digest in
                        bundleCheck?.addFrame(tag: FrameTag.chunk, digest: digest, offset: offset, frameLen: frameLen)
                    }
                }
            }
            return Accepted(what: .chunk(hash), kept: kept != nil)
        default:
            throw invalid("a frame that no tree is taken in by")
        }
    }

    /// Runs a step that changes what the intake knows of its tree. If the step
    /// fails, the intake knows half of something, and is done.
    private func taking(_ step: (Intake) throws -> Void) throws {
        do {
            try step(self)
        } catch {
            failed = true
            throw error
        }
    }

    /// Lends the slots of the chunks to `body` behind a lock, so that several
    /// threads may take chunks in at once.
    private func withSlots<T>(_ body: (Shared<[Hash: ChunkSlot]>) throws -> T) rethrows -> T {
        let slots = Shared<[Hash: ChunkSlot]>([:])
        slots.with { swap(&$0, &chunks) }
        defer { slots.with { swap(&$0, &chunks) } }
        return try body(slots)
    }

    /// Takes chunk frames that come one after another, each as `accept` takes
    /// it, or as `accept(_:expected:)` does where it comes with what it has to
    /// be, with up to `workers` threads hashing and keeping them at once. The
    /// error is that of the first frame, in their order, that is refused or
    /// cannot be kept. A frame after it may have been kept, as it would have
    /// been had it come first.
    func acceptChunks(_ frames: [ArraySlice<UInt8>], _ expected: [Arrived?], _ offsets: [UInt64], workers: Int) throws {
        if failed {
            throw ScionicError.intakeFailed
        }
        if frames.isEmpty {
            return
        }
        _ = try recorded()
        guard expected.count == frames.count, offsets.count == frames.count else {
            throw ScionicError.invariant("chunk frames came without what each has to be")
        }
        let store = self.store
        let alg = root.alg
        let lent = Unchecked((frames: frames, expected: expected))
        let dealer = Dealer(count: frames.count)
        let taken = Shared([Result<(hash: Hash, kept: Place?), any Error>?](repeating: nil, count: frames.count))
        withSlots { slots in
            onWorkers(workerCount(max(workers, 1), work: frames.count)) { _ in
                // Every frame is taken, whatever became of the one before it.
                while let index = dealer.take() {
                    let frame = lent.value.frames[index]
                    let result = Result { try takeChunk(store, alg, slots, frame, lent.value.expected[index]) }
                    taken.with { $0[index] = result }
                }
            }
        }
        var first: (any Error)?
        let trackBundle = bundleCheck != nil
        for (index, result) in taken.with({ $0 }).enumerated() {
            switch result {
            case let .success((hash, kept))?:
                if let at = kept {
                    wantedChunks.remove(at)
                }
                if trackBundle && first == nil, var slot = chunks[hash], !slot.streamed {
                    slot.streamed = true
                    chunks[hash] = slot
                    let frameLen = UInt32(frames[index].count)
                    let offset = offsets[index]
                    hash.withUnsafeBytes { digest in
                        bundleCheck?.addFrame(tag: FrameTag.chunk, digest: digest, offset: offset, frameLen: frameLen)
                    }
                }
            case let .failure(error)?:
                first = first ?? error
            case nil:
                first = first ?? ScionicError.invariant("a chunk frame was left out")
            }
        }
        if let first {
            throw first
        }
    }

    /// What to ask a peer for next: at most `limit` requests. The record comes
    /// first, then lists, then chunks by their file and their numbers. Nothing is
    /// asked for twice while it is still wanted, so the caller asks again only
    /// after the answers have come, or have failed to.
    public func requests(limit: Int) -> [Request] {
        if failed {
            return []
        }
        if record == nil {
            return [.record(root)]
        }
        var requests: [Request] = []
        wantedLists.forEach { _, target in
            if requests.count >= limit {
                return false
            }
            requests.append(target.kind == .folder ? .folder(target.hash) : .file(target.hash))
            return true
        }
        var span: (order: UInt64, start: UInt64, count: UInt32)?
        wantedChunks.forEach { place, _ in
            if let current = span, current.order == place.order,
               current.start + UInt64(current.count) == place.number, current.count < chunksPerRequest {
                span = (current.order, current.start, current.count + 1)
                return true
            }
            if let done = span {
                pushChunks(&requests, done)
                span = nil
            }
            if requests.count >= limit {
                return false
            }
            span = (place.order, place.number, 1)
            return true
        }
        if let done = span, requests.count < limit {
            pushChunks(&requests, done)
        }
        return requests
    }

    private func pushChunks(_ requests: inout [Request], _ span: (order: UInt64, start: UInt64, count: UInt32)) {
        if let file = fileByOrder[span.order] {
            requests.append(.chunks(file: file, start: span.start, count: span.count))
        }
    }

    /// What the answer to one of this intake's requests has to be: the frames,
    /// in order. A peer may send fewer chunks than were asked for, and never
    /// anything else.
    public func expected(_ request: Request) -> [Arrived] {
        switch request {
        case .record:
            return [.record]
        case let .folder(folder):
            return [.folderList(folder)]
        case let .file(file):
            return [.fileList(file)]
        case let .chunks(file, start, count):
            guard let order = files[file]?.order else {
                return []
            }
            let (end, overflow) = start.addingReportingOverflow(UInt64(count))
            let last = overflow ? UInt64.max : end
            var frames: [Arrived] = []
            var number = start
            while number < last, let hash = wantedChunks.get(Place(order: order, number: number)) {
                frames.append(.chunk(hash))
                number += 1
            }
            return frames
        default:
            return []
        }
    }

    /// No path from the top may pass through more folders than the format
    /// allows. A folder that sits at several places is measured once.
    private func checkDepth(_ top: Target) throws {
        guard top.kind == .folder else {
            return
        }
        let tooDeep = ScionicError.tooDeep(limit: Scionic.maxFolderDepth)
        // How many folders the longest path down from a folder passes through,
        // that folder counted.
        var heights: [Hash: Int] = [:]
        var path: [(folder: Hash, next: Int)] = [(top.hash, 0)]
        while let last = path.last {
            let inside = folders[last.folder]?.inside ?? []
            if last.next < inside.count {
                let child = inside[last.next]
                path[path.count - 1].next += 1
                if let height = heights[child] {
                    if path.count + height > Scionic.maxFolderDepth {
                        throw tooDeep
                    }
                } else if path.count >= Scionic.maxFolderDepth {
                    throw tooDeep
                } else {
                    path.append((child, 0))
                }
            } else {
                heights[last.folder] = 1 + (inside.compactMap { heights[$0] }.max() ?? 0)
                path.removeLast()
            }
        }
    }

    /// Ends the intake. The tree must be whole: the record in, every list and
    /// every chunk held, no folder too deep, and the record's totals right.
    public func finish() throws -> Summary {
        if failed {
            throw ScionicError.intakeFailed
        }
        if let (_, hash) = wantedChunks.first, record != nil, wantedLists.isEmpty {
            throw missing("the chunk", hash)
        }
        return try finishLists()
    }

    /// Ends the intake as `finish` does, without asking that the chunks are
    /// held: every list must be there and right, and the totals are counted from
    /// the lists.
    func finishLists() throws -> Summary {
        if failed {
            throw ScionicError.intakeFailed
        }
        guard let record else {
            throw missing("the record of", root.hash)
        }
        try listsHeld()
        try checkDepth(record.top)
        let recorded = record.totals
        for (field, wanted, found) in [
            ("chunks", recorded.chunks, counted.chunks),
            ("chunk bytes", recorded.chunkBytes, counted.chunkBytes),
            ("list bytes", recorded.listBytes, counted.listBytes),
        ] where wanted != found {
            throw ScionicError.totalsMismatch(field: field, recorded: wanted, counted: found)
        }
        return Summary(record: record, folders: UInt64(folders.count), files: UInt64(files.count))
    }
}

/// Takes one chunk frame in, on whichever thread: hashes it, finds the slot of
/// the chunk in `slots`, and keeps the chunk, with the checks of
/// `Intake.accept`, in their order. Gives the chunk's hash, and where it was
/// wanted if it is kept now. A chunk that a slot names is claimed under the
/// lock before it is kept, so that two frames of one chunk keep it once.
private func takeChunk(
    _ store: any Store,
    _ alg: HashAlg,
    _ slots: Shared<[Hash: ChunkSlot]>,
    _ frame: ArraySlice<UInt8>,
    _ expected: Arrived?
) throws -> (hash: Hash, kept: Place?) {
    guard frame.first == FrameTag.chunk else {
        throw ScionicError.invariant("a frame taken in as a chunk is not a chunk")
    }
    let body = frame.dropFirst()
    guard !body.isEmpty, body.count <= Scionic.maxChunkBytes else {
        throw invalid("a chunk does not hold 1 byte to 8 MiB")
    }
    let hash = Hash.of(alg, body)
    if let expected, expected != .chunk(hash) {
        throw ScionicError.notWanted(what: "a chunk")
    }
    let claimed: Place? = try slots.with { slots in
        guard var slot = slots[hash] else {
            throw ScionicError.notWanted(what: "a chunk")
        }
        guard let at = slot.wantedAt else {
            return nil
        }
        guard UInt64(slot.length) == UInt64(body.count) else {
            throw ScionicError.sizeMismatch(what: "a chunk", expected: UInt64(slot.length), actual: UInt64(body.count))
        }
        slot.wantedAt = nil
        slots[hash] = slot
        return at
    }
    guard let at = claimed else {
        return (hash, nil)
    }
    do {
        try store.put(.chunk, hash, body)
    } catch {
        // Not kept, so it is wanted still.
        slots.with { $0[hash]?.wantedAt = at }
        throw error
    }
    return (hash, at)
}

/// The most bytes of chunk frames that wait to be taken in together. One batch
/// is taken in while the next comes. Batches of 16 MiB, about eight chunks of
/// the default chunking, are taken in sooner after they come than larger ones,
/// and both stay in a processor's cache more often; smaller ones leave too few
/// chunks to share among threads.
private let chunkFramesBytes = 16 << 20

/// The most chunk frames that wait to be taken in together, however short.
private let chunkFramesCount = 1024

/// The least bytes of chunk frames that are worth a thread of their own.
private let chunkBytesByEach = 1 << 20

/// Chunk frames that come one after another, held to be taken in together, so
/// that several threads hash and keep them at once. They are held one after
/// another in one stretch of memory, which serves one batch after another:
/// memory that is used again costs much less than fresh memory, which a system
/// has to find and clear first. It holds room for one batch and the frame that
/// ends it, and no more, whatever the lengths of the frames of the batches
/// before.
final class ChunkFrames {
    /// The frames that are held, and after them the frame that was read last,
    /// until it is held or taken out.
    private var memory: [UInt8] = []
    /// Where each frame that is held ends in `memory`.
    private var ends: [Int] = []
    private var expected: [Arrived?] = []
    private var offsets: [UInt64] = []
    private let cores = processorCount()

    /// How many bytes the frames that are held take.
    private var heldBytes: Int {
        ends.last ?? 0
    }

    /// How many frames are held.
    var count: Int {
        ends.count
    }

    /// How many bytes of memory this holds for frames.
    var memoryHeld: Int {
        memory.capacity
    }

    /// The room that a batch is held in: the most bytes of a batch, and the
    /// frame that ends it.
    static let room = chunkFramesBytes + Scionic.maxChunkBytes + 1

    /// Takes room for a whole batch and the frame that ends it, once: memory
    /// that grew a step at a time would be moved, and fresh memory taken, at
    /// every step. Room that is not used is not touched.
    private func makeRoom() {
        if memory.capacity < Self.room {
            memory.reserveCapacity(Self.room)
        }
    }

    /// Reads what comes next on `source`, as `readNext` does: a frame is read
    /// after the frames that are held, and is held only once `hold` is called.
    func readNext(_ source: any ByteSource, limit: Int) throws -> Next {
        makeRoom()
        memory.removeSubrange(heldBytes...)
        return try readNextOnto(source, limit: limit, frames: &memory)
    }

    /// Whether the frame that was read last is a chunk's.
    var nextIsChunk: Bool {
        heldBytes < memory.count && memory[heldBytes] == FrameTag.chunk
    }

    /// Byte length of the frame that was read last, before it is held or taken.
    var nextFrameLength: Int {
        memory.count - heldBytes
    }

    /// Moves the frame that was read last into `frame`, which is emptied first.
    func takeNext(_ frame: inout [UInt8]) {
        frame.removeAll(keepingCapacity: true)
        frame.append(contentsOf: memory[heldBytes...])
        memory.removeSubrange(heldBytes...)
    }

    /// Holds the frame that was read last. It has to be `expected`, when that
    /// is given.
    func hold(_ expected: Arrived?) {
        holdAt(expected, offset: 0)
    }

    func holdAt(_ expected: Arrived?, offset: UInt64) {
        ends.append(memory.count)
        self.expected.append(expected)
        offsets.append(offset)
    }

    /// Holds a copy of `frame`, which is lent for the call only.
    func holdCopy(_ frame: UnsafeRawBufferPointer, _ expected: Arrived?) {
        makeRoom()
        memory.removeSubrange(heldBytes...)
        memory.append(contentsOf: frame)
        hold(expected)
    }

    /// Whether enough frames are held to take them in now.
    var full: Bool {
        heldBytes >= chunkFramesBytes || ends.count >= chunkFramesCount
    }

    /// Takes the frames that are held into `intake`, and holds none after. With
    /// none held, the intake is not asked anything: an intake that failed has
    /// given its failure already.
    func takeIn(_ intake: Intake) throws {
        if ends.isEmpty {
            return
        }
        defer {
            memory.removeAll(keepingCapacity: true)
            ends.removeAll(keepingCapacity: true)
            expected.removeAll(keepingCapacity: true)
            offsets.removeAll(keepingCapacity: true)
        }
        var start = 0
        let frames = ends.map { end -> ArraySlice<UInt8> in
            defer { start = end }
            return memory[start..<end]
        }
        try intake.acceptChunks(frames, expected, offsets, workers: min(cores, heldBytes / chunkBytesByEach + 1))
    }
}

/// Chunk frames that are taken in by other threads while more come: one batch
/// is held while the one before it is taken in. Anything else that is done
/// with the intake waits until every frame before it is in, so the frames are
/// taken in in their order, and the error is that of the first frame that is
/// refused or cannot be kept. At most two batches are held.
final class TakingIn {
    /// A batch of chunk frames that another thread takes in, and what became
    /// of it.
    private final class Away: @unchecked Sendable {
        let frames: ChunkFrames
        let done = DispatchSemaphore(value: 0)
        var taken: Result<Void, any Error> = .success(())

        init(_ frames: ChunkFrames) {
            self.frames = frames
        }
    }

    private let intake: Intake
    /// The frames that are held now.
    private var held = ChunkFrames()
    /// The frames the next batch is held in, while no batch is away.
    private var spare: ChunkFrames? = ChunkFrames()
    private var away: Away?
    /// A batch that was away failed, and its failure was given.
    private var gone = false
    /// One batch at a time is taken in here, on a thread that the queue has of
    /// its own, so that no batch waits for a thread.
    private let queue = DispatchQueue(label: "scionic.taking-in")

    init(_ intake: Intake) {
        self.intake = intake
    }

    /// Reads what comes next on `source`, as `ChunkFrames.readNext` does.
    func readNext(_ source: any ByteSource, limit: Int) throws -> Next {
        try held.readNext(source, limit: limit)
    }

    /// Moves the frame that was read last into `frame`, as
    /// `ChunkFrames.takeNext` does.
    func takeNext(_ frame: inout [UInt8]) {
        held.takeNext(&frame)
    }

    /// Whether the frame that was read last is a chunk's.
    var nextIsChunk: Bool {
        held.nextIsChunk
    }

    /// Byte length of the frame that was read last, before it is held or taken.
    var nextFrameLength: Int {
        held.nextFrameLength
    }

    /// Holds the frame that was read last at `offset`, as `ChunkFrames.holdAt` does.
    func holdAt(_ expected: Arrived?, offset: UInt64) throws {
        held.holdAt(expected, offset: offset)
        try handOverWhenFull()
    }

    /// Holds a copy of `frame`, which is lent for the call only.
    func holdCopy(_ frame: UnsafeRawBufferPointer, _ expected: Arrived?) throws {
        held.holdCopy(frame, expected)
        try handOverWhenFull()
    }

    /// Once enough frames are held, hands them to another thread to take in,
    /// as soon as the batch before them is in.
    private func handOverWhenFull() throws {
        guard held.full else {
            return
        }
        try back()
        guard let next = spare else {
            throw ScionicError.invariant("a batch was handed over with none to hold the next")
        }
        let batch = Away(held)
        held = next
        spare = nil
        let intake = Unchecked(self.intake)
        queue.async {
            batch.taken = Result { try batch.frames.takeIn(intake.value) }
            batch.done.signal()
        }
        away = batch
    }

    /// Waits until the batch that another thread takes in is in, and keeps its
    /// frames to hold the next batch in. Its failure is given here, once.
    private func back() throws {
        if gone {
            throw ScionicError.intakeFailed
        }
        guard let batch = away else {
            return
        }
        batch.done.wait()
        away = nil
        spare = batch.frames
        if case let .failure(error) = batch.taken {
            gone = true
            throw error
        }
    }

    /// The intake, once every frame held is in.
    func settled() throws -> Intake {
        try back()
        try held.takeIn(intake)
        return intake
    }

    /// Takes in every frame that is held, and gives the failure of the first
    /// that is refused or cannot be kept. A failure that was given already is
    /// not given again.
    func finish() throws {
        if gone {
            return
        }
        _ = try settled()
    }
}

/// Checks a whole tree that a store holds: every list, every chunk's bytes, the
/// depth of its folders and the totals in its record. It is the same set of
/// checks that a tree goes through when it is taken in.
///
/// The lists are checked first. Then every chunk is hashed again, several at
/// once, and last, when that is asked for, every file is chunked again.
public func verify(_ store: any Store, _ root: Root, options: VerifyOptions = VerifyOptions()) throws -> Summary {
    let mode = Mode(
        rechunk: options.rechunk,
        discard: options.discardDamaged,
        threads: options.workers,
        allowFixed: options.allowFixedChunking
    )
    let intake = try Intake(store: store, root: root, mode: mode)
    try intake.rehashHeld(workers: options.workers)
    try intake.rechunkHeld()
    return try intake.finish()
}
