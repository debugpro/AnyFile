import Foundation
import SearchCore

/// Dense compaction from one immutable hierarchy and its verified stable IDs.
/// Blocked coordinate order and directory-only parent rows avoid dense maps.
/// Search normalization lives only for a bounded block during each writer pass.
struct CanonicalTreeMappedSource: StreamedMappedBaseSource {
    private let entries: EntryTable
    private let identities: EntryIdentities
    private let order: BlockedNodeOrder
    private let rows: DirectoryRowIndex
    let token: SnapshotToken
    var count: Int { order.count }
    var stableSession: UUID { identities.session }
    var nextStableID: UInt64 { identities.nextID }
    /// Logical payload, excluding collection capacity and the transient seen bitmap.
    var translationBytes: Int { order.storageBytes + rows.storageBytes }
    static let blockRows = 1024

    /// Parent keys are canonical row + 1; zero is the virtual root. Only this
    /// concrete source exposes the inventory built from its immutable records.
    func parentRowBitmap() -> [UInt64] {
        var flags = [UInt64](repeating: 0, count: (count + 1 + 63) / 64)
        flags[0] = 1
        rows.forEachCanonicalRow { row in
            let parent = Int(row) + 1
            flags[parent >> 6] |= UInt64(1) << (parent & 63)
        }
        return flags
    }

    /// A forwarded witness alone cannot certify the accessors or completeness
    /// of an arbitrary batch. These concrete types own both immutable views.
    static func hasCompleteChanges(_ changes: some DeltaBatch, before: EntryTable,
                                   after: EntryTable, root: String) -> Bool {
        guard recoveryPathEqual(root, before.root), recoveryPathEqual(root, after.root) else { return false }
        let proof: VerifiedLocalNodes?
        if let batch = changes as? CoordinateDeltaBatch {
            proof = batch.verifiedLocalNodes(before: before, after: after)
        } else if let batch = changes as? ReconciliationDeltaBatch {
            proof = batch.verifiedLocalNodes(before: before, after: after)
        } else { return false }
        return proof.map { $0.count == changes.count && $0.matches(before: before, after: after) } ?? false
    }

    /// Record-only reconciliation already reuses its old search columns. Keep
    /// that existing path rather than allocating canonical row translations.
    static func hasStructuralChanges(_ changes: some DeltaBatch, before: EntryTable,
                                     after: EntryTable, root: String) -> Bool {
        if let batch = changes as? CoordinateDeltaBatch, batch.usedRecordHint { return false }
        if let batch = changes as? ReconciliationDeltaBatch, batch.usedRecordHint { return false }
        guard hasCompleteChanges(changes, before: before, after: after, root: root),
              let proof = changes.verifiedLocalNodes(before: before, after: after) else { return false }
        for row in changes.indices where proof.before(at: row) == 0 || proof.after(at: row) == 0 { return true }
        return false
    }

    init(entries: EntryTable, identities: EntryIdentities, token: SnapshotToken) throws {
        guard entries.sameStorageView(as: identities.entryTable), identities.token == token,
              entries.count < Int(UInt32.max), entries.coordinateLimit < Int(UInt32.max) else {
            throw invalidIndex("direct mapped source coordinate or identity mismatch")
        }
        var order = BlockedNodeOrder()
        var seen = [UInt64](repeating: 0, count: (entries.coordinateLimit + 63) / 64)
        var directoryBits = [UInt64](repeating: 0, count: seen.count)
        try entries.forEachCanonicalID { local in
            guard local > 0, local < entries.coordinateLimit,
                  seen[Int(local) >> 6] & (UInt64(1) << (Int(local) & 63)) == 0,
                  let entry = entries.entry(atNode: UInt64(local)),
                  identities.stableID(atLocal: UInt64(local)) != nil else {
                throw invalidIndex("direct mapped source missing or duplicate row")
            }
            seen[Int(local) >> 6] |= UInt64(1) << (Int(local) & 63)
            if entry.metadata.isDirectory { directoryBits[Int(local) >> 6] |= UInt64(1) << (Int(local) & 63) }
            order.append(local)
        }
        order.finish()
        guard order.count == entries.count else { throw invalidIndex("direct mapped source row count") }
        let rows = try DirectoryRowIndex(flags: directoryBits, coordinateLimit: entries.coordinateLimit, order: order)
        self.entries = entries; self.identities = identities; self.token = token
        self.order = order; self.rows = rows
    }
    func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws {
        var offset = 0
        var iterator = order.makeIterator()
        while offset < order.count {
            let end = min(order.count, offset + Self.blockRows)
            try autoreleasepool {
                var builder = SnapshotBuilder(reserving: end - offset)
                for _ in offset..<end {
                    guard let node = iterator.next() else { throw invalidIndex("direct mapped source short coordinate order") }
                    let local = UInt64(node)
                    guard let entry = entries.entry(atNode: local) else { throw invalidIndex("direct mapped source missing name record") }
                    if let borrowed = entries.borrowedNameSource(node) {
                        try builder.append(copying: borrowed.base.search, row: borrowed.row, kind: entry.kind)
                    } else {
                        guard let edge = entries.edge(atNode: local), IdentityNode.validName(edge.name) else {
                            throw invalidIndex("direct mapped source invalid name")
                        }
                        try builder.append(name: edge.name, kind: entry.kind)
                    }
                }
                try visit(builder.finish(token: token).columns)
            }
            offset = end
        }
        guard iterator.next() == nil else { throw invalidIndex("direct mapped source long coordinate order") }
    }
    func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
        for (row, node) in order.enumerated() {
            let local = UInt64(node)
            guard let edge = entries.edge(atNode: local), let entry = entries.entry(atNode: local),
                  let stable = identities.stableID(atLocal: local) else {
                throw invalidIndex("direct mapped source missing record or identity")
            }
            let parent: UInt32
            if edge.parent == 0 { parent = .max }
            else {
                // This immutable view admitted only directory records to rows.
                guard let localParent = UInt32(exactly: edge.parent),
                      let parentRow = rows[localParent], parentRow < row else {
                    throw invalidIndex("direct mapped source invalid parent")
                }
                parent = parentRow
            }
            try visit(MappedBaseRecord(row: row, parent: parent, metadata: entry.metadata,
                observation: entry.observation, stableID: stable))
        }
    }
}
