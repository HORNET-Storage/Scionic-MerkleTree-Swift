// Read-only random-access `Store` backed directly by a `SCIONIC\x02` indexed
// bundle.
//
// Every bundle written by `exportBundle` starts with its frames in parent-first
// order (so `importBundle` can stream and verify it without seeking) and ends
// with a sorted fixed-width lookup index plus a 28-byte trailer. `BundleStore`
// reads that trailer in O(1) seeks and serves any record, list, or chunk
// straight out of the bundle in O(log N) seeks per lookup without unpacking or
// loading the index into memory.
//
// Like any `Store`, low-level `Store.get`, `Store.lend`, and `Store.readInto`
// calls check frame bounds, kind, and length without re-hashing every returned
// payload; higher-level readers (`verify`, `lookup`, `readFile`, `Responder`)
// verify every hash against a trusted root or target. Callers invoking
// `Store.get` directly on an untrusted bundle must check the hash themselves.

private let maxBundleEntryBytes = 1 + HashAlg.maxDigestBytes + 8 + 4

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

func maxFrameLen(_ alg: HashAlg, _ kindTag: UInt8) -> Int? {
    switch kindTag {
    case FrameTag.record: return alg.maxRecordBytes
    case FrameTag.chunk: return Scionic.maxChunkBytes + 1
    default: return nil
    }
}

func validateFrameBounds(
    alg: HashAlg,
    framesEnd: UInt64,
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
    if let maxLen = maxFrameLen(alg, tag), len > maxLen {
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

private func readU32BE(_ raw: [UInt8], at offset: Int) -> UInt32 {
    UInt32(raw[offset]) << 24
        | UInt32(raw[offset + 1]) << 16
        | UInt32(raw[offset + 2]) << 8
        | UInt32(raw[offset + 3])
}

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

private func decodeIndexEntry(_ alg: HashAlg, _ raw: [UInt8]) -> (tag: UInt8, offset: UInt64, frameLen: UInt32) {
    let dlen = alg.digestLen
    let tag = raw[0]
    let offset = readU64BE(raw, at: 1 + dlen)
    let len = readU32BE(raw, at: 1 + dlen + 8)
    return (tag, offset, len)
}

/// Compares `(entryTag, raw[1..<(1 + dlen)])` against `(targetTag, targetDigest)`.
/// Returns `< 0` if entry < target, `> 0` if entry > target, `0` if equal.
private func compareIndexKey(
    entryTag: UInt8,
    raw: [UInt8],
    digestLen: Int,
    targetTag: UInt8,
    targetDigest: UnsafeRawBufferPointer
) -> Int {
    if entryTag != targetTag {
        return entryTag < targetTag ? -1 : 1
    }
    for i in 0..<digestLen {
        let a = raw[1 + i]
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
        do {
            try file.seek(to: offset)
        } catch {
            throw streamFailure(error, operation)
        }
        var filled = 0
        while filled < buffer.count {
            let count: Int
            do {
                count = try file.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]))
            } catch {
                throw streamFailure(error, operation)
            }
            if count == 0 {
                throw invalid("a bundle is cut short")
            }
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

private func readFramePayload(
    _ backing: any BundleBacking,
    kind: Stored,
    frameOffset: UInt64,
    frameLen: UInt32,
    into dest: UnsafeMutableRawBufferPointer
) throws {
    var head = [UInt8](repeating: 0, count: 5)
    try head.withUnsafeMutableBytes { raw in
        try backing.readExact(at: frameOffset, into: raw, operation: "read a bundle frame header")
    }
    let onDiskLen = readU32BE(head, at: 0)
    guard onDiskLen == frameLen else {
        throw invalid("a bundle frame length does not match its index entry")
    }
    guard head[4] == storedFrameTag(kind) else {
        throw invalid("a bundle frame tag does not match its index entry")
    }
    switch kind {
    case .record:
        if !dest.isEmpty {
            dest[0] = head[4]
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

/// A read-only `Store` backed directly by a `SCIONIC\x02` indexed bundle.
///
/// Opening a bundle performs O(1) seeks to validate the magic header, footer
/// trailer, end-of-frames sentinel, and root record. Subsequent lookups binary
/// search the sorted fixed-width index in O(log N) seeks per lookup with O(1)
/// memory, so large bundles can be inspected, verified, read by range, or
/// served via `Responder` without unpacking them first.
///
/// Like any `Store`, low-level `get`, `lend`, and `readInto` calls check frame
/// bounds, kind, and length without re-hashing every returned payload;
/// higher-level readers (`verify`, `lookup`, `readFile`, `Responder`) verify
/// every hash against a trusted root or target. Callers invoking `get` directly
/// on an untrusted bundle must check the hash themselves.
public final class BundleStore: Store, @unchecked Sendable {
    private let backingLock = Lock()
    private let backing: any BundleBacking
    private let scratchLock = Lock()
    private var scratch: [UInt8] = []

    /// The root of the tree held in this bundle.
    public let root: Root
    /// The hash algorithm used by this bundle.
    public let alg: HashAlg
    /// How many unique indexed objects (record, lists, and chunks) this bundle
    /// holds.
    public let entryCount: UInt64

    private let framesEnd: UInt64
    private let indexOffset: UInt64

    /// Opens an indexed `SCIONIC\x02` bundle file on disk as a read-only `Store`.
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

        let entryWidth = UInt64(bundleEntryBytes(alg))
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
        let width = bundleEntryBytes(alg)
        var raw = [UInt8](repeating: 0, count: width)
        try readExactBytes(backing, at: indexOffset, count: width, into: &raw, operation: "read a bundle index entry")
        let (kind0, offset0, len0) = decodeIndexEntry(alg, raw)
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

        // Read and verify the root record frame at offset 8.
        var recordBytes = [UInt8](repeating: 0, count: len0Int)
        try recordBytes.withUnsafeMutableBytes { dest in
            try readFramePayload(backing, kind: .record, frameOffset: offset0, frameLen: len0, into: dest)
        }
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
        self.framesEnd = framesEnd
        self.indexOffset = indexOffset
    }

    /// Closes the underlying file handle or releases the in-memory buffer.
    /// Safe to call more than once.
    public func close() {
        backingLock.withLock {
            backing.close()
        }
    }

    deinit {
        backing.close()
    }

    private func lookupLocked(_ kind: Stored, _ hash: Hash) throws -> (offset: UInt64, frameLen: UInt32)? {
        guard !backing.isClosed else {
            throw invalid("a bundle store is closed")
        }
        if hash.alg != alg {
            return nil
        }
        let targetTag = storedFrameTag(kind)
        let dlen = alg.digestLen
        let width = bundleEntryBytes(alg)
        var raw = [UInt8](repeating: 0, count: width)
        var lo: UInt64 = 0
        var hi: UInt64 = entryCount
        return try hash.withUnsafeBytes { targetDigest in
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let pos = indexOffset + mid * UInt64(width)
                try raw.withUnsafeMutableBytes { dest in
                    try backing.readExact(at: pos, into: dest, operation: "read a bundle index entry")
                }
                let (entryTag, frameOffset, frameLen) = decodeIndexEntry(alg, raw)
                let cmp = compareIndexKey(
                    entryTag: entryTag,
                    raw: raw,
                    digestLen: dlen,
                    targetTag: targetTag,
                    targetDigest: targetDigest
                )
                if cmp < 0 {
                    lo = mid + 1
                } else if cmp > 0 {
                    hi = mid
                } else {
                    try validateFrameBounds(
                        alg: alg,
                        framesEnd: framesEnd,
                        tag: entryTag,
                        frameOffset: frameOffset,
                        frameLen: frameLen
                    )
                    return (frameOffset, frameLen)
                }
            }
            return nil
        }
    }

    private func takeScratch() -> [UInt8] {
        scratchLock.withLock {
            var buf: [UInt8] = []
            swap(&buf, &scratch)
            return buf
        }
    }

    private func returnScratch(_ buf: [UInt8]) {
        if buf.capacity > Scionic.maxChunkBytes {
            return
        }
        scratchLock.withLock {
            if scratch.capacity < buf.capacity {
                scratch = buf
            }
        }
    }

    public func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
        throw invalid("a bundle store is read-only")
    }

    public func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
        try backingLock.withLock {
            guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                return nil
            }
            let rawLen = payloadLen(kind, frameLen)
            guard let len = Int(exactly: rawLen) else {
                throw ScionicError.allocationFailed(resource: "a bundle frame", requested: rawLen)
            }
            var buf = [UInt8](repeating: 0, count: len)
            try buf.withUnsafeMutableBytes { dest in
                try readFramePayload(backing, kind: kind, frameOffset: offset, frameLen: frameLen, into: dest)
            }
            return buf
        }
    }

    public func lend(_ kind: Stored, _ hash: Hash, to body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        var buf = takeScratch()
        let found: Bool
        do {
            found = try backingLock.withLock {
                guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                    return false
                }
                let rawLen = payloadLen(kind, frameLen)
                guard let len = Int(exactly: rawLen) else {
                    throw ScionicError.allocationFailed(resource: "a bundle frame", requested: rawLen)
                }
                buf.removeAll(keepingCapacity: true)
                if buf.capacity < len {
                    buf.reserveCapacity(len)
                }
                buf.append(contentsOf: repeatElement(0, count: len))
                try buf.withUnsafeMutableBytes { dest in
                    try readFramePayload(backing, kind: kind, frameOffset: offset, frameLen: frameLen, into: dest)
                }
                return true
            }
        } catch {
            returnScratch(buf)
            throw error
        }
        defer { returnScratch(buf) }
        guard found else {
            return false
        }
        try buf.withUnsafeBytes(body)
        return true
    }

    public func readInto(_ kind: Stored, _ hash: Hash, _ into: UnsafeMutableRawBufferPointer) throws -> UInt64? {
        try backingLock.withLock {
            guard let (offset, frameLen) = try lookupLocked(kind, hash) else {
                return nil
            }
            let len = payloadLen(kind, frameLen)
            if len == UInt64(into.count) {
                try readFramePayload(backing, kind: kind, frameOffset: offset, frameLen: frameLen, into: into)
            }
            return len
        }
    }

    public func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
        try backingLock.withLock {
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
