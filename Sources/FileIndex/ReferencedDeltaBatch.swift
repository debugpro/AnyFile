import Foundation

/// Zero-based immutable changes. Array remains the independent/reference input;
/// production batches can borrow records instead of copying one per change.
protocol DeltaBatch: RandomAccessCollection where Index == Int, Element == DeltaChange {
    func fullPath(at index: Int, root: String) -> String
    func entry(at index: Int) -> TreeEntry?
    func validPath(at index: Int) -> Bool
    func relativePathByteCount(at index: Int) -> Int
    func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes?
}
extension DeltaBatch {
    func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? { nil }
    func fullPath(at index: Int, root: String) -> String {
        (root == "/" ? "/" : root + "/") + self[index].relativePath
    }
    func entry(at index: Int) -> TreeEntry? { self[index].entry }
    func validPath(at index: Int) -> Bool { DeltaSegment.validPath(self[index].relativePath) }
    func relativePathByteCount(at index: Int) -> Int { self[index].relativePath.utf8.count }
}
extension Array: DeltaBatch where Element == DeltaChange {}

/// A transient transaction view, never stored in a published query page. The
/// captured COW table fixes the coordinate generation, including record pages,
/// until all consumers finish. Zero denotes a deletion, not the virtual root.
struct ReferencedDeltaBatch: DeltaBatch {
    private let paths: [String]
    private let locals: [UInt32]
    private let entries: EntryTable
    private let prefixBytes: Int
    var startIndex: Int { 0 }
    var endIndex: Int { paths.count }
    var coordinateBytes: Int { locals.count * MemoryLayout<UInt32>.stride }

    init(sortedFullPaths: [String], entries: EntryTable) {
        self.entries = entries
        prefixBytes = entries.root == "/" ? 1 : entries.root.utf8.count + 1
        var locals: [UInt32] = []
        locals.reserveCapacity(sortedFullPaths.count)
        var lookup = entries.makePathLookup()
        for path in sortedFullPaths {
            locals.append(UInt32(lookup.localNode(at: path) ?? 0))
        }
        // Keep the original strings shared with the dirty set and sorting
        // buffer. Copying their relative suffixes duplicates most path bytes.
        paths = sortedFullPaths; self.locals = locals
    }
    subscript(_ position: Int) -> DeltaChange {
        DeltaChange(relativePath: String(decoding: paths[position].utf8.dropFirst(prefixBytes), as: UTF8.self),
            entry: entry(at: position))
    }
    func fullPath(at index: Int, root: String) -> String {
        if recoveryPathEqual(root, entries.root) { return paths[index] }
        // Preserve the Array API's root-relative interpretation for callers
        // supplying another root; normal production consumers share this root.
        return (root == "/" ? "/" : root + "/") + self[index].relativePath
    }
    func entry(at index: Int) -> TreeEntry? {
        let local = locals[index]
        return local == 0 ? nil : entries.entry(atNode: UInt64(local))
    }
    func validPath(at index: Int) -> Bool {
        DeltaSegment.validPathBytes(paths[index].utf8.dropFirst(prefixBytes))
    }
    func relativePathByteCount(at index: Int) -> Int {
        Swift.max(0, paths[index].utf8.count - prefixBytes)
    }
}

extension DeltaSegment {
    static func batch(in tree: IncrementalTree, paths: Set<String>) -> ReferencedDeltaBatch {
        ReferencedDeltaBatch(sortedFullPaths: paths.sorted(by: recoveryPathPrecedes), entries: tree.entries)
    }
    static func reconciliationBatch(from old: IncrementalTree, to new: IncrementalTree,
                                    touching paths: Set<String>,
                                    oldIdentities: EntryIdentities? = nil,
                                    newIdentities: EntryIdentities? = nil) -> ReferencedDeltaBatch {
        // Filter directly to the sort buffer: no intermediate Set<String>, nor
        // a sorted array of full TreeEntry records. Retain recycled-coordinate
        // and rebound-identity changes even when metadata/observations match.
        var oldLookup = old.entries.makePathLookup(), newLookup = new.entries.makePathLookup()
        // Sort before PathLookup so adjacent siblings share cached ancestor walks
        // instead of re-descending from "/" in random Set hash order.
        let ordered = paths.sorted(by: recoveryPathPrecedes)
        var changed: [String] = []
        changed.reserveCapacity(ordered.count)
        for path in ordered {
            let before = oldLookup.localNode(at: path), after = newLookup.localNode(at: path)
            let identityChanged: Bool
            if let oldIdentities, let newIdentities, let before, let after {
                identityChanged = oldIdentities.stableID(atLocal: before) != newIdentities.stableID(atLocal: after)
            } else { identityChanged = false }
            if before != after || identityChanged || !observedEqual(before.flatMap { old.entries.entry(atNode: $0) },
                after.flatMap { new.entries.entry(atNode: $0) }) { changed.append(path) }
        }
        return ReferencedDeltaBatch(sortedFullPaths: changed, entries: new.entries)
    }
}
