// What changed between two trees.

import Foundation
import XCTest
@testable import ScionicMerkleTree

final class DiffTests: XCTestCase {
    func testEachChangeIsListedOnceByItsPath() throws {
        let temp = try TempDir("diff")
        let folder = try sampleFolder(temp.path, "sample")
        let store = MemoryStore()
        let old = try build(store, path: folder, options: smallOptions())
        XCTAssertEqual(try diff(store, old: old, new: old), [])

        // One chunk of a file changes.
        var model = corpusBytes("model", 1_000)
        model.replaceSubrange(320..<336, with: corpusBytes("changed", 16))
        try writeFile(folder + "/weights/model.bin", model)
        // A file gets another name.
        try FileManager.default.moveItem(atPath: folder + "/readme.txt", toPath: folder + "/notes.txt")
        // A folder comes, with two files in it, and a folder goes.
        try writeFile(folder + "/more/one.bin", corpusBytes("one", 40))
        try writeFile(folder + "/more/two.bin", corpusBytes("two", 40))
        try FileManager.default.removeItem(atPath: folder + "/data")
        // A file becomes a folder of the same name.
        try FileManager.default.removeItem(atPath: folder + "/empty.bin")
        try writeFile(folder + "/empty.bin/inside", bytes("no longer empty"))
        let new = try build(store, path: folder, options: smallOptions())

        let changes = try diff(store, old: old, new: new)
        let listed = changes.map { change -> String in
            switch change {
            case .added: return "\(change.path) added"
            case .removed: return "\(change.path) removed"
            case .changed: return "\(change.path) changed"
            }
        }
        XCTAssertEqual(listed, [
            "data removed",
            "empty.bin removed",
            "empty.bin added",
            "more added",
            "notes.txt added",
            "readme.txt removed",
            "weights/model.bin changed",
        ])
        for change in changes {
            switch change {
            case let .added(path, entry):
                XCTAssertEqual(try lookup(store, new, path: path), entry)
            case let .removed(path, entry):
                XCTAssertEqual(try lookup(store, old, path: path), entry)
            case let .changed(path, was, now):
                XCTAssertEqual(try lookup(store, old, path: path), was)
                XCTAssertEqual(try lookup(store, new, path: path), now)
                XCTAssertNotEqual(was.hash, now.hash)
                XCTAssertEqual(was.kind, .file)
                XCTAssertEqual([was.size, now.size], [1_000, 1_000])
            }
        }
        // The file that got another name is the same file.
        guard case let .added(_, notes) = changes[4], case let .removed(_, readme) = changes[5] else {
            return XCTFail("not the rename")
        }
        XCTAssertEqual(notes.target, readme.target)

        // The other way round, what was added is removed.
        let back = try diff(store, old: new, new: old)
        XCTAssertEqual(back.count, changes.count)
        if case let .removed(path, _) = back[3] {
            XCTAssertEqual(path, "more")
        } else {
            XCTFail("\(back[3])")
        }

        // What is the same in both trees is not read: the comparison works without
        // the folder that did not change, and without any file.
        let shards = try XCTUnwrap(lookup(store, new, path: "weights/shards"))
        try store.remove(.folderList, shards.hash)
        for hash in store.hashes(.fileList) {
            try store.remove(.fileList, hash)
        }
        for hash in store.hashes(.chunk) {
            try store.remove(.chunk, hash)
        }
        XCTAssertEqual(try diff(store, old: old, new: new), changes)
        // A folder that did change is needed.
        let weights = try XCTUnwrap(lookup(store, new, path: "weights"))
        try store.remove(.folderList, weights.hash)
        assertFails(try diff(store, old: old, new: new), "missing")
    }

    func testExtraDataThatChangedIsAChange() throws {
        let temp = try TempDir("diff-extra")
        let folder = try sampleFolder(temp.path, "sample")
        let store = MemoryStore()
        func tagged(_ tag: String) throws -> Root {
            try build(store, path: folder, options: smallOptions()) { _, name, _ in
                name == "weights" || name == "readme.txt" ? try ExtraData().with("tag", text: tag) : ExtraData()
            }
        }
        let (old, new) = (try tagged("one"), try tagged("two"))
        XCTAssertNotEqual(old, new)
        let changes = try diff(store, old: old, new: new)
        XCTAssertEqual(changes.map(\.path), ["readme.txt", "weights"])
        for change in changes {
            guard case let .changed(_, was, now) = change else {
                XCTFail("\(change)")
                continue
            }
            // The thing itself is the same. What is said about it differs.
            XCTAssertEqual(was.target, now.target)
            XCTAssertEqual(was.extra.text("tag"), "one")
            XCTAssertEqual(now.extra.text("tag"), "two")
        }
    }

    func testTreesWithAFileOnTopHaveNoEntriesToCompare() throws {
        let store = MemoryStore()
        let builder = Builder(store: store, chunking: smallChunks())
        let one = try builder.file(bytes: bytes("one"))
        let two = try builder.file(bytes: bytes("two"))
        let folder = try builder.folder([])
        func finish(_ top: Target, _ extra: ExtraData = ExtraData()) throws -> Root {
            try Builder(store: store, chunking: smallChunks()).finish(top: top, extra: extra)
        }
        let (first, second, empty) = (try finish(one), try finish(two), try finish(folder))
        // The same file under two records is the same tree to compare.
        let firstAgain = try finish(one, ExtraData().with("name", text: "again"))
        XCTAssertNotEqual(first, firstAgain)
        XCTAssertEqual(try diff(store, old: first, new: firstAgain), [])
        assertFails(try diff(store, old: first, new: second))
        assertFails(try diff(store, old: first, new: empty))
        assertFails(try diff(store, old: empty, new: second))
        XCTAssertEqual(try diff(store, old: empty, new: empty), [])
    }

    func testDiffWorksForSHA3_512AndRefusesMixedAlgorithms() throws {
        let temp = try TempDir("diff-sha3")
        let folder = try sampleFolder(temp.path, "sample")
        let store = MemoryStore()
        let old256 = try build(store, path: folder, options: smallOptions(hash: .sha256))
        let old512 = try build(store, path: folder, options: smallOptions(hash: .sha3_512))
        XCTAssertEqual(try diff(store, old: old512, new: old512), [])

        try writeFile(folder + "/added.txt", bytes("brand new"))
        let new512 = try build(store, path: folder, options: smallOptions(hash: .sha3_512))
        let changes = try diff(store, old: old512, new: new512)
        XCTAssertEqual(changes.map(\.path), ["added.txt"])
        if case let .added(path, entry) = changes[0] {
            XCTAssertEqual(path, "added.txt")
            XCTAssertEqual(entry.alg, .sha3_512)
        } else {
            XCTFail("\(changes)")
        }

        // Diffing trees of different hash algorithms is refused.
        assertFails(try diff(store, old: old256, new: old512), "invalidData")
        assertFails(try diff(store, old: old512, new: old256), "invalidData")
    }

    func testDiffRejectsMismatchedFolderSizeWithoutExponentialBlowup() throws {
        let store = MemoryStore()
        let builder = Builder(store: store, chunking: smallChunks())
        let file = try builder.file(bytes: bytes("hello"))
        let leaf = try builder.folder([Entry(name: "f", target: file)])
        var oldCur = leaf
        for _ in 0..<24 {
            oldCur = try builder.folder([
                Entry(name: "a", target: oldCur),
                Entry(name: "b", target: oldCur),
            ])
        }
        let oldRoot = try builder.finish(top: oldCur)

        // Forge an unverified second tree whose inner folder claims size + 1 for the same hash.
        let lyingLeaf = Target(kind: .folder, hash: leaf.hash, size: leaf.size + 1)
        var newCur = lyingLeaf
        for _ in 0..<24 {
            let list = try FolderList(alg: .sha256, entries: [
                Entry(name: "a", target: newCur),
                Entry(name: "b", target: newCur),
            ])
            try store.put(.folderList, list.hash, list.encode())
            newCur = list.target
        }
        let forgedRecord = try Record(top: newCur, totals: Totals(), chunking: smallChunks()).encode()
        let newRoot = Root.of(alg: .sha256, record: forgedRecord)
        try store.put(.record, newRoot.hash, forgedRecord)

        // Must reject on the mismatched size immediately instead of recursing 2^24 times.
        assertFails(try diff(store, old: oldRoot, new: newRoot, most: 10), "sizeMismatch")
    }

    func testDiffBoundsChangeBytesAndMemoizesRepeatedFolderPairs() throws {
        let store = MemoryStore()
        let builder = Builder(store: store, chunking: smallChunks())
        let f1 = try builder.file(bytes: bytes("v1"))
        let f2 = try builder.file(bytes: bytes("v2"))
        var bigExtra = ExtraData()
        for i in 0..<30 {
            try bigExtra.insert("k" + padded(i, 2), [UInt8](repeating: UInt8(ascii: "x"), count: 1000))
        }
        // 1 changed entry with ~30 KB extra data (~60 KB per .changed).
        let oldLeaf = try builder.folder([Entry(name: "item", target: f1, extra: bigExtra)])
        let newLeaf = try builder.folder([Entry(name: "item", target: f2, extra: bigExtra)])
        var oldCur = oldLeaf
        var newCur = newLeaf
        // 2^12 = 4,096 places -> 4,096 * 60 KB = ~240 MB > 64 MiB byte cap.
        for _ in 0..<12 {
            oldCur = try builder.folder([
                Entry(name: "a", target: oldCur),
                Entry(name: "b", target: oldCur),
            ])
            newCur = try builder.folder([
                Entry(name: "a", target: newCur),
                Entry(name: "b", target: newCur),
            ])
        }
        let oldRoot = try Builder(store: store, chunking: smallChunks()).finish(top: oldCur)
        let newRoot = try Builder(store: store, chunking: smallChunks()).finish(top: newCur)

        // Small count limit succeeds cleanly with memoization.
        var smallOld = oldLeaf
        var smallNew = newLeaf
        for _ in 0..<4 {
            smallOld = try builder.folder([
                Entry(name: "a", target: smallOld),
                Entry(name: "b", target: smallOld),
            ])
            smallNew = try builder.folder([
                Entry(name: "a", target: smallNew),
                Entry(name: "b", target: smallNew),
            ])
        }
        let sOld = try Builder(store: store, chunking: smallChunks()).finish(top: smallOld)
        let sNew = try Builder(store: store, chunking: smallChunks()).finish(top: smallNew)
        XCTAssertEqual(try diff(store, old: sOld, new: sNew, most: 100).count, 16)

        // Byte cap triggers before RAM can explode, even when count limit is 1_000_000.
        assertFails(try diff(store, old: oldRoot, new: newRoot), "limitExceeded")
    }

    func testDiffCursorDFSPreservesPathsAndEvictsFullPairCache() throws {
        // Counting store tracks how many times each folderList is loaded.
        final class CountingStore: Store, @unchecked Sendable {
            let inner = MemoryStore()
            let folderGets = Shared<[Hash: Int]>([:])

            func put(_ kind: Stored, _ hash: Hash, _ bytes: UnsafeRawBufferPointer) throws {
                try inner.put(kind, hash, bytes)
            }

            func get(_ kind: Stored, _ hash: Hash) throws -> [UInt8]? {
                if kind == .folderList {
                    folderGets.with { $0[hash, default: 0] += 1 }
                }
                return try inner.get(kind, hash)
            }

            func size(_ kind: Stored, _ hash: Hash) throws -> UInt64? {
                try inner.size(kind, hash)
            }

            func remove(_ kind: Stored, _ hash: Hash) throws {
                try inner.remove(kind, hash)
            }
        }

        let store = CountingStore()
        let builder = Builder(store: store, chunking: smallChunks())

        // Build two distinct changed leaf pairs:
        // - (oldA, newA) fills the small test pair cache first.
        // - (oldB, newB) appears 6 times afterwards; once the cache clears on
        //   overflow, (oldB, newB) must be cached and loaded only once instead
        //   of 6 times.
        let fa1 = try builder.file(bytes: bytes("a-old"))
        let fa2 = try builder.file(bytes: bytes("a-new"))
        let fb1 = try builder.file(bytes: bytes("b-old"))
        let fb2 = try builder.file(bytes: bytes("b-new"))

        let oldA = try builder.folder([Entry(name: "x.txt", target: fa1)])
        let newA = try builder.folder([Entry(name: "x.txt", target: fa2)])
        let oldB = try builder.folder([Entry(name: "y.txt", target: fb1)])
        let newB = try builder.folder([Entry(name: "y.txt", target: fb2)])

        let oldMid = try builder.folder([
            Entry(name: "first", target: oldA),
            Entry(name: "rep1", target: oldB),
            Entry(name: "rep2", target: oldB),
            Entry(name: "rep3", target: oldB),
        ])
        let newMid = try builder.folder([
            Entry(name: "first", target: newA),
            Entry(name: "rep1", target: newB),
            Entry(name: "rep2", target: newB),
            Entry(name: "rep3", target: newB),
        ])

        let oldTop = try builder.folder([
            Entry(name: "alpha", target: oldMid),
            Entry(name: "beta", target: oldB),
            Entry(name: "gamma", target: oldB),
            Entry(name: "omega", target: oldA),
        ])
        let newTop = try builder.folder([
            Entry(name: "alpha", target: newMid),
            Entry(name: "beta", target: newB),
            Entry(name: "gamma", target: newB),
            Entry(name: "omega", target: newA),
        ])

        let oldRoot = try builder.finish(top: oldTop)
        let newRoot = try builder.finish(top: newTop)

        // Reset counters after build/measure.
        store.folderGets.with { $0.removeAll() }

        // A cache limit of 200 bytes fits one leaf pair (128 bytes) and overflows
        // on the second (256 > 200), forcing clear-on-overflow so (oldA, newA) is
        // evicted and (oldB, newB) is cached for all subsequent visits.
        let changes = try findChanges(store, oldRoot, newRoot, Scionic.defaultMaxChanges, pairCacheLimit: 200)
        XCTAssertEqual(changes.map(\.path), [
            "alpha/first/x.txt",
            "alpha/rep1/y.txt",
            "alpha/rep2/y.txt",
            "alpha/rep3/y.txt",
            "beta/y.txt",
            "gamma/y.txt",
            "omega/x.txt",
        ])

        // (oldB, newB) appeared 5 times in a row (alpha/rep1..3, beta, gamma);
        // with clear-on-overflow eviction it was cached after its first appearance
        // and read once, while (oldA, newA) was evicted and re-read at omega.
        let bReads = store.folderGets.with { $0[oldB.hash] ?? 0 }
        let aReads = store.folderGets.with { $0[oldA.hash] ?? 0 }
        XCTAssertEqual(bReads, 1, "repeated pair after cache eviction must be cached, not re-read on every visit")
        XCTAssertEqual(aReads, 2, "earlier pair must have been evicted when cache overflowed")

        // Verify cursor DFS matches full-cache diff identically.
        let fullChanges = try diff(store, old: oldRoot, new: newRoot)
        XCTAssertEqual(changes, fullChanges)

        // Put a 129-deep chain directly into the store to verify diff's depth guard.
        var curOld = try builder.folder([Entry(name: "leaf", target: fa1)])
        var curNew = try builder.folder([Entry(name: "leaf", target: fa2)])
        for _ in 1...Scionic.maxFolderDepth {
            let lo = try FolderList(alg: .sha256, entries: [Entry(name: "d", target: curOld)])
            let ln = try FolderList(alg: .sha256, entries: [Entry(name: "d", target: curNew)])
            try store.put(.folderList, lo.hash, lo.encode())
            try store.put(.folderList, ln.hash, ln.encode())
            curOld = lo.target
            curNew = ln.target
        }
        let deepRecOld = try Record(top: curOld, totals: Totals(), chunking: smallChunks()).encode()
        let deepRecNew = try Record(top: curNew, totals: Totals(), chunking: smallChunks()).encode()
        let deepRootOld = Root.of(alg: .sha256, record: deepRecOld)
        let deepRootNew = Root.of(alg: .sha256, record: deepRecNew)
        try store.put(.record, deepRootOld.hash, deepRecOld)
        try store.put(.record, deepRootNew.hash, deepRecNew)
        assertFails(try diff(store, old: deepRootOld, new: deepRootNew), "tooDeep")
    }
}
