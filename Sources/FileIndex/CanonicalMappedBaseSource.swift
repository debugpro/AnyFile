import Foundation
import SearchCore

/// First publication already has canonical parent rows and normalized names.
/// Assign the same dense initial IDs directly, without first constructing a
/// mutable hierarchy, record pages, identity maps and query-page adapters.
struct CanonicalMappedBaseSource: MappedBaseSource {
    private let scanned: ScannedIndex
    let stableSession: UUID
    let searchRowOrder: [UInt32]?
    private let canonicalRows: [UInt32]?
    var count: Int { scanned.search.count }
    var token: SnapshotToken { scanned.search.token }
    var nextStableID: UInt64 { UInt64(count) + 1 }
    var searchColumns: [SnapshotColumnViews] { [scanned.search.columns] }

    init(_ canonical: CanonicalScan, session: UUID = UUID()) {
        scanned = canonical.scanned; stableSession = session
        searchRowOrder = nil; canonicalRows = nil
    }
    /// Retain scan columns once; only row permutations are materialized.
    init(initial: ScannedIndex, session: UUID = UUID()) throws {
        let order = try CanonicalScan.rowOrder(initial)
        var rows = [UInt32](repeating: 0, count: order.count)
        for (canonical, original) in order.enumerated() { rows[Int(original)] = UInt32(canonical) }
        scanned = initial; stableSession = session
        searchRowOrder = order; canonicalRows = rows
    }
    func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
        for row in 0..<count {
            let original = searchRowOrder.map { Int($0[row]) } ?? row
            let parent = scanned.parents[original]
            let canonicalParent = parent == .max ? .max : canonicalRows?[Int(parent)] ?? parent
            let entry = scanned.entry(at: original)
            try visit(MappedBaseRecord(row: row, parent: canonicalParent,
                metadata: entry.metadata, observation: entry.observation,
                stableID: UInt64(row) + 1))
        }
    }
}
