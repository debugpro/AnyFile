import Foundation

/// Only this file can create a witness, after matching both captured views.
/// Strong table values keep the marker objects alive, avoiding pointer reuse.
struct VerifiedLocalNodes {
    private let references: [LocalNodePair]
    private let beforeView: EntryTable
    private let afterView: EntryTable
    fileprivate init(references: [LocalNodePair], before: EntryTable, after: EntryTable) {
        self.references = references; beforeView = before; afterView = after
    }
    var count: Int { references.count }
    func matches(before old: EntryTable, after new: EntryTable) -> Bool {
        beforeView.sameStorageView(as: old) && afterView.sameStorageView(as: new)
    }
    func before(at row: Int) -> UInt32 { references[row].before }
    func after(at row: Int) -> UInt32 { references[row].after }
}

/// Experimental full-tree comparison: no retained full-path collection. Local
/// coordinates are meaningful only in the two immutable captured generations.
/// Never serialize these references or treat them as durable file identities.
struct CoordinateDeltaBatch: DeltaBatch {
    private let before: EntryTable
    private let after: EntryTable
    private let references: [LocalNodePair]
    private let fallback: ReferencedDeltaBatch?
    let usedRecordHint: Bool
    var usesPathFallback: Bool { fallback != nil }
    private let pathCache = CoordinatePathCache()
    private let prefixBytes: Int
    var startIndex: Int { 0 }
    var endIndex: Int { fallback?.count ?? references.count }
    var coordinateBytes: Int { fallback?.coordinateBytes ?? references.count * MemoryLayout<LocalNodePair>.stride }

    init(from before: EntryTable, to after: EntryTable,
         oldIdentities: EntryIdentities? = nil, newIdentities: EntryIdentities? = nil) throws {
        guard before.lineage == after.lineage, recoveryPathEqual(before.root, after.root) else {
            throw invalidIndex("coordinate delta requires the same local lineage and root")
        }
        self.before = before; self.after = after
        usedRecordHint = false
        prefixBytes = before.root == "/" ? 1 : before.root.utf8.count + 1
        var removed: [UInt32] = []
        var updated: [LocalNodePair] = []
        var newLookup = after.makePathLookup(), oldLookup = before.makePathLookup()
        var oldCursor = before.makeCanonicalCursor(), newCursor = after.makeCanonicalCursor()
        while let row = oldCursor.next() {
            // A canonical spelling alias may still resolve in the final tree.
            // Preserve the established path lookup semantics in that case.
            if newLookup.localNode(at: row.path) == nil { removed.append(row.id) }
        }
        while let row = newCursor.next() {
            let old = oldLookup.localNode(at: row.path)
            let identityChanged: Bool
            if let oldIdentities, let newIdentities, let old {
                identityChanged = oldIdentities.stableID(atLocal: old) != newIdentities.stableID(atLocal: UInt64(row.id))
            } else { identityChanged = false }
            if old != UInt64(row.id) || identityChanged || !observedEqual(old.flatMap { before.entry(atNode: $0) },
                                                      after.entry(atNode: UInt64(row.id))) {
                if let old, let path = before.pathUTF8(atNode: old), !recoveryPathEqual(path, row.path) {
                    // Canonical-equivalent paths can retain the old Set member's
                    // raw spelling. Keep the established full-path route when
                    // a changed row crosses that spelling boundary.
                    references = []
                    fallback = Self.pathFallback(before: before, after: after,
                        oldIdentities: oldIdentities, newIdentities: newIdentities)
                    return
                }
                updated.append(try LocalNodePair(before: UInt32(old ?? 0), after: row.id))
            }
        }
        var result: [LocalNodePair] = []
        result.reserveCapacity(removed.count + updated.count)
        var i = 0, j = 0
        var oldPath = removed.first.flatMap { before.pathUTF8(atNode: UInt64($0)) }
        var newPath = updated.first.flatMap { after.pathUTF8(atNode: UInt64($0.after)) }
        while i < removed.count || j < updated.count {
            if let left = oldPath, let right = newPath, recoveryPathEqual(left, right) {
                throw invalidIndex("coordinate delta has conflicting final paths")
            }
            if j == updated.count || (i < removed.count && recoveryPathPrecedes(oldPath!, newPath!)) {
                result.append(try LocalNodePair(before: removed[i], after: 0)); i += 1
                oldPath = i < removed.count ? before.pathUTF8(atNode: UInt64(removed[i])) : nil
            } else {
                result.append(updated[j]); j += 1
                newPath = j < updated.count ? after.pathUTF8(atNode: UInt64(updated[j].after)) : nil
            }
        }
        references = result
        fallback = nil
    }

    private init(before: EntryTable, after: EntryTable, recordReferences: [LocalNodePair]) {
        self.before = before; self.after = after; references = recordReferences
        fallback = nil; usedRecordHint = true
        prefixBytes = before.root == "/" ? 1 : before.root.utf8.count + 1
    }

    /// The selector certifies that no edge, membership or directory-type change
    /// occurred. Published row order supplies canonical order without two full
    /// hierarchy walks. Missing provenance falls back, never drops selected rows.
    static func recordOnly(from before: EntryTable, to after: EntryTable,
                           previous: PagedFileIndexSnapshot, hint: RecordReconciliationHint?) throws -> CoordinateDeltaBatch? {
        guard let hint, hint.matches(before: before, after: after),
              before.lineage == after.lineage, recoveryPathEqual(before.root, after.root),
              before.count == after.count, previous.count == before.count,
              let ids = previous.identities, ids.entryTable.sameStorageView(as: before) else { return nil }
        var result: [LocalNodePair] = []; result.reserveCapacity(hint.changedCount)
        var previousPath: String?
        for page in previous.pages {
            guard page.entries.lineage == before.lineage else { return nil }
            for row in page.paths.indices {
                guard let local = page.entries.localNode(at: row) else { return nil }
                guard hint.contains(local) else { continue }
                let path = page.paths[row]
                guard let bound = before.pathUTF8(atNode: UInt64(local)), recoveryPathEqual(path, bound),
                      observedEqual(page.entries[row], before.entry(atNode: UInt64(local))),
                      after.containsNode(UInt64(local)),
                      previousPath.map({ recoveryPathPrecedes($0, path) }) ?? true else { return nil }
                result.append(try LocalNodePair(before: local, after: local))
                previousPath = path
            }
        }
        guard result.count == hint.changedCount else { return nil }
        return CoordinateDeltaBatch(before: before, after: after, recordReferences: result)
    }

    func verifiedLocalNodes(before old: EntryTable, after new: EntryTable) -> VerifiedLocalNodes? {
        guard fallback == nil, before.sameStorageView(as: old), after.sameStorageView(as: new) else { return nil }
        return VerifiedLocalNodes(references: references, before: before, after: after)
    }
    private static func pathFallback(before: EntryTable, after: EntryTable,
                                     oldIdentities: EntryIdentities? = nil,
                                     newIdentities: EntryIdentities? = nil) -> ReferencedDeltaBatch {
        let touched = Set(before.keys).union(after.keys)
        var oldLookup = before.makePathLookup(), newLookup = after.makePathLookup()
        var changed: [String] = []
        for path in touched {
            let old = oldLookup.localNode(at: path), new = newLookup.localNode(at: path)
            let identityChanged: Bool
            if let oldIdentities, let newIdentities, let old, let new {
                identityChanged = oldIdentities.stableID(atLocal: old) != newIdentities.stableID(atLocal: new)
            } else { identityChanged = false }
            if old != new || identityChanged || !observedEqual(old.flatMap { before.entry(atNode: $0) },
                                            new.flatMap { after.entry(atNode: $0) }) { changed.append(path) }
        }
        changed.sort(by: recoveryPathPrecedes)
        return ReferencedDeltaBatch(sortedFullPaths: changed, entries: after)
    }
    private func path(at index: Int) -> String {
        pathCache.value(at: index) {
            let reference = references[index]
            let source = reference.after == 0 ? before : after
            let local = reference.after == 0 ? reference.before : reference.after
            return source.pathUTF8(atNode: UInt64(local))!
        }
    }
    subscript(index: Int) -> DeltaChange {
        if let fallback { return fallback[index] }
        return DeltaChange(relativePath: String(decoding: path(at: index).utf8.dropFirst(prefixBytes), as: UTF8.self),
                    entry: entry(at: index))
    }
    func fullPath(at index: Int, root: String) -> String {
        if let fallback { return fallback.fullPath(at: index, root: root) }
        if recoveryPathEqual(root, after.root) { return path(at: index) }
        return (root == "/" ? "/" : root + "/") + self[index].relativePath
    }
    func entry(at index: Int) -> TreeEntry? {
        if let fallback { return fallback.entry(at: index) }
        let reference = references[index]
        return reference.after == 0 ? nil : after.entry(atNode: UInt64(reference.after))
    }
    func validPath(at index: Int) -> Bool {
        if let fallback { return fallback.validPath(at: index) }
        return DeltaSegment.validPathBytes(path(at: index).utf8.dropFirst(prefixBytes))
    }
    func relativePathByteCount(at index: Int) -> Int {
        if let fallback { return fallback.relativePathByteCount(at: index) }
        return Swift.max(0, path(at: index).utf8.count - prefixBytes)
    }
}
