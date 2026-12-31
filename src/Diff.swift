// What changed between two trees.
//
// Two trees are compared folder by folder. Where both have the same hash under
// a name, everything below it is the same, and nothing below it is read.

/// One difference between an old tree and a new one.
public enum Change: Hashable, Sendable {
    /// The new tree has this entry, and the old one has nothing there. A folder
    /// that was added is one change: what is in it is not listed.
    case added(path: String, entry: Entry)
    /// The old tree has this entry, and the new one has nothing there.
    case removed(path: String, entry: Entry)
    /// Both trees have an entry here, and it differs: a file's bytes, or an
    /// entry's extra data. A folder is listed here only for its extra data.
    /// What differs inside it is listed by its own path.
    case changed(path: String, old: Entry, new: Entry)

    /// Where in the tree the change is: names with `/` between them.
    public var path: String {
        switch self {
        case let .added(path, _), let .removed(path, _), let .changed(path, _, _):
            return path
        }
    }
}

extension Scionic {
    /// The most changes that `diff` lists unless it is told otherwise.
    public static let defaultMaxChanges = 1_000_000
}

/// Maximum approximate encoded bytes retained across returned changes (64 MiB)
/// so a DAG repeating large-extra entries cannot exhaust memory within the
/// change-count limit.
private let maxDiffBytes: UInt64 = 64 << 20

/// Maximum approximate bytes retained in the memoized folder-pair diff cache.
private let maxPairCacheBytes: UInt64 = 64 << 20

private func tooMany(_ most: Int, _ found: Int) -> ScionicError {
    .limitExceeded(what: "the changes between two trees", limit: UInt64(max(most, 0)), requested: UInt64(found))
}

private func tooManyBytes(_ bytes: UInt64) -> ScionicError {
    .limitExceeded(what: "the bytes of changes between two trees", limit: maxDiffBytes, requested: bytes)
}

/// Immediate local differences of one `(oldFolder, newFolder)` pair, cached so
/// a repeated pair in a shared DAG is loaded, hashed, and merged at most once.
private enum LocalChange {
    case added(Entry)
    case removed(Entry)
    case changed(Entry, Entry)

    var entryBytes: UInt64 {
        switch self {
        case let .added(e), let .removed(e):
            return UInt64(e.encodedCount)
        case let .changed(o, n):
            return saturatingAddU64(UInt64(o.encodedCount), UInt64(n.encodedCount))
        }
    }

    var name: String {
        switch self {
        case let .added(e), let .removed(e), let .changed(e, _):
            return e.name
        }
    }
}

private struct PairKey: Hashable {
    let old: Target
    let new: Target
}

private final class PairDiff {
    let local: [LocalChange]
    let subfolders: [(name: String, old: Target, new: Target)]
    let approxBytes: UInt64

    init(local: [LocalChange], subfolders: [(name: String, old: Target, new: Target)], approxBytes: UInt64) {
        self.local = local
        self.subfolders = subfolders
        self.approxBytes = approxBytes
    }
}

private func diffFolderPair(_ store: any Store, oldFolder: Target, newFolder: Target) throws -> PairDiff {
    let olds = try folderOf(store, oldFolder).entries
    let news = try folderOf(store, newFolder).entries
    var left = 0
    var right = 0
    var local: [LocalChange] = []
    var subfolders: [(name: String, old: Target, new: Target)] = []
    var approxBytes: UInt64 = 0
    while left < olds.count || right < news.count {
        if right == news.count || (left < olds.count && bytesLess(olds[left].nameBytes, news[right].nameBytes)) {
            let entry = olds[left]
            approxBytes = saturatingAddU64(approxBytes, UInt64(entry.encodedCount))
            local.append(.removed(entry))
            left += 1
        } else if left == olds.count || bytesLess(news[right].nameBytes, olds[left].nameBytes) {
            let entry = news[right]
            approxBytes = saturatingAddU64(approxBytes, UInt64(entry.encodedCount))
            local.append(.added(entry))
            right += 1
        } else {
            let (old, new) = (olds[left], news[right])
            if old.kind != new.kind {
                approxBytes = saturatingAddU64(
                    approxBytes,
                    saturatingAddU64(UInt64(old.encodedCount), UInt64(new.encodedCount))
                )
                local.append(.removed(old))
                local.append(.added(new))
            } else if old.kind == .file {
                if old != new {
                    approxBytes = saturatingAddU64(
                        approxBytes,
                        saturatingAddU64(UInt64(old.encodedCount), UInt64(new.encodedCount))
                    )
                    local.append(.changed(old, new))
                }
            } else {
                if old.target != new.target {
                    approxBytes = saturatingAddU64(
                        approxBytes,
                        saturatingAddU64(UInt64(old.nameBytes.count), 160)
                    )
                    subfolders.append((old.name, old.target, new.target))
                }
                if old.extra != new.extra {
                    approxBytes = saturatingAddU64(
                        approxBytes,
                        saturatingAddU64(UInt64(old.encodedCount), UInt64(new.encodedCount))
                    )
                    local.append(.changed(old, new))
                }
            }
            left += 1
            right += 1
        }
    }
    return PairDiff(local: local, subfolders: subfolders, approxBytes: approxBytes)
}

/// The differences between two trees that a store holds, sorted by the bytes of
/// their paths. Both trees must have a folder on top, or be the same tree.
///
/// A change is listed at every place it has. A tree keeps a folder once, however
/// many places the folder has in it, so two small trees can differ at more
/// places than any list holds. More than `most` changes (or more than 64 MiB of
/// change data) are an error, found as soon as the limit is crossed.
public func diff(_ store: any Store, old: Root, new: Root, most: Int = Scionic.defaultMaxChanges) throws -> [Change] {
    let changes = try findChanges(store, old, new, most)
    if changes.count > most {
        throw tooMany(most, changes.count)
    }
    return changes
}

/// The differences, sorted by path. Stops as soon as more than `most` changes
/// or more than `maxDiffBytes` of change data are accumulated, and memoizes
/// unique `(oldFolder, newFolder)` pairs so repeated subtrees are decoded once.
private func findChanges(_ store: any Store, _ old: Root, _ new: Root, _ most: Int) throws -> [Change] {
    guard old.alg == new.alg else {
        throw invalid("trees built with different hash algorithms cannot be compared")
    }
    let oldTop = try recordOf(store, old).top
    let newTop = try recordOf(store, new).top
    if oldTop == newTop {
        return []
    }
    if oldTop.kind != .folder || newTop.kind != .folder {
        throw invalid("a tree with a file on top has no entries to compare")
    }
    // Each change with the bytes of its path, by which they are sorted.
    var changes: [(path: [UInt8], change: Change)] = []
    var changeBytes: UInt64 = 0
    var pairCache: [PairKey: PairDiff] = [:]
    var pairCacheBytes: UInt64 = 0
    var pending: [(old: Target, new: Target, prefix: String, depth: Int)] = [(oldTop, newTop, "", 1)]
    while let (oldFolder, newFolder, prefix, depth) = pending.popLast() {
        if changes.count > most {
            throw tooMany(most, changes.count)
        }
        if depth > Scionic.maxFolderDepth {
            throw ScionicError.tooDeep(limit: Scionic.maxFolderDepth)
        }
        let key = PairKey(old: oldFolder, new: newFolder)
        let pair: PairDiff
        if let cached = pairCache[key] {
            pair = cached
        } else {
            let computed = try diffFolderPair(store, oldFolder: oldFolder, newFolder: newFolder)
            let nextCache = saturatingAddU64(pairCacheBytes, max(computed.approxBytes, 128))
            if nextCache <= maxPairCacheBytes {
                pairCacheBytes = nextCache
                pairCache[key] = computed
            }
            pair = computed
        }
        for item in pair.local {
            let path = prefix + item.name
            let pathBytes = Array(path.utf8)
            changeBytes = saturatingAddU64(
                saturatingAddU64(changeBytes, UInt64(pathBytes.count)),
                item.entryBytes
            )
            if changeBytes > maxDiffBytes {
                throw tooManyBytes(changeBytes)
            }
            let change: Change
            switch item {
            case let .added(entry):
                change = .added(path: path, entry: entry)
            case let .removed(entry):
                change = .removed(path: path, entry: entry)
            case let .changed(oldEntry, newEntry):
                change = .changed(path: path, old: oldEntry, new: newEntry)
            }
            changes.append((pathBytes, change))
            if changes.count > most {
                throw tooMany(most, changes.count)
            }
        }
        for (name, oldChild, newChild) in pair.subfolders {
            pending.append((oldChild, newChild, prefix + name + "/", depth + 1))
        }
    }
    // Sorted by the bytes of the paths, and where two changes share a path, a
    // removal before the addition that took its place.
    return changes.enumerated().sorted { a, b in
        if a.element.path != b.element.path {
            return bytesLess(a.element.path, b.element.path)
        }
        return a.offset < b.offset
    }.map(\.element.change)
}
