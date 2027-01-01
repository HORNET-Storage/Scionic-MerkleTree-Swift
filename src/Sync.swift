// Syncing by file hash and chunk number.
//
// * A `Responder` answers a receiver's requests from a store.
// * `fetch` takes a whole tree from a peer into a store, from the top down, and
//   skips whatever the store holds already.
// * A `Remote` reads parts of a tree straight from a peer: one name in a
//   folder, a branch of entries, or a stretch of a file's bytes. It needs no
//   store, and takes nothing but the parts it is asked for.
// * `exportBundle` and `importBundle` carry a whole tree as one stream of
//   frames.
// * `serve` answers requests on a connection, and a `StreamPeer` asks them
//   there.
//
// Nothing is compared between the two sides. The receiver walks down from the
// root it trusts, and every answer is checked as it arrives against a hash that
// is already checked. An answer that is forged, that belongs somewhere else, or
// that was not asked for is refused. With each request goes the longest frame
// that can answer it, so a peer cannot make a receiver set aside more memory
// than the tree it trusts calls for.

/// The most requests `fetch` sends before it looks at what is still wanted.
private let requestsPerRound = 64

/// The most items of a list that one answer shows.
private let maxBranchItems: UInt64 = 16_384

/// The most chunks that one answer sends.
private let maxChunksPerAnswer: UInt64 = 256

/// The bytes of a branch's frame that are there whatever it shows: its first
/// byte, the hash algorithm byte, the list's count, the branch's start, how
/// many items it shows, and how many nodes it carries.
private let branchFixedBytes = 24



/// The most lists of one kind that a responder keeps, however short.
private let recentLists = 64

/// How many bytes of requests `serve` takes off a connection at once: more than
/// an asker may send ahead.
private let serveBufferBytes = 2 * Scionic.requestsAheadBytes

extension Scionic {
    /// How many bytes of requests a `StreamPeer` sends ahead of their answers,
    /// and the most that it may be told to. It is small on purpose. The other
    /// end answers one request before it reads the next, so requests that are
    /// sent ahead wait in the connection, and a connection that could not hold
    /// them would leave both ends waiting for each other. A connection over a
    /// network holds this much, and `serve` takes this much off a connection
    /// that holds nothing.
    public static let requestsAheadBytes = 2048
}

private func peerError(_ detail: String) -> ScionicError {
    .peer(detail)
}

private let otherKind = ScionicError.notWanted(what: "an answer of another kind than was asked for")
private let tooMuch = ScionicError.notWanted(what: "more than was asked for")

/// Refuses a frame that is longer than its asker takes.
private func within(_ limit: Int, _ frame: UnsafeRawBufferPointer) throws {
    if frame.count > limit {
        throw ScionicError.limitExceeded(what: "a frame", limit: UInt64(max(limit, 0)), requested: UInt64(frame.count))
    }
}

/// `count` times `each`, and `more` on top, or the largest Int where that does
/// not fit.
private func timesPlus(_ count: UInt64, _ each: Int, _ more: Int) -> Int {
    if count > UInt64(Int.max - more) / UInt64(each) {
        return Int.max
    }
    return Int(count) * each + more
}

/// The longest frame that shows `entries` entries of a folder.
func folderBranchLimit(_ alg: HashAlg, _ entries: UInt64) -> Int {
    timesPlus(entries, alg.maxEntryBytes, branchFixedBytes + Scionic.maxCarriedNodes * (alg.digestLen + 10 + Scionic.maxNameBytes))
}

/// The longest frame that shows `items` items of a file's list.
func fileBranchLimit(_ alg: HashAlg, _ items: UInt64) -> Int {
    timesPlus(items, alg.listItemBytes, branchFixedBytes + Scionic.maxCarriedNodes * (alg.digestLen + 8))
}

/// The most chunks `fetchFile` asks for in one request.
private let fileChunksPerRequest: UInt32 = 64

/// The most chunks that `length` bytes of a file can lie in. All of them but the
/// first and the last lie in the stretch whole, and no chunk but a file's last is
/// shorter than the tree's way of chunking allows.
func mostChunksIn(_ chunking: Chunking, _ length: UInt64) -> UInt64 {
    let shortest: UInt64
    switch chunking.mode {
    case .fastCDCv1: shortest = UInt64(FastCDC.minSize + 1)
    case .fastCDC256kV1: shortest = UInt64(FastCDC.minSize256k + 1)
    case let .fixed(size): shortest = UInt64(size)
    }
    let (sum, overflow) = (length / shortest).addingReportingOverflow(2)
    return min(overflow ? UInt64.max : sum, Scionic.maxListItems)
}

// MARK: - Peers

/// A request as it is sent, with the longest frame that its asker takes in
/// answer.
public struct Asked: Hashable, Sendable {
    public var request: [UInt8]
    public var limit: Int

    public init(request: [UInt8], limit: Int) {
        self.request = request
        self.limit = limit
    }
}

/// Something that answers requests: a connection to another machine, or a
/// `Responder` in this one. A peer is used by one thread at a time.
public protocol Peer: AnyObject {
    /// Sends one request, and hands each frame of the answer to `onFrame` in
    /// the order the frames come, lent for that call only. An error from
    /// `onFrame` ends the answer, and is what `ask` throws.
    ///
    /// `limit` is the longest frame the asker takes in answer. A frame that is
    /// longer is an error, and a peer on a connection refuses it by its length,
    /// before any of it is read.
    func ask(_ request: [UInt8], limit: Int, onFrame: (UnsafeRawBufferPointer) throws -> Void) throws

    /// Sends several requests, each with its limit, and hands each frame to
    /// `onFrame` with the place of the request that it answers, lent for that
    /// call only. Answers come in the order of the requests.
    ///
    /// Unless a peer says otherwise, this asks one at a time. A peer on a
    /// connection sends requests ahead of their answers, and saves the waiting
    /// between them.
    func askAll(_ requests: [Asked], onFrame: (Int, UnsafeRawBufferPointer) throws -> Void) throws
}

extension Peer {
    public func askAll(_ requests: [Asked], onFrame: (Int, UnsafeRawBufferPointer) throws -> Void) throws {
        for (place, asked) in requests.enumerated() {
            try ask(asked.request, limit: asked.limit) { try onFrame(place, $0) }
        }
    }
}

// MARK: - Answering

/// The lists that were used last. Reading a list from the store and hashing it
/// takes a pass over the whole of it, so a list that was asked about is kept
/// for the next request. Lists are weighed by their estimated decoded byte
/// size, and the ones used longest ago go first.
private struct Recent<Value> {
    private var kept: [(hash: Hash, value: Value, bytes: UInt64)] = []

    mutating func get(_ hash: Hash) -> Value? {
        guard let at = kept.firstIndex(where: { $0.hash == hash }) else {
            return nil
        }
        let found = kept.remove(at: at)
        kept.append(found)
        return found.value
    }

    /// Keeps `value`, and lets go of older ones while the estimated decoded
    /// size exceeds `most` bytes or too many lists are kept. The newest one
    /// always stays.
    mutating func keep(_ hash: Hash, _ value: Value, bytes: UInt64, most: UInt64) {
        kept.removeAll { $0.hash == hash }
        kept.append((hash, value, max(bytes, 1)))
        var total = kept.reduce(UInt64(0)) { saturatingAddU64($0, $1.bytes) }
        while kept.count > 1 && (total > most || kept.count > recentLists) {
            total = saturatingSubtractU64(total, kept.removeFirst().bytes)
        }
    }
}

/// Answers requests from a store.
///
/// It answers for whatever the store holds, by hash. It gives what it has and
/// says so when it has nothing: a receiver never has to trust it, because a
/// receiver checks every answer.
///
/// One responder serves many threads at once.
public final class Responder: Peer, @unchecked Sendable {
    private let store: any Store
    /// Approximate decoded bytes of lists kept between requests, for each kind.
    private let recent: UInt64
    /// Whether a peer is told which chunks of a file are held here.
    private let have: Bool
    /// The files whose lists were read last.
    private let lists = Shared(Recent<FileList>())
    /// The files and the folders whose trees were built last. Showing a part
    /// of a long list needs its tree.
    private let files = Shared(Recent<OpenFile>())
    private let folders = Shared(Recent<OpenFolder>())
    /// The frame that the last chunk was sent in, filled again for the next.
    private let spareFrame = Shared<[UInt8]?>(nil)
    /// Reads the chunks of an answer ahead of sending them, into frames that
    /// are filled again for the next answer.
    private let spareAhead = Shared<ChunksAhead?>(nil)
    private let threads: Int

    /// A responder for what `store` holds.
    ///
    /// `recent` is the approximate decoded bytes of lists kept between
    /// requests, for each of the three kinds: files' lists, files' trees and
    /// folders' trees. A list that is not kept is read from the store and
    /// hashed again when it is next asked about, which takes a pass over the
    /// whole of it. The list that was used last is kept whatever its size.
    /// Defaults to 64 MiB.
    ///
    /// `have` is whether a peer is told which chunks of a file are held here.
    /// Telling takes a look into the store for every chunk of the file, so a
    /// responder that serves strangers may leave it off. It then answers such a
    /// request as it does for a file it does not hold.
    ///
    /// `threads` is how many threads read the chunks of one answer from the
    /// store, ahead of sending them: 1 is the thread that answers alone, and
    /// zero, the default, is one for each core. Several are worth it when
    /// reading a chunk takes longer than sending it, as from a disk to a fast
    /// receiver. With several, a responder keeps up to 64 MiB of memory between
    /// answers, to read the chunks of the next one into. A responder that serves
    /// many peers at once may give each answer one thread, which keeps memory
    /// for one chunk.
    public init(_ store: any Store, recent: UInt64 = 64 << 20, have: Bool = true, threads: Int = 0) {
        self.store = store
        self.recent = recent
        self.have = have
        self.threads = threads
    }

    private func fileList(_ file: Hash) throws -> FileList? {
        if let list = lists.with({ $0.get(file) }) {
            return list
        }
        if let open = files.with({ $0.get(file) }) {
            return open.list
        }
        guard let bytes = try store.get(.fileList, file) else {
            return nil
        }
        guard let list = try? FileList(decoding: bytes, alg: file.alg), list.hash == file else {
            throw damaged("a stored file's list", file)
        }
        let most = recent
        lists.with { $0.keep(file, list, bytes: list.estimatedBytes, most: most) }
        return list
    }

    private func openFile(_ file: Hash) throws -> OpenFile? {
        if let open = files.with({ $0.get(file) }) {
            return open
        }
        // Looked up on its own: the lock is let go before the list is hashed,
        // so that other threads are not kept waiting.
        let listed = lists.with { $0.get(file) }
        let open: OpenFile
        if let listed {
            open = try OpenFile(listed)
        } else {
            guard let bytes = try store.get(.fileList, file) else {
                return nil
            }
            // Read and hashed once, for the list and for its tree.
            guard let decoded = try? OpenFile(decoding: bytes, alg: file.alg), decoded.list.hash == file else {
                throw damaged("a stored file's list", file)
            }
            open = decoded
        }
        let most = recent
        files.with { $0.keep(file, open, bytes: open.estimatedBytes, most: most) }
        return open
    }

    private func openFolder(_ folder: Hash) throws -> OpenFolder? {
        if let open = folders.with({ $0.get(folder) }) {
            return open
        }
        guard let bytes = try store.get(.folderList, folder) else {
            return nil
        }
        guard let open = try? OpenFolder(decoding: bytes, alg: folder.alg), open.list.hash == folder else {
            throw damaged("a stored folder's list", folder)
        }
        let most = recent
        folders.with { $0.keep(folder, open, bytes: open.estimatedBytes, most: most) }
        return open
    }

    /// Hands `body` a frame to send chunks in, and keeps it for the next answer
    /// once `body` is done. Memory that is used again costs much less than fresh
    /// memory for every chunk, which a system has to find and clear first. A
    /// thread that finds the frame in use, by another thread or by an answer
    /// that this one is still giving, is given a frame of its own.
    private func withFrame(_ body: (inout [UInt8]) throws -> Void) rethrows {
        // Taken out of its place, so that this is the frame's only owner, and
        // filling it again needs no new memory.
        var frame = spareFrame.with { kept -> [UInt8] in
            defer { kept = nil }
            return kept ?? []
        }
        defer {
            spareFrame.with { kept in
                if kept == nil {
                    kept = frame
                }
            }
        }
        try body(&frame)
    }

    /// Hands `body` what reads the chunks of an answer ahead of sending them,
    /// and keeps it for the next answer once `body` is done. As with
    /// `withFrame`, a thread that finds it in use is given one of its own.
    private func withAhead(_ body: (ChunksAhead) throws -> Void) rethrows {
        let ahead = spareAhead.with { kept -> ChunksAhead in
            defer { kept = nil }
            return kept ?? ChunksAhead(threads: threads)
        }
        defer {
            spareAhead.with { kept in
                if kept == nil {
                    kept = ahead
                }
            }
        }
        try body(ahead)
    }

    /// Answers one request. Each frame of the answer is handed to `onFrame`,
    /// lent for that call only. An empty, overlong, or malformed known request
    /// is an error. An unknown request tag within `Scionic.maxRequestBytes` is
    /// answered with `Refusal.notSupported`. A request for something the store
    /// does not hold is answered with `Refusal.notHeld`.
    public func answer(_ request: [UInt8], onFrame: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let tag = request.first else {
            throw invalid("a request is empty")
        }
        guard request.count <= Scionic.maxRequestBytes else {
            throw ScionicError.limitExceeded(
                what: "a request",
                limit: UInt64(Scionic.maxRequestBytes),
                requested: UInt64(request.count)
            )
        }
        if !isKnownRequestTag(tag) {
            return try refusedFrame(.notSupported).withUnsafeBytes(onFrame)
        }
        let request = try Request(decoding: request)
        switch request {
        case let .chunk(chunk):
            try withFrame { frame in
                let held = try lent(store, .chunk, chunk) { refill(&frame, $0) }
                try (held ? frame : refusedFrame(.notHeld)).withUnsafeBytes(onFrame)
            }
        case let .chunks(file, start, count):
            guard let list = try fileList(file) else {
                return try refusedFrame(.notHeld).withUnsafeBytes(onFrame)
            }
            if start >= list.count {
                return try refusedFrame(.outOfRange).withUnsafeBytes(onFrame)
            }
            let end = min(list.count, start + min(UInt64(count), maxChunksPerAnswer))
            // The chunks are read ahead, several at once, and sent in their
            // order, each lent to `onFrame` from where it was read. A chunk
            // that the store holds with another length than the list gives
            // cannot be it, and is refused as one that is not held.
            let notHeld = refusedFrame(.notHeld)
            try withAhead { ahead in
                try ahead.frames(store, list.items[Int(start)..<Int(end)]) { frame in
                    if let frame {
                        try onFrame(frame)
                    } else {
                        try notHeld.withUnsafeBytes(onFrame)
                    }
                }
            }
        default:
            try oneFrame(request).withUnsafeBytes(onFrame)
        }
    }

    /// The one frame that answers `request`, which asks neither for one chunk
    /// nor for several.
    private func oneFrame(_ request: Request) throws -> [UInt8] {
        let notHeld = refusedFrame(.notHeld)
        let outOfRange = refusedFrame(.outOfRange)
        switch request {
        case let .record(root):
            return try store.get(.record, root.hash) ?? notHeld
        case let .folder(folder):
            return try store.get(.folderList, folder).map(folderListFrame) ?? notHeld
        case let .file(file):
            return try store.get(.fileList, file).map(fileListFrame) ?? notHeld
        case let .folderBranch(folder, start, count):
            guard let open = try openFolder(folder) else {
                return notHeld
            }
            let total = open.list.count
            if total == 0 {
                return folderBranchFrame(.empty(folder.alg))
            }
            if start >= total {
                return outOfRange
            }
            let end = min(total, start + min(UInt64(count), maxBranchItems))
            return folderBranchFrame(try open.open(start: start, end: end))
        case let .folderName(folder, name):
            guard let open = try openFolder(folder) else {
                return notHeld
            }
            return folderBranchFrame(try open.openName(bytes: name))
        case let .fileBranch(file, start, count):
            guard let open = try openFile(file) else {
                return notHeld
            }
            let total = open.list.count
            if start >= total {
                return outOfRange
            }
            let end = min(total, start + min(UInt64(count), maxBranchItems))
            return fileBranchFrame(try open.open(start: start, end: end))
        case let .fileBytes(file, offset, length):
            guard let open = try openFile(file) else {
                return notHeld
            }
            let size = open.list.size
            if offset >= size {
                return outOfRange
            }
            let (first, after) = try open.chunksFor(offset: offset, length: min(length, size - offset))
            return fileBranchFrame(try open.open(start: first, end: min(after, first + maxBranchItems)))
        case let .have(file):
            guard have, let list = try fileList(file) else {
                return notHeld
            }
            var map = try HaveMap(count: list.count)
            for (number, item) in list.items.enumerated() {
                if try store.has(.chunk, item.hash) {
                    try map.set(UInt64(number))
                }
            }
            return haveFrame(map)
        case .chunk, .chunks:
            throw ScionicError.invariant("a request for chunks was answered as one frame")
        }
    }

    public func ask(_ request: [UInt8], limit: Int, onFrame: (UnsafeRawBufferPointer) throws -> Void) throws {
        try answer(request) { frame in
            try within(limit, frame)
            try onFrame(frame)
        }
    }
}

/// Fills `frame` with the frame of a chunk, from its start.
private func refill(_ frame: inout [UInt8], _ chunk: UnsafeRawBufferPointer) {
    frame.removeAll(keepingCapacity: true)
    frame.append(FrameTag.chunk)
    frame.append(contentsOf: chunk)
}

/// Asks for one frame. A refusal, no frame and more than one frame are errors.
private func askOne(_ peer: any Peer, _ request: Request, limit: Int) throws -> [UInt8] {
    var answer: [UInt8]?
    try peer.ask(request.encode(), limit: limit) { frame in
        if answer != nil {
            throw tooMuch
        }
        answer = Array(frame)
    }
    guard let frame = answer else {
        throw peerError("gave no answer")
    }
    if frame.first == FrameTag.refused {
        switch try Frame(decoding: frame) {
        case .refused(.outOfRange):
            throw peerError("says that what was asked for lies outside the list or the file")
        case .refused(.notSupported):
            throw peerError("does not support what was asked for")
        default:
            throw peerError("does not hold what was asked for")
        }
    }
    return frame
}

// MARK: - Fetching

/// Takes the whole tree with this root from a peer into a store.
///
/// It goes from the top down: the record, then each folder's entries and each
/// file's list, then the chunks, by their file and their numbers in it.
/// Whatever the store holds already is skipped by its hash, be it a chunk, a
/// file or a whole folder, and wherever it came from. Every answer has to be
/// exactly what was asked for, and is checked before it is kept.
///
/// A fetch that fails can be started again: it goes on from what the store
/// holds.
@discardableResult
public func fetch(_ store: any Store, _ root: Root, from peer: any Peer, options: IntakeOptions = IntakeOptions()) throws -> Summary {
    let intake = try Intake(store: store, root: root, options: options)
    // Chunks that come one after another are held, and taken in together by
    // several threads while the next ones come.
    let taking = TakingIn(intake)
    while true {
        let requests = intake.requests(limit: requestsPerRound)
        if requests.isEmpty {
            break
        }
        // What each answer has to be is settled before anything is sent.
        // Nothing that comes in one round changes it: a round asks for each
        // thing once.
        let expected = requests.map { intake.expected($0) }
        let asks = requests.map { Asked(request: $0.encode(), limit: intake.answerLimit($0)) }
        var taken = [Int](repeating: 0, count: requests.count)
        var refused = [Bool](repeating: false, count: requests.count)
        let asked = Result<Void, any Error> {
            try peer.askAll(asks) { place, frame in
                guard requests.indices.contains(place) else {
                    throw peerError("answered a request that was not sent")
                }
                if refused[place] {
                    throw peerError("sent more after it refused")
                }
                if frame.first == FrameTag.refused {
                    _ = try Frame(decoding: Array(frame))
                    refused[place] = true
                    return
                }
                guard taken[place] < expected[place].count else {
                    throw tooMuch
                }
                let wanted = expected[place][taken[place]]
                if case .chunk = wanted, frame.first == FrameTag.chunk {
                    try taking.holdCopy(frame, wanted)
                } else {
                    // What came before is taken in first.
                    _ = try taking.settled().accept(Array(frame), expected: wanted)
                }
                taken[place] += 1
            }
        }
        // What came before a failure is taken in first, and its own failure is
        // the one given.
        try taking.finish()
        try asked.get()
        if taken.contains(0) {
            throw peerError("does not hold what the tree needs")
        }
    }
    return try intake.finish()
}

/// Fetches one file and all of its missing chunks from a peer into `store`,
/// given only the file's `Target` and its `Chunking` mode.
///
/// This is designed for workflows where an outer protocol (such as Nostr
/// Negentropy or a folder lookup) already knows which file targets are wanted
/// and needs verified chunk-level transfer without walking a full tree.
/// Chunks already held in `store` are skipped by hash, and every list and chunk
/// is verified before it is stored.
@discardableResult
public func fetchFile(
    _ store: any Store,
    _ file: Target,
    chunking: Chunking = .fastCDCv1,
    from peer: any Peer,
    options: IntakeOptions = IntakeOptions()
) throws -> FileList {
    try file.require(.file)
    if !options.allowFixedChunking && !chunking.isContentDefined {
        throw invalid("fixed chunking is for tests and is not enabled")
    }

    // 1. Obtain and verify the FileList from the store or peer.
    var held: FileList?
    do {
        held = try loadFile(store, file)
    } catch ScionicError.corrupt {
        try store.remove(.fileList, file.hash)
    }
    let list: FileList
    var fetched: ArraySlice<UInt8>?
    if let held {
        try held.checkChunking(chunking)
        list = held
    } else {
        (list, fetched) = try fetchFileList(file, chunking: chunking, from: peer)
    }

    // 2. Determine which unique chunks are missing from `store`.
    var seen: [Hash: UInt32] = [:]
    var missing: [(index: UInt64, item: ChunkRef)] = []
    for (index, item) in list.items.enumerated() {
        if let knownLen = seen[item.hash] {
            guard knownLen == item.length else {
                throw ScionicError.sizeMismatch(
                    what: "a chunk that is listed with two lengths",
                    expected: UInt64(knownLen),
                    actual: UInt64(item.length)
                )
            }
            continue
        }
        seen[item.hash] = item.length
        guard let heldSize = try store.size(.chunk, item.hash) else {
            missing.append((UInt64(index), item))
            continue
        }
        if heldSize == UInt64(item.length) {
            continue
        }
        guard let bytes = try store.get(.chunk, item.hash) else {
            missing.append((UInt64(index), item))
            continue
        }
        if Hash.of(item.alg, bytes) == item.hash {
            throw ScionicError.sizeMismatch(
                what: "a held chunk",
                expected: UInt64(item.length),
                actual: heldSize
            )
        }
        try store.remove(.chunk, item.hash)
        missing.append((UInt64(index), item))
    }

    // The list has passed its last check, so now it may be kept.
    if let fetched {
        try store.put(.fileList, file.hash, fetched)
    }

    // 3. Fetch missing chunks in pipelined contiguous ranges, verifying every
    //    chunk against the verified FileList before storing it.
    //    `retry` stores leftover items from partial answers in reverse order so
    //    the lowest chunk index is at `retry.last` (O(1) pop-front and prepend).
    var head = 0
    var retry: [(index: UInt64, item: ChunkRef)] = []
    while !retry.isEmpty || head < missing.count {
        var runs: [(start: UInt64, items: [ChunkRef])] = []
        while runs.count < requestsPerRound {
            let first: (index: UInt64, item: ChunkRef)
            if let pair = retry.popLast() {
                first = pair
            } else if head < missing.count {
                first = missing[head]
                head += 1
            } else {
                break
            }
            let (start, firstItem) = first
            var items = [firstItem]
            while items.count < Int(fileChunksPerRequest) {
                let want = start + UInt64(items.count)
                if let next = retry.last, next.index == want {
                    _ = retry.popLast()
                    items.append(next.item)
                } else if retry.isEmpty && head < missing.count && missing[head].index == want {
                    items.append(missing[head].item)
                    head += 1
                } else {
                    break
                }
            }
            runs.append((start, items))
        }

        let asks = runs.map { start, items -> Asked in
            let req = Request.chunks(file: file.hash, start: start, count: UInt32(items.count))
            let longest = items.map { Int($0.length) }.max() ?? 0
            return Asked(request: req.encode(), limit: max(longest + 1, 2))
        }

        var taken = [Int](repeating: 0, count: runs.count)
        var refused = [Bool](repeating: false, count: runs.count)
        try peer.askAll(asks) { place, frame in
            guard runs.indices.contains(place) else {
                throw peerError("answered a request that was not sent")
            }
            if refused[place] {
                throw peerError("sent more after it refused")
            }
            if frame.first == FrameTag.refused {
                _ = try Frame(decoding: Array(frame))
                refused[place] = true
                return
            }
            guard frame.first == FrameTag.chunk else {
                throw otherKind
            }
            let bytes = UnsafeRawBufferPointer(rebasing: frame[1...])
            guard !bytes.isEmpty, bytes.count <= Scionic.maxChunkBytes else {
                throw invalid("a chunk does not hold 1 byte to 8 MiB")
            }
            let items = runs[place].items
            guard taken[place] < items.count else {
                throw tooMuch
            }
            let item = items[taken[place]]
            try checkChunk(item, bytes, "a chunk")
            try store.put(.chunk, item.hash, bytes)
            taken[place] += 1
        }

        if taken.contains(0) {
            throw peerError("does not hold what the file needs")
        }

        var leftovers: [(index: UInt64, item: ChunkRef)] = []
        for (place, (start, items)) in runs.enumerated() {
            let got = taken[place]
            if got < items.count {
                if refused[place] {
                    throw peerError("does not hold what the file needs")
                }
                for offset in got..<items.count {
                    leftovers.append((start + UInt64(offset), items[offset]))
                }
            }
        }
        if !leftovers.isEmpty {
            retry.append(contentsOf: leftovers.reversed())
        }
    }

    return list
}

/// Asks for a file's list, and gives the bytes that it came as too. The list is
/// not kept here: `fetchFile` still has to hold it against itself and against
/// the chunks that are held.
private func fetchFileList(
    _ file: Target,
    chunking: Chunking,
    from peer: any Peer
) throws -> (list: FileList, body: ArraySlice<UInt8>) {
    let most = min(chunking.countBounds(size: file.size).most, Scionic.maxListItems)
    let limit = max(saturatingAdd(saturatingMultiply(Int(clamping: most), file.alg.listItemBytes), 1), 2)
    let frame = try askOne(peer, .file(file.hash), limit: limit)
    guard case let .fileList(body) = try Frame(decoding: frame) else {
        throw otherKind
    }
    let list = try FileList(decoding: Array(body), alg: file.alg)
    guard list.hash == file.hash else {
        throw ScionicError.hashMismatch(what: "a file's list")
    }
    guard list.size == file.size else {
        throw ScionicError.sizeMismatch(what: "a file's list", expected: file.size, actual: list.size)
    }
    try list.checkChunking(chunking)
    return (list, body)
}

// MARK: - Reading from a peer

/// A branch of a folder's entries, as a peer showed it and as it was checked.
public struct Entries: Hashable, Sendable {
    /// How many entries the folder has in all.
    public let total: UInt64
    /// The place of the first entry here.
    public let start: UInt64
    public let entries: [Entry]
}

/// Reads parts of one tree straight from a peer, with nothing kept.
///
/// It starts from a root that the caller trusts. Each thing it hands back was
/// shown by the peer and checked against that root: an entry by its place in
/// its folder, and bytes by their place in their file.
public final class Remote {
    private let peer: any Peer
    public let root: Root
    public let record: Record

    /// Asks the peer for the record of `root`, and checks it.
    public init(peer: any Peer, root: Root, options: IntakeOptions = IntakeOptions()) throws {
        let frame = try askOne(peer, .record(root), limit: root.alg.maxRecordBytes)
        guard Root.of(alg: root.alg, record: frame) == root else {
            throw ScionicError.hashMismatch(what: "a record")
        }
        let decoded = try Record(decoding: frame)
        guard decoded.alg == root.alg else {
            throw invalid("a record uses another hash algorithm than its root")
        }
        if !options.allowFixedChunking && !decoded.chunking.isContentDefined {
            throw invalid("fixed chunking is for tests and is not enabled")
        }
        self.record = decoded
        self.peer = peer
        self.root = root
    }

    /// What is under `name` in `folder`, or nil when the folder has no such
    /// name. Either answer is proven by the one entry the peer shows.
    public func entry(_ folder: Target, name: String) throws -> Entry? {
        try entry(folder, nameBytes: Array(name.utf8))
    }

    func entry(_ folder: Target, nameBytes name: [UInt8]) throws -> Entry? {
        try checkName(bytes: name)
        try folder.require(.folder)
        try folder.requireAlg(root.alg)
        let frame = try askOne(peer, .folderName(folder: folder.hash, name: name), limit: folderBranchLimit(folder.alg, 1))
        guard case let .folderBranch(branch) = try Frame(decoding: frame) else {
            throw otherKind
        }
        return try branch.check(folder: folder, nameBytes: name)
    }

    /// What is at `path` in the tree: names with `/` between them. One question
    /// is asked for each name on the way.
    public func lookup(_ path: String) throws -> Entry? {
        var current = record.top
        var found: Entry?
        for (foldersPassed, name) in path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).enumerated() {
            let name = Array(name)
            try checkName(bytes: name)
            if current.kind != .folder {
                return nil
            }
            if foldersPassed >= Scionic.maxFolderDepth {
                throw ScionicError.tooDeep(limit: Scionic.maxFolderDepth)
            }
            guard let entry = try entry(current, nameBytes: name) else {
                return nil
            }
            current = entry.target
            found = entry
        }
        return found
    }

    /// Up to `count` entries of a folder, from place `start`. Fewer come back
    /// when the folder ends first, or when the peer gives fewer at a time. An
    /// empty folder gives none.
    public func entries(_ folder: Target, start: UInt64, count: UInt32) throws -> Entries {
        try folder.require(.folder)
        try folder.requireAlg(root.alg)
        let request = Request.folderBranch(folder: folder.hash, start: start, count: count)
        let frame = try askOne(peer, request, limit: folderBranchLimit(folder.alg, UInt64(count)))
        guard case let .folderBranch(branch) = try Frame(decoding: frame) else {
            throw otherKind
        }
        try branch.check(folder: folder)
        if branch.count != 0 && (branch.start != start || UInt64(branch.entries.count) > UInt64(count)) {
            throw ScionicError.notWanted(what: "a branch that was not asked for")
        }
        return Entries(total: branch.count, start: branch.start, entries: branch.entries)
    }

    /// Writes `length` bytes of a file, from byte `offset`, to `sink`.
    ///
    /// The peer shows the branch of the file's list that holds the stretch, and
    /// that proves each chunk's number and the byte it starts at. Then the
    /// chunks are asked for by their numbers, and each is checked against the
    /// list before any of its bytes is written. Nothing else of the file is
    /// taken.
    public func read(_ file: Target, offset: UInt64, length: UInt64, to sink: any ByteSink) throws {
        try file.require(.file)
        try file.requireAlg(root.alg)
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard !overflow, end <= file.size else {
            throw invalid("a stretch of bytes is outside the file")
        }
        let chunking = record.chunking
        var at = offset
        while at < end {
            let request = Request.fileBytes(file: file.hash, offset: at, length: end - at)
            let frame = try askOne(peer, request, limit: fileBranchLimit(file.alg, mostChunksIn(chunking, end - at)))
            guard case let .fileBranch(branch) = try Frame(decoding: frame) else {
                throw otherKind
            }
            let branchStart = try branch.check(file: file, chunking: chunking)
            let items = branch.items
            // The branch has to begin with the chunk that holds the first byte
            // still due, and may not reach past the chunk that holds the last.
            guard let firstItem = items.first else {
                throw ScionicError.notWanted(what: "a branch that does not hold the bytes asked for")
            }
            let beforeLast = items.dropLast().reduce(UInt64(0)) { $0 + UInt64($1.length) }
            let holdsFirst = branchStart <= at && at < branchStart + UInt64(firstItem.length)
            if !holdsFirst || branchStart + beforeLast >= end {
                throw ScionicError.notWanted(what: "a branch that does not hold the bytes asked for")
            }
            let chunks = Request.chunks(file: file.hash, start: branch.start, count: UInt32(clamping: items.count))
            // No chunk that is due is longer than the longest in the branch.
            let longest = items.map { Int($0.length) }.max() ?? 0
            var taken = 0
            var chunkStart = branchStart
            var refused = false
            try peer.ask(chunks.encode(), limit: longest + 1) { frame in
                if refused {
                    throw peerError("sent more after it refused")
                }
                // A chunk's frame is checked where it lies; any other frame is
                // read whole.
                guard frame.first == FrameTag.chunk else {
                    guard case .refused = try Frame(decoding: Array(frame)) else {
                        throw otherKind
                    }
                    refused = true
                    return
                }
                let bytes = UnsafeRawBufferPointer(rebasing: frame[1...])
                guard !bytes.isEmpty, bytes.count <= Scionic.maxChunkBytes else {
                    throw invalid("a chunk does not hold 1 byte to 8 MiB")
                }
                guard taken < items.count else {
                    throw tooMuch
                }
                let item = items[taken]
                try checkChunk(item, bytes, "a chunk")
                let chunkEnd = chunkStart + UInt64(item.length)
                let from = Int(at - chunkStart)
                let to = Int(min(end, chunkEnd) - chunkStart)
                do {
                    try sink.write(UnsafeRawBufferPointer(rebasing: bytes[from..<to]))
                } catch {
                    throw streamFailure(error, "write a file's bytes")
                }
                at = min(end, chunkEnd)
                chunkStart = chunkEnd
                taken += 1
            }
            if taken == 0 {
                throw peerError("does not hold the chunks asked for")
            }
        }
    }

    /// Which chunks of a file the peer says it holds, one bit a chunk. This is
    /// what the peer says about itself: nothing proves it, and a chunk it claims
    /// is still checked when it comes. Only the number of chunks is held to what
    /// the file's size allows.
    public func have(_ file: Target) throws -> HaveMap {
        try file.require(.file)
        try file.requireAlg(root.alg)
        let chunking = record.chunking
        let most = min(chunking.countBounds(size: file.size).most, Scionic.maxListItems)
        let limit = saturatingAdd(Int(clamping: (most + 7) / 8), 9)
        let frame = try askOne(peer, .have(file.hash), limit: limit)
        guard case let .have(map) = try Frame(decoding: frame) else {
            throw otherKind
        }
        try chunking.checkCount(size: file.size, count: map.count)
        return map
    }
}

// MARK: - Bundles

/// Writes a whole tree to `sink` as one deterministic stream: the `SCIONIC\x02`
/// header, the record, every list and chunk once (in preorder depth-first
/// parent-first order), a zero-length end-of-frames sentinel, a sorted
/// fixed-width lookup index, and a 28-byte `SCIONIDX` trailer, then flushes
/// `sink`.
///
/// `importBundle` streams and verifies the bundle sequentially without seeking;
/// `BundleStore` seeks directly into the sorted index for O(log N) random-access
/// reads per lookup without unpacking.
public func exportBundle(_ store: any Store, _ root: Root, to sink: any ByteSink) throws {
    let alg = root.alg
    let record = try recordOf(store, root)
    do {
        try sink.write(Scionic.bundleMagic)
    } catch {
        throw streamFailure(error, "write a bundle")
    }
    var offset = UInt64(Scionic.bundleMagic.count)
    var index: [(tag: UInt8, hash: Hash, offset: UInt64, frameLen: UInt32)] = []

    func advanceOffset(by frameLen: UInt32) throws {
        let (next, overflow) = offset.addingReportingOverflow(4 + UInt64(frameLen))
        if overflow {
            throw ScionicError.sizeOverflow(field: "bundle offset")
        }
        offset = next
    }

    let recordBytes = record.encode()
    guard let recordLen = UInt32(exactly: recordBytes.count) else {
        throw ScionicError.limitExceeded(what: "a frame", limit: UInt64(UInt32.max), requested: UInt64(recordBytes.count))
    }
    try writeFrame(sink, recordBytes)
    index.append((FrameTag.record, root.hash, offset, recordLen))
    try advanceOffset(by: recordLen)

    var files = Set<Hash>()
    var folders = Set<Hash>()
    var chunks = Set<Hash>()
    // A file's chunks are read and checked ahead, several at once, and written
    // in their order.
    let ahead = ChunksAhead()
    var pending = [record.top]
    while let target = pending.popLast() {
        switch target.kind {
        case .folder:
            if !folders.insert(target.hash).inserted {
                continue
            }
            let list = try folderOf(store, target)
            let encoded = list.encode()
            guard let frameLen = UInt32(exactly: UInt64(encoded.count) + 1) else {
                throw ScionicError.limitExceeded(what: "a frame", limit: UInt64(UInt32.max), requested: UInt64(encoded.count) + 1)
            }
            try writeFrame(sink, tag: FrameTag.folderList, body: encoded)
            index.append((FrameTag.folderList, target.hash, offset, frameLen))
            try advanceOffset(by: frameLen)
            pending.append(contentsOf: list.entries.reversed().map(\.target))
        case .file:
            if !files.insert(target.hash).inserted {
                continue
            }
            let list = try fileOf(store, target)
            let encoded = list.encode()
            guard let frameLen = UInt32(exactly: UInt64(encoded.count) + 1) else {
                throw ScionicError.limitExceeded(what: "a frame", limit: UInt64(UInt32.max), requested: UInt64(encoded.count) + 1)
            }
            try writeFrame(sink, tag: FrameTag.fileList, body: encoded)
            index.append((FrameTag.fileList, target.hash, offset, frameLen))
            try advanceOffset(by: frameLen)
            let new = list.items.filter { chunks.insert($0.hash).inserted }
            try ahead.lend(store, new[...]) { place, bytes in
                guard let frameLen = UInt32(exactly: UInt64(bytes.count) + 1) else {
                    throw ScionicError.limitExceeded(what: "a frame", limit: UInt64(UInt32.max), requested: UInt64(bytes.count) + 1)
                }
                try writeFrame(sink, tag: FrameTag.chunk, body: bytes)
                index.append((FrameTag.chunk, new[place].hash, offset, frameLen))
                try advanceOffset(by: frameLen)
            }
        }
    }

    // End-of-frames sentinel (0u32), entry_count (u64 BE), sorted index, and
    // 28-byte trailer.
    try writeEnd(sink)
    let entryCount = UInt64(index.count)
    var countBytes: [UInt8] = []
    countBytes.reserveCapacity(8)
    countBytes.appendU64(entryCount)
    do {
        try sink.write(countBytes)
    } catch {
        throw streamFailure(error, "write a bundle")
    }
    let (indexOffset, idxOverflow) = offset.addingReportingOverflow(12)
    if idxOverflow {
        throw ScionicError.sizeOverflow(field: "bundle offset")
    }

    index.sort { a, b in
        if a.tag != b.tag { return a.tag < b.tag }
        return a.hash < b.hash
    }
    let width = bundleEntryBytes(alg)
    var row: [UInt8] = []
    row.reserveCapacity(width)
    for entry in index {
        row.removeAll(keepingCapacity: true)
        row.append(entry.tag)
        row.append(entry.hash)
        row.appendU64(entry.offset)
        row.appendU32(entry.frameLen)
        do {
            try sink.write(row)
        } catch {
            throw streamFailure(error, "write a bundle index")
        }
    }

    var trailer: [UInt8] = []
    trailer.reserveCapacity(Scionic.bundleTrailerBytes)
    trailer.append(alg.code)
    trailer.append(contentsOf: [0, 0, 0])
    trailer.appendU64(entryCount)
    trailer.appendU64(indexOffset)
    trailer.append(contentsOf: Scionic.bundleIndexMagic)
    do {
        try sink.write(trailer)
    } catch {
        throw streamFailure(error, "write a bundle")
    }
    try flush(sink, "write a bundle")
}

/// Reads a bundle that `exportBundle` wrote, and takes the tree with this root
/// from it into a store. Every frame goes through the same checks as a frame
/// from a peer, and the index and trailer are verified in a single sequential
/// pass without seeking (including full constant-memory verification that every
/// index row matches the streamed frames). A frame for something the store
/// holds already is passed over. A frame that nothing in the tree names is an
/// error. A refused import may leave valid objects verified before the failure
/// in the store.
@discardableResult
public func importBundle(_ store: any Store, _ root: Root, from source: any ByteSource, options: IntakeOptions = IntakeOptions()) throws -> Summary {
    var magic = [UInt8](repeating: 0, count: Scionic.bundleMagic.count)
    let notABundle = invalid("a stream does not start as a bundle does")
    do {
        try magic.withUnsafeMutableBytes { try readExactly(source, $0, endsEarly: notABundle) }
    } catch {
        throw streamFailure(error, "read a bundle")
    }
    guard magic == Scionic.bundleMagic else {
        throw notABundle
    }
    let intake = try Intake(store: store, root: root, options: options)
    intake.enableBundleCheck()
    // Chunks that come one after another are held, and taken in together by
    // several threads while the next ones are read, once the record is in.
    // Each frame is read after the chunk frames that are held, and one more
    // buffer takes every other frame of the bundle.
    let taking = TakingIn(intake)
    var frame: [UInt8] = []
    // What the intake takes changes only when it takes a frame that is not a
    // chunk's, and those are taken here.
    var limit = intake.frameLimit
    var recorded = intake.record != nil
    var offset = UInt64(Scionic.bundleMagic.count)
    var framesSeen: UInt64 = 0
    let read = Result<Void, any Error> {
        reading: while true {
            switch try taking.readNext(source, limit: limit) {
            case .frame:
                let frameOffset = offset
                let frameLen = UInt64(taking.nextFrameLength)
                let (nextOffset, overflow) = offset.addingReportingOverflow(4 + frameLen)
                if overflow {
                    throw ScionicError.sizeOverflow(field: "bundle offset")
                }
                offset = nextOffset
                framesSeen += 1
                if recorded && taking.nextIsChunk {
                    try taking.holdAt(nil, offset: frameOffset)
                } else {
                    // The frame is taken out first, and what came before it is taken
                    // in before it.
                    taking.takeNext(&frame)
                    let intake = try taking.settled()
                    _ = try intake.acceptAt(frame, offset: frameOffset)
                    limit = intake.frameLimit
                    recorded = intake.record != nil
                }
            case .end:
                break reading
            case .closed:
                throw invalid("a bundle ended before its index")
            }
        }
    }
    // What came before a failure is taken in first, and its own failure is the
    // one given.
    try taking.finish()
    try read.get()
    guard var bundleCheck = intake.takeBundleCheck() else {
        throw ScionicError.invariant("bundle stream check missing after import")
    }
    let summary = try intake.finish()
    try verifyStreamBundleFooter(
        source,
        root: root,
        summary: summary,
        framesEnd: offset,
        framesSeen: framesSeen,
        bundleCheck: &bundleCheck
    )
    return summary
}

private func readBundleExact(_ source: any ByteSource, _ buf: inout [UInt8]) throws {
    let cutShort = invalid("a bundle index or trailer is cut short")
    do {
        try buf.withUnsafeMutableBytes { try readExactly(source, $0, endsEarly: cutShort) }
    } catch {
        throw streamFailure(error, "read a bundle index")
    }
}

/// Validates the sorted bundle index and 28-byte trailer in O(1) memory on a
/// streaming reader positioned immediately after the `0u32` sentinel, proving
/// that every index entry matches the streamed frames.
private func verifyStreamBundleFooter(
    _ source: any ByteSource,
    root: Root,
    summary: Summary,
    framesEnd: UInt64,
    framesSeen: UInt64,
    bundleCheck: inout BundleStreamCheck
) throws {
    let alg = root.alg
    let dlen = alg.digestLen
    let (s1, o1) = UInt64(1).addingReportingOverflow(summary.folders)
    let (s2, o2) = s1.addingReportingOverflow(summary.files)
    let (expectedEntries, o3) = s2.addingReportingOverflow(summary.record.totals.chunks)
    if o1 || o2 || o3 {
        throw ScionicError.sizeOverflow(field: "bundle entries")
    }

    var countBytes = [UInt8](repeating: 0, count: 8)
    try readBundleExact(source, &countBytes)
    let entryCount = UInt64(countBytes[0]) << 56
        | UInt64(countBytes[1]) << 48
        | UInt64(countBytes[2]) << 40
        | UInt64(countBytes[3]) << 32
        | UInt64(countBytes[4]) << 24
        | UInt64(countBytes[5]) << 16
        | UInt64(countBytes[6]) << 8
        | UInt64(countBytes[7])
    guard entryCount == expectedEntries,
          entryCount <= framesSeen,
          bundleCheck.uniqueFrames == expectedEntries else {
        throw invalid("a bundle index entry count does not match the tree")
    }

    let width = bundleEntryBytes(alg)
    let rootDigest = root.hash.bytes
    var raw = [UInt8](repeating: 0, count: width)
    var prevTag: UInt8 = 0
    var prevDigest = [UInt8](repeating: 0, count: dlen)
    for idx in 0..<entryCount {
        try readBundleExact(source, &raw)
        let tag = raw[0]
        let digest = Array(raw[1..<(1 + dlen)])
        let offPos = 1 + dlen
        let frameOffset = UInt64(raw[offPos]) << 56
            | UInt64(raw[offPos + 1]) << 48
            | UInt64(raw[offPos + 2]) << 40
            | UInt64(raw[offPos + 3]) << 32
            | UInt64(raw[offPos + 4]) << 24
            | UInt64(raw[offPos + 5]) << 16
            | UInt64(raw[offPos + 6]) << 8
            | UInt64(raw[offPos + 7])
        let lenPos = offPos + 8
        let frameLen = UInt32(raw[lenPos]) << 24
            | UInt32(raw[lenPos + 1]) << 16
            | UInt32(raw[lenPos + 2]) << 8
            | UInt32(raw[lenPos + 3])
        try validateFrameBounds(
            alg: alg,
            framesEnd: framesEnd,
            listBytes: summary.record.totals.listBytes,
            tag: tag,
            frameOffset: frameOffset,
            frameLen: frameLen
        )
        if idx == 0 {
            guard tag == FrameTag.record,
                  frameOffset == UInt64(Scionic.bundleMagic.count),
                  frameLen == bundleCheck.recordFrameLen,
                  digest == rootDigest else {
                throw invalid("a bundle index must begin with the tree record at offset 8")
            }
        } else {
            if tag == FrameTag.record {
                throw invalid("a bundle index holds more than one record")
            }
            if tag < prevTag || (tag == prevTag && !bytesLess(prevDigest, digest)) {
                throw invalid("a bundle index is not strictly sorted by kind and digest")
            }
        }
        raw.withUnsafeBytes { rawBuf in
            bundleCheck.subIndex(
                tag: tag,
                digest: UnsafeRawBufferPointer(rebasing: rawBuf[1..<(1 + dlen)]),
                offset: frameOffset,
                frameLen: frameLen
            )
        }
        prevTag = tag
        prevDigest = digest
    }
    guard bundleCheck.isBalanced else {
        throw invalid("a bundle index does not match its frames")
    }

    var trailer = [UInt8](repeating: 0, count: Scionic.bundleTrailerBytes)
    try readBundleExact(source, &trailer)
    let (expectedIndexOffset, idxOverflow) = framesEnd.addingReportingOverflow(12)
    if idxOverflow {
        throw ScionicError.sizeOverflow(field: "bundle offset")
    }
    let trailerCount = UInt64(trailer[4]) << 56
        | UInt64(trailer[5]) << 48
        | UInt64(trailer[6]) << 40
        | UInt64(trailer[7]) << 32
        | UInt64(trailer[8]) << 24
        | UInt64(trailer[9]) << 16
        | UInt64(trailer[10]) << 8
        | UInt64(trailer[11])
    let trailerIndexOffset = UInt64(trailer[12]) << 56
        | UInt64(trailer[13]) << 48
        | UInt64(trailer[14]) << 40
        | UInt64(trailer[15]) << 32
        | UInt64(trailer[16]) << 24
        | UInt64(trailer[17]) << 16
        | UInt64(trailer[18]) << 8
        | UInt64(trailer[19])
    guard trailer[0] == alg.code,
          trailer[1] == 0, trailer[2] == 0, trailer[3] == 0,
          trailerCount == entryCount,
          trailerIndexOffset == expectedIndexOffset,
          Array(trailer[20..<28]) == Scionic.bundleIndexMagic else {
        throw invalid("a bundle trailer does not match its index")
    }

    // Refuse any trailing bytes after the trailer.
    var extra: UInt8 = 0
    let trailing: Int
    do {
        trailing = try withUnsafeMutableBytes(of: &extra) { try readSome(source, $0) }
    } catch {
        throw streamFailure(error, "read a bundle trailer")
    }
    if trailing != 0 {
        throw invalid("a bundle has bytes after its trailer")
    }
}

// MARK: - Connections

/// A source that is read through a buffer of its own. Each read of the source
/// asks for as much as the buffer holds, and what was not asked for yet waits
/// here.
final class BufferedSource: ByteSource {
    private let source: any ByteSource
    private var buffer: [UInt8]
    private var start = 0
    private var end = 0

    init(_ source: any ByteSource, capacity: Int) {
        self.source = source
        self.buffer = [UInt8](repeating: 0, count: max(capacity, 1))
    }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        if out.isEmpty {
            return 0
        }
        if start == end {
            // A read as long as the buffer goes straight through.
            if out.count >= buffer.count {
                return try readSome(source, out)
            }
            let count = try buffer.withUnsafeMutableBytes { try readSome(source, $0) }
            if count == 0 {
                return 0
            }
            start = 0
            end = count
        }
        let count = min(out.count, end - start)
        buffer.withUnsafeBytes { raw in
            out.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[start..<(start + count)]))
        }
        start += count
        return count
    }
}

/// Answers the requests that come in on a connection, until it ends.
///
/// A request comes as a frame does: its length in four bytes, and then its
/// bytes. The answer goes out as its frames, each with its length before it, and
/// then a length of zero. Requests are answered one at a time, in the order they
/// come, and the sink is flushed before waiting for more input and before
/// returning.
///
/// A request that is empty, too long, or malformed for a known request kind
/// ends the serving with an error. What is not held or not supported is
/// answered with a refusal, and the serving goes on.
///
/// `serve` reads from the connection until it ends, and may read requests before
/// it answers the ones before them.
public func serve(_ store: any Store, from source: any ByteSource, to sink: any ByteSink) throws {
    // Requests are read through a buffer that holds more than an asker may send
    // ahead. What was sent ahead is taken off the connection as soon as the
    // connection hands it over, and waits here while its answers are written.
    // So a connection that holds nothing of its own leaves no two ends waiting
    // for each other.
    let input = BufferedSource(source, capacity: serveBufferBytes)
    let responder = Responder(store)
    var request: [UInt8] = []
    while true {
        switch try readNext(input, limit: Scionic.maxRequestBytes, into: &request) {
        case .frame:
            break
        case .end:
            throw invalid("a request is empty")
        case .closed:
            return
        }
        try responder.answer(request) { try writeFrame(sink, $0) }
        try writeEnd(sink)
        try flush(sink, "send an answer")
    }
}

/// A peer at the other end of a connection, where `serve` answers.
///
/// An answer that is left half read, because a frame of it was refused, leaves
/// the connection where nobody knows what comes next. Nothing more is asked on
/// it then: open a new one.
public final class StreamPeer: Peer {
    private let input: any ByteSource
    private let output: any ByteSink
    private let ahead: Int
    private var broken = false
    /// One buffer for every frame that is read, from answer to answer.
    private var frame: [UInt8] = []

    /// A peer of a connection: `input` is what the other end sends, and
    /// `output` is what it reads. The output is flushed once requests are
    /// written.
    ///
    /// `ahead` is how many bytes of requests are sent ahead of their answers,
    /// and never more than `Scionic.requestsAheadBytes`. Requests that are sent
    /// ahead save a wait for each answer, which is most of the time a fetch of
    /// many small files takes on a slow connection. While the other end answers
    /// the first of them, the rest have to wait somewhere: a connection over a
    /// network holds them, and `serve` takes them off a connection that holds
    /// nothing, into a buffer of its own.
    ///
    /// Zero sends one request at a time, and waits for its answer. It is for an
    /// answerer of another make, which reads one request at a time from a
    /// connection that holds nothing. With requests sent ahead there, this end
    /// would wait to send its next request while the other end waits to send
    /// its first answer, for ever.
    public init(input: any ByteSource, output: any ByteSink, ahead: Int = Scionic.requestsAheadBytes) {
        self.input = input
        self.output = output
        self.ahead = min(max(ahead, 0), Scionic.requestsAheadBytes)
    }

    public func ask(_ request: [UInt8], limit: Int, onFrame: (UnsafeRawBufferPointer) throws -> Void) throws {
        try askAll([Asked(request: request, limit: limit)]) { _, frame in
            try onFrame(frame)
        }
    }

    /// Sends requests ahead of their answers, as far as `ahead` lets it, and
    /// reads the answers in the order of the requests. A request that no
    /// answerer takes, because it is empty or longer than a request may be, is
    /// an error before anything is sent.
    public func askAll(_ requests: [Asked], onFrame: (Int, UnsafeRawBufferPointer) throws -> Void) throws {
        if broken {
            throw peerError("is on a connection that an earlier answer left half read")
        }
        for asked in requests {
            if asked.request.isEmpty {
                throw invalid("a request is empty")
            }
            if asked.request.count > Scionic.maxRequestBytes {
                throw ScionicError.limitExceeded(
                    what: "a request",
                    limit: UInt64(Scionic.maxRequestBytes),
                    requested: UInt64(asked.request.count)
                )
            }
        }
        broken = true
        var answered = 0
        var flight: [UInt8] = []
        while answered < requests.count {
            // Send ahead what the connection is sure to hold, and one request
            // at the least. They go out in one write, so that a connection that
            // hands a write over whole hands them over together.
            var sent = answered
            flight.removeAll(keepingCapacity: true)
            while sent < requests.count {
                let request = requests[sent].request
                if sent > answered && flight.count + request.count + 4 > ahead {
                    break
                }
                flight.appendU32(UInt32(request.count))
                flight.append(contentsOf: request)
                sent += 1
            }
            do {
                try output.write(flight)
            } catch {
                throw streamFailure(error, "send a request")
            }
            try flush(output, "send a request")
            for place in answered..<sent {
                reading: while true {
                    switch try readNext(input, limit: requests[place].limit, into: &frame) {
                    case .frame:
                        try frame.withUnsafeBytes { try onFrame(place, $0) }
                    case .end:
                        break reading
                    case .closed:
                        throw peerError("closed the connection inside an answer")
                    }
                }
            }
            answered = sent
        }
        broken = false
    }
}
