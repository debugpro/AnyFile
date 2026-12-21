import Foundation

/// Experimental density choice. The threshold is provisional until full-size
/// latency/footprint comparisons; it never changes which final rows are compared.
enum ReconciliationDeltaBatch: DeltaBatch {
    case paths(ReferencedDeltaBatch)
    case coordinates(CoordinateDeltaBatch)

    var usedRecordHint: Bool {
        if case .coordinates(let batch) = self { return batch.usedRecordHint }
        return false
    }
    static func incremental(from old: IncrementalTree, to new: IncrementalTree) throws -> ReconciliationDeltaBatch {
        if new.requiresCoordinateChanges {
            return .coordinates(try CoordinateDeltaBatch(from: old.entries, to: new.entries))
        }
        return .paths(DeltaSegment.batch(in: new, paths: new.changedPaths))
    }
    static func make(from old: IncrementalTree, to new: IncrementalTree,
                     previous: PagedFileIndexSnapshot?, coordinatePlan: Bool,
                     touching: Set<String>) throws -> ReconciliationDeltaBatch {
        if !coordinatePlan && !new.requiresCoordinateChanges {
            return .paths(DeltaSegment.reconciliationBatch(from: old, to: new, touching: touching))
        }
        if let previous, let records = try CoordinateDeltaBatch.recordOnly(from: old.entries, to: new.entries,
            previous: previous, hint: new.recordReconciliationHint) { return .coordinates(records) }
        return .coordinates(try CoordinateDeltaBatch(from: old.entries, to: new.entries))
    }

    static func prefersCoordinates(_ scan: DirectoryScan, previousCount: Int, preservedCount: Int = 0) -> Bool {
        guard previousCount > 0, case .referenced(let reference) = scan else { return false }
        let removedLowerBound = Swift.max(0, previousCount - (reference.summary.count + preservedCount))
        let estimated = Swift.max(reference.changes.count, removedLowerBound)
        // ceil(previousCount/4), written without a potentially overflowing sum.
        let threshold = previousCount / 4 + (previousCount % 4 == 0 ? 0 : 1)
        return estimated >= threshold
    }
    func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
        switch self { case .paths(let batch): return batch.verifiedLocalNodes(before: before, after: after)
        case .coordinates(let batch): return batch.verifiedLocalNodes(before: before, after: after) }
    }
    var startIndex: Int { 0 }
    var endIndex: Int {
        switch self { case .paths(let batch): return batch.count
        case .coordinates(let batch): return batch.count }
    }
    subscript(index: Int) -> DeltaChange {
        switch self { case .paths(let batch): return batch[index]
        case .coordinates(let batch): return batch[index] }
    }
    func fullPath(at index: Int, root: String) -> String {
        switch self { case .paths(let batch): return batch.fullPath(at: index, root: root)
        case .coordinates(let batch): return batch.fullPath(at: index, root: root) }
    }
    func entry(at index: Int) -> TreeEntry? {
        switch self { case .paths(let batch): return batch.entry(at: index)
        case .coordinates(let batch): return batch.entry(at: index) }
    }
    func validPath(at index: Int) -> Bool {
        switch self { case .paths(let batch): return batch.validPath(at: index)
        case .coordinates(let batch): return batch.validPath(at: index) }
    }
    func relativePathByteCount(at index: Int) -> Int {
        switch self { case .paths(let batch): return batch.relativePathByteCount(at: index)
        case .coordinates(let batch): return batch.relativePathByteCount(at: index) }
    }
}
