// Read-only random-access `Store` backed directly by a `SCIONIC\x02` indexed
// bundle.
//
// Every bundle written by `exportBundle` starts with its frames in parent-first
// order (so `importBundle` can stream and verify it without seeking) and ends
// with a sorted fixed-width lookup index plus a 28-byte trailer. `BundleStore`
// reads that trailer in O(1) seeks and serves any record, list, or chunk
// straight out of the bundle using a bounded O(1)-memory index block cache (at
// most O(log N) seeks worst case, typically 0–1 reads on honest trees) without
// unpacking or loading the full index into memory. File-backed stores use
// positioned reads (`pread` on Unix, `ReadFile` with `OVERLAPPED` on Windows)
// behind a shared reader lock so parallel verifiers and readers scale across
// cores.
//
// Like any `Store`, low-level `Store.get`, `Store.lend`, and `Store.readInto`
// calls check frame bounds, kind, and length without re-hashing every returned
// payload; higher-level readers (`verify`, `lookup`, `readFile`, `Responder`)
// verify every hash against a trusted root or target. Callers invoking
// `Store.get` directly on an untrusted bundle must check the hash themselves.

/// Maximum byte size of one cached index block (8 KiB -> 182 SHA-256 entries
/// or 106 SHA3-512 entries per block).
private let indexBlockBytes = 8 * 1024
/// Number of independently locked cache shards (16 shards x 16 slots = 256
/// blocks = at most ~2 MiB total, strictly O(1) memory).
private let indexCacheShards = 16
private let indexCacheSlotsPerShard = 16
/// Frames up to this payload+tag size are read together with their 4-byte
/// length header in one positioned read even in `get` / `readInto`.
private let singleReadCopyLimit = 64 * 1024
/// Pooled reusable scratch buffers for parallel `lend` / small `readInto`
/// calls, capped in both count and total capacity.
private let maxScratchBufs = 16
private let maxScratchTotalBytes = 16 * 1024 * 1024
private let maxScratchBufBytes = Scionic.maxChunkBytes + 16

func storedFrameTag(_ kind: Stored) -> UInt8 {
    switch kind {
    case .record: return FrameTag.record
    case .fileList: return FrameTag.fileList
    case .folderList: return FrameTag.folderList
    case .chunk: return FrameTag.chunk
    }
}

func minFrameLen(_ alg: HashAlg, _ kindTag: UInt8) -> Int? {
    switch kindTag {
    case FrameTag.record: return alg.recordFixedBytes
    case FrameTag.fileList, FrameTag.folderList: return 1
    case FrameTag.chunk: return 2
    default: return nil
    }
}

/// The most bytes that a frame can have. No list of a tree is longer than its
/// record says that all of its lists are together, so a longer one is refused
/// before its bytes are read.
func maxFrameLen(_ alg: HashAlg, _ kindTag: UInt8, listBytes: UInt64) -> UInt64? {
    switch kindTag {
    case FrameTag.record: return UInt64(alg.maxRecordBytes)
    case FrameTag.chunk: return UInt64(Scionic.maxChunkBytes + 1)
    case FrameTag.fileList, FrameTag.folderList: return listBytes == .max ? .max : listBytes + 1
    default: return nil
    }
}

func validateFrameBounds(
    alg: HashAlg,
    framesEnd: UInt64,
    listBytes: UInt64,
    tag: UInt8,
    frameOffset: UInt64,
    frameLen: UInt32
) throws {
    guard let minLen = minFrameLen(alg, tag) else {
        throw invalid("a bundle index entry has an unknown kind")
    }
    guard let len = Int(exactly: frameLen), len >= minLen else {
        throw invalid("a bundle index entry has an invalid frame length")
    }
    if let maxLen = maxFrameLen(alg, tag, listBytes: listBytes), UInt64(frameLen) > maxLen {
        throw invalid("a bundle index entry exceeds the maximum frame length")
    }
    guard frameOffset >= UInt64(Scionic.bundleMagic.count) else {
        throw invalid("a bundle index entry points into the bundle header")
    }
    let (withHeader, o1) = frameOffset.addingReportingOverflow(4)
    let (frameEnd, o2) = withHeader.addingReportingOverflow(UInt64(frameLen))
    guard !o1, !o2 else {
        throw invalid("a bundle index entry overflows the frame section")
    }
    guard frameEnd <= framesEnd else {
        throw invalid("a bundle index entry points past the end of the frames")
    }
}

private func payloadLen(_ kind: Stored, _ frameLen: UInt32) -> UInt64 {
    switch kind {
    case .record: return UInt64(frameLen)
    case .fileList, .folderList, .chunk: return UInt64(frameLen - 1)
    }
}

private func headerSkip(_ kind: Stored) -> Int {
    switch kind {
    case .record: return 4
    case .fileList, .folderList, .chunk: return 5
    }
}

@inline(__always)
private func readU32BE(_ raw: [UInt8], at offset: Int) -> UInt32 {
    UInt32(raw[offset]) << 24
        | UInt32(raw[offset + 1]) << 16
        | UInt32(raw[offset + 2]) << 8
        | UInt32(raw[offset + 3])
}

@inline(__always)
private func readU64BE(_ raw: [UInt8], at offset: Int) -> UInt64 {
    UInt64(raw[offset]) << 56
        | UInt64(raw[offset + 1]) << 48
        | UInt64(raw[offset + 2]) << 40
        | UInt64(raw[offset + 3]) << 32
        | UInt64(raw[offset + 4]) << 24
        | UInt64(raw[offset + 5]) << 16
        | UInt64(raw[offset + 6]) << 8
        | UInt64(raw[offset + 7])
}

@inline(__always)
private func readU32BE(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
    UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
}

@inline(__always)
private func readU64BE(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
    UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
}

private func checkFrameHeader(_ raw: UnsafeRawBufferPointer, kind: Stored, frameLen: UInt32) throws {
    let onDiskLen = readU32BE(raw, at: 0)
    guard onDiskLen == frameLen else {
        throw invalid("a bundle frame length does not match its index entry")
    }
    guard raw[4] == storedFrameTag(kind) else {
        throw invalid("a bundle frame tag does not match its index entry")
    }
}

@inline(__always)
private func decodeIndexEntry(
    _ alg: HashAlg,
    _ raw: UnsafeRawBufferPointer,
    at base: Int
) -> (tag: UInt8, offset: UInt64, frameLen: UInt32) {
    let dlen = alg.digestLen
    let tag = raw[base]
    let offset = readU64BE(raw, at: base + 1 + dlen)
    let len = readU32BE(raw, at: base + 1 + dlen + 8)
    return (tag, offset, len)
}

/// Compares `(entryTag, data[(base + 1)..<(base + 1 + digestLen)])` against
/// `(targetTag, targetDigest)`.
/// Returns `< 0` if entry < target, `> 0` if entry > target, `0` if equal.
@inline(__always)
private func compareIndexKey(
    entryTag: UInt8,
    data: UnsafeRawBufferPointer,
    at base: Int,
    digestLen: Int,
    targetTag: UInt8,
    targetDigest: UnsafeRawBufferPointer
) -> Int {
    if entryTag != targetTag {
        return entryTag < targetTag ? -1 : 1
    }
    let digestStart = base + 1
    for i in 0..<digestLen {
        let a = data[digestStart + i]
        let b = targetDigest[i]
        if a != b {
            return a < b ? -1 : 1
        }
    }
    return 0
}

private protocol BundleBacking: AnyObject, Sendable {
    var isClosed: Bool { get }
    func length() throws -> UInt64
    func readExact(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer, operation: String) throws
    func close()
}

private final class FileBundleBacking: BundleBacking, @unchecked Sendable {
    private let file: DiskFile
    private(set) var isClosed = false

    init(file: DiskFile) {
        self.file = file
    }

    func length() throws -> UInt64 {
        guard !isClosed else {
            throw invalid("a bundle store is closed")
        }
        do {
            return try file.fileSize()
        } catch {
            throw streamFailure(error, "seek a bundle")
        }
    }

    func readExact(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer, operation: String) throws {
        guard !isClosed else {
            throw invalid("a bundle store is closed")
        }
        if buffer.isEmpty {
            return
        }
        var pos = offset
        var filled = 0
        while filled < buffer.count {
            let count: Int
            do {
                count = try file.read(at: pos, into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]))
            } catch {
                throw streamFailure(error, operation)
            }
            if count == 0 {
                throw invalid("a bundle is cut short")
            }
            let (nextPos, overflow) = pos.addingReportingOverflow(UInt64(count))
            guard !overflow else {
                throw invalid("a bundle offset overflows")
            }
            pos = nextPos
            filled += count
        }
    }

    func close() {
        if !isClosed {
            isClosed = true
            file.close()
        }
    }
}

private final class BytesBundleBacking: BundleBacking, @unchecked Sendable {
    private var bytes: [UInt8]
    private(set) var isClosed = false

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    func length() throws -> UInt64 {
        guard !isClosed else {
            throw invalid("a bundle store is closed")
        }
        return UInt64(bytes.count)
    }

    func readExact(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer, operation: String) throws {
        guard !isClosed else {
            throw invalid("a bundle store is closed")
        }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(buffer.count))
        guard !overflow, end <= UInt64(bytes.count), let start = Int(exactly: offset), let finish = Int(exactly: end) else {
            throw invalid("a bundle is cut short")
        }
        if buffer.isEmpty {
            return
        }
        bytes.withUnsafeBytes { raw in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[start..<finish]))
        }
    }

    func close() {
        if !isClosed {
            isClosed = true
            bytes.removeAll()
        }
    }
}

private struct CachedBlock: Sendable {
    let blockIdx: UInt64
    let data: [UInt8]
}

private final class IndexCacheShard: @unchecked Sendable {
    private let lock = Lock()
    private var slots: [CachedBlock?]

    init() {
        self.slots = Array(repeating: nil, count: indexCacheSlotsPerShard)
    }

    func get(_ blockIdx: UInt64, slot: Int) -> [UInt8]? {
        lock.withLock {
            guard let entry = slots[slot], entry.blockIdx == blockIdx else {
                return nil
            }
            return entry.data
        }
    }

    func insert(_ blockIdx: UInt64, slot: Int, data: [UInt8]) {
        lock.withLock {
            slots[slot] = CachedBlock(blockIdx: blockIdx, data: data)
        }
    }

    func clear() {
        lock.withLock {
            for i in slots.indices {
                slots[i] = nil
            }
        }
    }
}

private final class IndexCache: @unchecked Sendable {
    private let shards: [IndexCacheShard]

    init() {
        self.shards = (0..<indexCacheShards).map { _ in IndexCacheShard() }
    }

    func get(_ blockIdx: UInt64) -> [UInt8]? {
        let shard = Int(blockIdx & UInt64(indexCacheShards - 1))
        let slot = Int((blockIdx >> 4) & UInt64(indexCacheSlotsPerShard - 1))
        return shards[shard].get(blockIdx, slot: slot)
    }

    func insert(_ blockIdx: UInt64, data: [UInt8]) {
        let shard = Int(blockIdx & UInt64(indexCacheShards - 1))
        let slot = Int((blockIdx >> 4) & UInt64(indexCacheSlotsPerShard - 1))
        shards[shard].insert(blockIdx, slot: slot, data: data)
    }

    func clear() {
        for shard in shards {
            shard.clear()
        }
    }
}

private struct ScratchPool {
    var bufs: [[UInt8]] = []
    var totalCap = 0
}

private enum BlockSearch {
    case found(offset: UInt64, frameLen: UInt32)
    case missing
    case before(UInt64)
    case after(UInt64)
}

private func readExactBytes(
    _ backing: any BundleBacking,
    at offset: UInt64,
    count: Int,
    into out: inout [UInt8],
    operation: String
) throws {
    if out.count != count {
        out = [UInt8](repeating: 0, count: count)
    }
    try out.withUnsafeMutableBytes { raw in
        try backing.readExact(at: offset, into: raw, operation: operation)
    }
}

/// A read-only `Store` backed directly by a `SCIONIC\x02` indexed bundle.
///
/// Opening a bundle performs O(1) seeks to validate the magic header, footer
/// trailer, end-of-frames sentinel, and root record. Subsequent lookups search
/// the sorted fixed-width index using a bounded O(1)-memory index block cache
/// (at most O(log N) seeks worst case, typically 0–1 reads on honest trees), so
/// large bundles can be inspected, verified, read by range, or served via
/// `Responder` without unpacking them first.
///
/// Like any `Store`, low-level `get`, `lend`, and `readInto` calls check frame
/// bounds, kind, and length without re-hashing every returned payload;
/// higher-level readers (`verify`, `lookup`, `readFile`, `Responder`) verify
/// every hash against a trusted root or target. Callers invoking `get` directly
/// on an untrusted bundle must check the hash themselves.
public final class BundleStore: Store, @unchecked Sendable {
    private let backingLock = RWLock()
    private let backing: any BundleBacking
    private let indexCache = IndexCache()
    private let splitsLock = RWLock()
    private var splitsReady = false
    private var folderStart: UInt64 = 0
    private var chunkStart: UInt64 = 0
    private let scratchLock = Lock()
    private var scratch = ScratchPool()

    /// The root of the tree held in this bundle.
    public let root: Root
    /// The hash algorithm used by this bundle.
    public let alg: HashAlg
    /// How many unique indexed objects (record, lists, and chunks) this bundle
    /// holds.
    public let entryCount: UInt64

    private let recordFrameLen: UInt32
    private let framesEnd: UInt64
    private let listBytes: UInt64
    private let indexOffset: UInt64
    private let entriesPerBlock: UInt64

    /// Opens an indexed `SCIONIC\x02` bundle file on disk as a read-only `Store`.
    ///
    /// On Unix and Windows, reads use positioned file I/O (`pread` / `ReadFile`
    /// with `OVERLAPPED`) under a shared reader lock, allowing concurrent
    /// verifiers and readers to run in parallel across CPU cores.
    public convenience init(path: String) throws {
        let opened: DiskFile
        do {
            opened = try openFileAt(path)
        } catch {
            throw ioError(error, "open", path)
        }
        try self.init(backing: FileBundleBacking(file: opened))
    }

    /// Opens an indexed `SCIONIC\x02` bundle held in memory as a read-only `Store`.
    public convenience init<Bytes: Collection>(bytes: Bytes) throws where Bytes.Element == UInt8 {
        try self.init(backing: BytesBundleBacking(Array(bytes)))
    }

    private init(backing: any BundleBacking) throws {
        var magic = [UInt8](repeating: 0, count: Scionic.bundleMagic.count)
        try readExactBytes(backing, at: 0, count: Scionic.bundleMagic.count, into: &magic, operation: "read a bundle header")
        guard magic == Scionic.bundleMagic else {
            throw invalid("a stream does not start as a bundle does")
        }

        let fileLen = try backing.length()
        let minBundle = UInt64(Scionic.bundleMagic.count + 12 + Scionic.bundleTrailerBytes)
        guard fileLen >= minBundle else {
            throw invalid("a bundle is too short to hold its index trailer")
        }

        var trailer = [UInt8](repeating: 0, count: Scionic.bundleTrailerBytes)
        try readExactBytes(
            backing,
            at: fileLen - UInt64(Scionic.bundleTrailerBytes),
            count: Scionic.bundleTrailerBytes,
            into: &trailer,
            operation: "read a bundle trailer"
        )

        guard Array(trailer[20..<28]) == Scionic.bundleIndexMagic else {
            throw invalid("a bundle has no valid index trailer magic")
        }
        guard trailer[1] == 0, trailer[2] == 0, trailer[3] == 0 else {
            throw invalid("a bundle trailer has non-zero reserved bytes")
        }
        guard let alg = HashAlg(code: trailer[0]) else {
            throw invalid("a bundle trailer names an unknown hash algorithm")
        }
        let entryCount = readU64BE(trailer, at: 4)
        let indexOffset = readU64BE(trailer, at: 12)
        guard entryCount > 0 else {
            throw invalid("a bundle index has no entries")
        }

        let width = bundleEntryBytes(alg)
        let entryWidth = UInt64(width)
        let (indexBytes, mulOverflow) = entryCount.multipliedReportingOverflow(by: entryWidth)
        guard !mulOverflow else {
            throw invalid("a bundle index overflows its length")
        }
        let (framesEnd, subOverflow) = indexOffset.subtractingReportingOverflow(12)
        guard !subOverflow else {
            throw invalid("a bundle index offset lies before its header")
        }
        let (afterIndex, o1) = indexOffset.addingReportingOverflow(indexBytes)
        let (expectedEnd, o2) = afterIndex.addingReportingOverflow(UInt64(Scionic.bundleTrailerBytes))
        guard !o1, !o2 else {
            throw invalid("a bundle index overflows the file")
        }
        guard expectedEnd == fileLen else {
            throw invalid("a bundle index geometry does not match its length")
        }
        let minFramesEnd = UInt64(Scionic.bundleMagic.count + 4 + alg.recordFixedBytes)
        guard framesEnd >= minFramesEnd else {
            throw invalid("a bundle frame section is too short for a record")
        }

        // Verify the end-of-frames sentinel (0u32) and entry_count header right
        // before the index entries.
        var sep = [UInt8](repeating: 0, count: 12)
        try readExactBytes(backing, at: framesEnd, count: 12, into: &sep, operation: "read a bundle sentinel")
        guard sep[0] == 0, sep[1] == 0, sep[2] == 0, sep[3] == 0 else {
            throw invalid("a bundle is missing its end-of-frames sentinel")
        }
        let headerCount = readU64BE(sep, at: 4)
        guard headerCount == entryCount else {
            throw invalid("a bundle index entry count disagrees with its trailer")
        }

        // Entry 0 must be the single root Record at offset 8.
        var raw = [UInt8](repeating: 0, count: width)
        try readExactBytes(backing, at: indexOffset, count: width, into: &raw, operation: "read a bundle index entry")
        let (kind0, offset0, len0) = raw.withUnsafeBytes { decodeIndexEntry(alg, $0, at: 0) }
        guard kind0 == FrameTag.record, offset0 == UInt64(Scionic.bundleMagic.count) else {
            throw invalid("a bundle index must start with the tree record at offset 8")
        }
        guard let len0Int = Int(exactly: len0),
              len0Int >= alg.recordFixedBytes,
              len0Int <= alg.maxRecordBytes else {
            throw invalid("a bundle record index entry is out of bounds")
        }
        let (withHdr0, recO1) = offset0.addingReportingOverflow(4)
        let (recEnd0, recO2) = withHdr0.addingReportingOverflow(UInt64(len0))
        guard !recO1, !recO2, recEnd0 <= framesEnd else {
            throw invalid("a bundle record index entry is out of bounds")
        }
        let digest0 = Array(raw[1..<(1 + alg.digestLen)])

        // If there is a second entry, it must not be another Record.
        if entryCount > 1 {
            var raw1 = [UInt8](repeating: 0, count: width)
            try readExactBytes(
                backing,
                at: indexOffset + UInt64(width),
                count: width,
                into: &raw1,
                operation: "read a bundle index entry"
            )
            if raw1[0] == FrameTag.record {
                throw invalid("a bundle index holds more than one record")
            }
        }

        // Read and verify the root record frame at offset 8 in one read.
        var recordFrame = [UInt8](repeating: 0, count: 4 + len0Int)
        try readExactBytes(
            backing,
            at: offset0,
            count: 4 + len0Int,
            into: &recordFrame,
            operation: "read a bundle record"
        )
        try recordFrame.withUnsafeBytes { rawFrame in
            try checkFrameHeader(rawFrame, kind: .record, frameLen: len0)
        }
        let recordBytes = Array(recordFrame[4...])
        let root = Root.of(alg: alg, record: recordBytes)
        guard root.hash.bytes == digest0 else {
            throw ScionicError.hashMismatch(what: "a record")
        }
        let record = try Record(decoding: recordBytes)
        guard record.alg == alg else {
            throw invalid("a record uses another hash algorithm than its bundle")
        }

        self.backing = backing
        self.root = root
        self.alg = alg
        self.entryCount = entryCount
        self.recordFrameLen = len0
        self.framesEnd = framesEnd
        self.listBytes = record.totals.listBytes
        self.indexOffset = indexOffset
        self.entriesPerBlock = UInt64(max(1, indexBlockBytes / width))
    }

    /// Closes the underlying file handle or releases the in-memory buffer.
    /// Safe to call more than once.
    public func close() {
        backingLock.withWriteLock {
            backing.close()
        }
        indexCache.clear()
        scratchLock.withLock {
            scratch.bufs.removeAll()
            scratch.totalCap = 0
        }
    }

    deinit {
        backing.close()
    }

    private func loadBlockLocked(_ blockIdx: UInt64) throws -> (blkStart: UInt64, blkEnd: UInt64, data: [UInt8]) {
        let blkStart = blockIdx * entriesPerBlock
        let blkEnd = min(blkStart + entriesPerBlock, entryCount)
        if let cached = indexCache.get(blockIdx) {
            return (blkStart, blkEnd, cached)
        }
        let width = bundleEntryBytes(alg)
        let byteLen = Int(blkEnd - blkStart) * width
        let bytePos = indexOffset + blkStart * UInt64(width)
        var buf = [UInt8](repeating: 0, count: byteLen)
        try buf.withUnsafeMutableBytes { raw in
            try backing.readExact(at: bytePos, into: raw, operation: "read a bundle index block")
        }
        indexCache.insert(blockIdx, data: buf)
        return (blkStart, blkEnd, buf)
    }

    private func entryTagAtLocked(_ idx: UInt64) throws -> UInt8 {
        let blockIdx = idx / entriesPerBlock
        let (blkStart, _, data) = try loadBlockLocked(blockIdx)
        let width = bundleEntryBytes(alg)
        let offset = Int(idx - blkStart) * width
        return data[offset]
    }

    private func lowerBoundTagLocked(_ wantTag: UInt8, lo initialLo: UInt64, hi initialHi: UInt64) throws -> UInt64 {
        var lo = initialLo
        var hi = initialHi
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if try entryTagAtLocked(mid) < wantTag {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func tagBoundsLocked(_ targetTag: UInt8) throws -> (UInt64, UInt64) {
        let fs: UInt64
        let cs: UInt64
        if let cached = splitsLock.withReadLock({ splitsReady ? (folderStart, chunkStart) : nil }) {
            (fs, cs) = cached
        } else {
            let computedFolderStart = try lowerBoundTagLocked(FrameTag.folderList, lo: 1, hi: entryCount)
            let computedChunkStart = try lowerBoundTagLocked(FrameTag.chunk, lo: computedFolderStart, hi: entryCount)
            splitsLock.withWriteLock {
                folderStart = computedFolderStart
                chunkStart = computedChunkStart
                splitsReady = true
            }
            fs = computedFolderStart
            cs = computedChunkStart
        }
        switch targetTag {
        case FrameTag.fileList:
            return (1, fs)
        case FrameTag.folderList:
            return (fs, cs)
        case FrameTag.chunk:
            return (cs, entryCount)
        default:
            return (0, 0)
        }
    }

    private func searchBlockLocked(
        _ blockIdx: UInt64,
        targetTag: UInt8,
        targetDigest: UnsafeRawBufferPointer
    ) throws -> BlockSearch {
        let (blkStart, blkEnd, data) = try loadBlockLocked(blockIdx)
        let width = bundleEntryBytes(alg)
        let dlen = alg.digestLen
        let count = Int(blkEnd - blkStart)
        if count == 0 {
            return .missing
        }

        return try data.withUnsafeBytes { raw in
            // Fast boundary check against first and last entries in this block.
            let (fTag, fOff, fLen) = decodeIndexEntry(alg, raw, at: 0)
            let fCmp = compareIndexKey(
                entryTag: fTag,
                data: raw,
                at: 0,
                digestLen: dlen,
                targetTag: targetTag,
                targetDigest: targetDigest
            )
            if fCmp > 0 {
                return .before(blkStart)
            }
            if fCmp == 0 {
                try validateFrameBounds(alg: alg, framesEnd: framesEnd, listBytes: listBytes, tag: fTag, frameOffset: fOff, frameLen: fLen)
                return .found(offset: fOff, frameLen: fLen)
            }
            if count == 1 {
                return .after(blkEnd)
            }

            let lastBase = (count - 1) * width
            let (lTag, lOff, lLen) = decodeIndexEntry(alg, raw, at: lastBase)
            let lCmp = compareIndexKey(
                entryTag: lTag,
                data: raw,
                at: lastBase,
                digestLen: dlen,
                targetTag: targetTag,
                targetDigest: targetDigest
            )
            if lCmp < 0 {
                return .after(blkEnd)
            }
            if lCmp == 0 {
                try validateFrameBounds(alg: alg, framesEnd: framesEnd, listBytes: listBytes, tag: lTag, frameOffset: lOff, frameLen: lLen)
                return .found(offset: lOff, frameLen: lLen)
            }

            // Target lies strictly within (first, last): binary search in memory.
            var lo = 1
            var hi = count - 1
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let base = mid * width
                let (eTag, eOff, eLen) = decodeIndexEntry(alg, raw, at: base)
                let cmp = compareIndexKey(
                    entryTag: eTag,
                    data: raw,
                    at: base,
                    digestLen: dlen,
                    targetTag: targetTag,
                    targetDigest: targetDigest
                )
                if cmp < 0 {
                    lo = mid + 1
                } else if cmp > 0 {
                    hi = mid
                } else {
                    try validateFrameBounds(alg: alg, framesEnd: framesEnd, listBytes: listBytes, tag: eTag, frameOffset: eOff, frameLen: eLen)
                    return .found(offset: eOff, frameLen: eLen)
                }
            }
            return .missing
        }
    }

    private func lookupLocked(_ kind: Stored, _ hash: Hash) throws -> (offset: UInt64, frameLen: UInt32)? {
        guard !backing.isClosed else {
            throw invalid("a bundle store is closed")
        }
        if hash.alg != alg {
            return nil
        }
        if kind == .record {
            if hash == root.hash {
                return (UInt64(Scionic.bundleMagic.count), recordFrameLen)
            }
            return nil
        }
        let targetTag = storedFrameTag(kind)
        var (lo, hi) = try tagBoundsLocked(targetTag)
        if lo >= hi {
            return nil
        }

        return try hash.withUnsafeBytes { targetDigest in
            // Uniform-hash interpolation probe: cryptographic hashes are uniformly
            // distributed across [lo, hi), so one probe (+ at most one adjacent
            // block probe) hits the right 8 KiB block on honest bundles while
            // falling back to strict O(log N) binary search on skewed inputs.
            let prefix = readU64BE(targetDigest, at: 0)
            let span = hi - lo
            let guess = lo + prefix.multipliedFullWidth(by: span).high
            let guessBlock = guess / entriesPerBlock
            switch try searchBlockLocked(guessBlock, targetTag: targetTag, targetDigest: targetDigest) {
            case let .found(off, len):
                return (off, len)
            case .missing:
                return nil
            case let .before(blkStart):
                hi = blkStart
                if lo < hi && guessBlock > 0 {
                    switch try searchBlockLocked(guessBlock - 1, targetTag: targetTag, targetDigest: targetDigest) {
                    case let .found(off, len):
                        return (off, len)
                    case .missing:
                        return nil
                    case let .before(prevStart):
                        hi = prevStart
                    case let .after(prevEnd):
                        lo = max(lo, prevEnd)
                    }
                }
            case let .after(blkEnd):
                lo = blkEnd
                if lo < hi {
                    switch try searchBlockLocked(guessBlock + 1, targetTag: targetTag, targetDigest: targetDigest) {
                    case let .found(off, len):
                        return (off, len)
                    case .missing:
                        return nil
                    case let .before(nextStart):
                        hi = min(hi, nextStart)
                    case let .after(nextEnd):
                        lo = nextEnd
                    }
                }
            }

            // Guaranteed O(log(N / entriesPerBlock)) binary search fallback.
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let blockIdx = mid / entriesPerBlock
                switch try searchBlockLocked(blockIdx, targetTag: targetTag, targetDigest: targetDigest) {
                case let .found(off, len):
                    return (off, len)
                case .missing:
                    return nil
                case let .before(blkStart):
                    hi = blkStart
                case let .after(blkEnd):
                    lo = blkEnd
                }
            }
            return nil
        }
    }

    private func takeScratch() -> [UInt8] {
        scratchLock.withLock {
            guard let buf = scratch.bufs.popLast() else {
                return []
            }
            let cap = buf.capacity
            scratch.totalCap = scratch.totalCap >= cap ? scratch.totalCap - cap : 0
            return buf
        }
    }

    private func returnScratch(_ buf: inout [UInt8]) {
        var owned: [UInt8] = []
        swap(&owned, &buf)
        let cap = owned.capacity
        if cap == 0 || cap > maxScratchBufBytes {
            return
        }
        scratchLock.withLock {
            let (nextTotal, overflow) = scratch.totalCap.addingReportingOverflow(cap)
            if scratch.bufs.count < maxScratchBufs && !overflow && nextTotal <= maxScratchTotalBytes {
                scratch.totalCap = nextTotal
                scratch.bufs.append(owned)
            }
        }
    }

    private func readFrameIntoBufLocked(
        kind: Stored,
        frameOffset: UInt64,
        frameLen: UInt32,
        buf: inout [UInt8]
    ) throws -> Int {
        let totalU64 = UInt64(frameLen) + 4
        guard let total = Int(exactly: totalU64) else {
            throw ScionicError.allocationFailed(resource: "a bundle frame", requested: totalU64)
        }
        buf.removeAll(keepingCapacity: true)
        if buf.capacity < total {
            if total > maxScratchBufBytes && !canAllocate(totalU64) {
                throw ScionicError.allocationFailed(resource: "a bundle frame", requested: totalU64)
            }
            buf.reserveCapacity(total)
        }
        buf.append(contentsOf: repeatElement(0, count: total))
        try buf.withUnsafeMutableBytes { raw in
            try backing.readExact(at: frameOffset, into: raw, operation: "read a bundle frame")
            try checkFrameHeader(UnsafeRawBufferPointer(raw), kind: kind, frameLen: frameLen)
        }
        return headerSkip(kind)
    }

    private func readFrameDirectLocked(
        kind: Stored,
        frameOffset: UInt64,
        frameLen: UInt32,
        into dest: UnsafeMutableRawBufferPointer
    ) throws {
        var head: (UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0)
        try withUnsafeMutableBytes(of: &head) { raw in
            try backing.readExact(at: frameOffset, into: raw, operation: "read a bundle frame header")
            try checkFrameHeader(UnsafeRawBufferPointer(raw), kind: kind, frameLen: frameLen)
        }
        switch kind {
        case .record:
            if !dest.isEmpty {
                dest[0] = head.4
                if dest.count > 1 {
                    try backing.readExact(
                        at: frameOffset + 5,
                        into: UnsafeMutableRawBufferPointer(rebasing: dest[1...]),
                        operation: "read a bundle record"
                    )
                }
            }
        case .fileList, .folderList, .chunk:
            if !dest.isEmpty {
                try backing.readExact(
                    at: frameOffset + 5,
                    into: dest,
                    operation: "read a bundle frame"
                )
            }
        }
    }

    public func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        throw invalid("a bundle store is read-only")
    }

    public func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try backingLock.withReadLock {
            guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                return nil
            }
            let rawLen = payloadLen(kind, frameLen)
            guard let len = Int(exactly: rawLen) else {
                throw ScionicError.allocationFailed(resource: "a bundle frame", requested: rawLen)
            }
            if frameLen <= UInt32(singleReadCopyLimit) {
                var buf: [UInt8] = []
                let skip = try readFrameIntoBufLocked(kind: kind, frameOffset: offset, frameLen: frameLen, buf: &buf)
                buf.removeFirst(skip)
                return buf
            } else {
                if rawLen > UInt64(maxScratchBufBytes) && !canAllocate(rawLen) {
                    throw ScionicError.allocationFailed(resource: "a bundle frame", requested: rawLen)
                }
                var buf = [UInt8](repeating: 0, count: len)
                try buf.withUnsafeMutableBytes { dest in
                    try readFrameDirectLocked(kind: kind, frameOffset: offset, frameLen: frameLen, into: dest)
                }
                return buf
            }
        }
    }

    public func lend(_ kind: Stored, _ hash: Hash, to body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        var buf: [UInt8] = []
        let skip: Int?
        do {
            skip = try backingLock.withReadLock {
                guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                    return nil
                }
                buf = takeScratch()
                return try readFrameIntoBufLocked(kind: kind, frameOffset: offset, frameLen: frameLen, buf: &buf)
            }
        } catch {
            returnScratch(&buf)
            throw error
        }
        guard let skip else {
            return false
        }
        defer { returnScratch(&buf) }
        try buf.withUnsafeBytes { raw in
            try body(UnsafeRawBufferPointer(rebasing: raw[skip...]))
        }
        return true
    }

    public func readInto(_ kind: Stored, _ hash: Hash, _ into: UnsafeMutableRawBufferPointer) throws -> UInt64? {
        try backingLock.withReadLock {
            guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                return nil
            }
            let len = payloadLen(kind, frameLen)
            if len == UInt64(into.count) {
                if frameLen <= UInt32(singleReadCopyLimit) {
                    var buf = takeScratch()
                    defer { returnScratch(&buf) }
                    let skip = try readFrameIntoBufLocked(kind: kind, frameOffset: offset, frameLen: frameLen, buf: &buf)
                    if !into.isEmpty {
                        buf.withUnsafeBytes { raw in
                            into.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[skip...]))
                        }
                    }
                } else {
                    try readFrameDirectLocked(kind: kind, frameOffset: offset, frameLen: frameLen, into: into)
                }
            }
            return len
        }
    }

    public func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
        try backingLock.withReadLock {
            guard let (_, frameLen) = try lookupLocked(kind, hash) else {
                return nil
            }
            return payloadLen(kind, frameLen)
        }
    }

    public func has(_ kind: Stored, _ hash: Hash) throws -> Bool {
        try size(kind, hash) != nil
    }

    public func remove(_ kind: Stored, _ hash: Hash) throws {
        throw invalid("a bundle store is read-only")
    }
}
