import Foundation
import SearchCore

/// Immutable identity columns in base-segment row coordinates. A row becomes
/// local node `row + 1` only when the base tree is first decoded. It is never a
/// durable ID and must not be attached to an unrelated/rebuilt tree lineage.
final class MappedIdentityColumns {
    let token: SnapshotToken
    let session: UUID
    let nextID: UInt64
    let stableIDs: ImmutableColumn<UInt64>
    let rowsByStableID: ImmutableColumn<UInt32>
    var count: Int { stableIDs.count }
    var isMapped: Bool { stableIDs.isMapped && rowsByStableID.isMapped }

    init(token: SnapshotToken, session: UUID, nextID: UInt64,
         stableIDs: ImmutableColumn<UInt64>, rowsByStableID: ImmutableColumn<UInt32>) throws {
        guard nextID > 0, stableIDs.count == rowsByStableID.count,
              stableIDs.count < Int(UInt32.max) else {
            throw invalidIndex("invalid mapped identity column count or next ID")
        }
        // N bounded, distinct rows form a complete permutation. Strictly
        // increasing IDs reject repeated rows and duplicate IDs simultaneously;
        // no N-element Set, bitmap or binding map is required for validation.
        var previous: UInt64 = 0
        for row in rowsByStableID {
            guard Int(row) < stableIDs.count else { throw invalidIndex("mapped identity row out of range") }
            let id = stableIDs[Int(row)]
            guard id > previous, id < nextID else {
                throw invalidIndex("invalid mapped identity order or allocation range")
            }
            previous = id
        }
        self.token = token; self.session = session; self.nextID = nextID
        self.stableIDs = stableIDs; self.rowsByStableID = rowsByStableID
    }

    @inline(__always) func stable(atBaseRow row: Int) -> UInt64 { stableIDs[row] }

    /// Space and work depend on populated rows, never on the largest durable ID.
    func baseRow(for stable: UInt64) -> UInt32? {
        guard stable > 0, stable < nextID else { return nil }
        var lower = 0, upper = count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if stableIDs[Int(rowsByStableID[middle])] < stable { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower < count else { return nil }
        let row = rowsByStableID[lower]
        return stableIDs[Int(row)] == stable ? row : nil
    }
}
