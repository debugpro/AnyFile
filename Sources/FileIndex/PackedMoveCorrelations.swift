import Foundation

/// Transient move matching over one pinned immutable table. Hashes only locate
/// candidates: full object equality is always checked against the source row.
/// A slot owns 13 or 17 payload bytes, not another object/identity record.
final class PackedMoveCorrelations {
    let storesRemoved: Bool
    private let source: EntryTable
    private let expectedCount: Int
    private let hashObject: (ObjectObservation) -> UInt64
    private var hashes: [UInt64]
    private var sourceLocals: [UInt32]
    private var removedLocals: [UInt32]
    private var counts: [UInt8]
    private var occupied = 0
    var storageBytes: Int { hashes.count * 8 + sourceLocals.count * 4 + removedLocals.count * 4 + counts.count }

    static func objectHash(_ object: ObjectObservation) -> UInt64 {
        var hash = Hasher(); hash.combine(object)
        return UInt64(truncatingIfNeeded: hash.finalize())
    }

    static func make<Changes: DeltaBatch>(changes: Changes, root: String,
        before: EntryTable, after: EntryTable, verified: VerifiedLocalNodes?,
        removedCount: Int, addedCount: Int) throws -> PackedMoveCorrelations? {
        let expected = min(removedCount, addedCount)
        guard expected >= 4096,
              changes is CoordinateDeltaBatch || changes is ReconciliationDeltaBatch,
              recoveryPathEqual(root, before.root), recoveryPathEqual(root, after.root),
              let verified, verified.count == changes.count,
              verified.matches(before: before, after: after) else { return nil }
        let removedFirst = removedCount <= addedCount
        let source = removedFirst ? before : after
        guard expected <= source.count else { return nil }
        return try PackedMoveCorrelations(source: source, storesRemoved: removedFirst, expectedCount: expected)
    }

    init(source: EntryTable, storesRemoved: Bool, expectedCount: Int,
         hash: @escaping (ObjectObservation) -> UInt64 = PackedMoveCorrelations.objectHash) throws {
        guard expectedCount > 0, expectedCount <= source.count else { throw invalidIndex("invalid move correlation capacity") }
        var capacity = 8
        while capacity / 4 * 3 < expectedCount {
            guard capacity <= Int.max / 2 else { throw invalidIndex("move correlation capacity overflow") }
            capacity *= 2
        }
        self.source = source; self.storesRemoved = storesRemoved
        self.expectedCount = expectedCount; hashObject = hash
        hashes = [UInt64](repeating: 0, count: capacity)
        sourceLocals = [UInt32](repeating: 0, count: capacity)
        // When storing removals, the source coordinate is already the removed
        // coordinate. A second array is needed only for the added-side table.
        removedLocals = storesRemoved ? [] : [UInt32](repeating: 0, count: capacity)
        counts = [UInt8](repeating: 0, count: capacity)
    }

    private func existingSlot(_ object: ObjectObservation, hash: UInt64) -> Int? {
        var slot = Int(truncatingIfNeeded: hash) & (hashes.count - 1)
        for _ in hashes.indices {
            let local = sourceLocals[slot]
            if local == 0 { return nil }
            if hashes[slot] == hash, source.entry(atNode: UInt64(local))?.observation?.object == object { return slot }
            slot = (slot + 1) & (hashes.count - 1)
        }
        return nil
    }

    private func slot(_ object: ObjectObservation, inserting local: UInt32?) throws -> Int? {
        let hash = hashObject(object)
        if let local {
            guard local != 0, let observation = source.entry(atNode: UInt64(local))?.observation,
                  observation.canCorrelateMove, observation.object == object else {
                throw invalidIndex("invalid move correlation source coordinate")
            }
        }
        if let existing = existingSlot(object, hash: hash) { return existing }
        guard let local else { return nil }
        guard occupied < expectedCount else { throw invalidIndex("move correlation count exceeds capacity") }
        var slot = Int(truncatingIfNeeded: hash) & (hashes.count - 1)
        for _ in hashes.indices {
            if sourceLocals[slot] == 0 {
                hashes[slot] = hash; sourceLocals[slot] = local; occupied += 1
                return slot
            }
            slot = (slot + 1) & (hashes.count - 1)
        }
        throw invalidIndex("move correlation table unexpectedly full")
    }

    private func bump(_ slot: Int, shift: Int) {
        let mask = UInt8(3 << shift), value = (counts[slot] >> shift) & 3
        counts[slot] = (counts[slot] & ~mask) | (min(2, value + 1) << shift)
    }
    func recordRemoval(_ object: ObjectObservation, local: UInt32) throws {
        guard local != 0 else { throw invalidIndex("invalid removed correlation coordinate") }
        guard let slot = try slot(object, inserting: storesRemoved ? local : nil) else { return }
        if !storesRemoved { removedLocals[slot] = local }
        bump(slot, shift: 0)
    }
    func recordAddition(_ object: ObjectObservation, local: UInt32) throws {
        guard local != 0 else { throw invalidIndex("invalid added correlation coordinate") }
        guard let slot = try slot(object, inserting: storesRemoved ? nil : local) else { return }
        bump(slot, shift: 2)
    }
    func uniqueRemovedLocal(for object: ObjectObservation) -> UInt32? {
        guard let slot = existingSlot(object, hash: hashObject(object)),
              counts[slot] & 3 == 1, (counts[slot] >> 2) & 3 == 1 else { return nil }
        return storesRemoved ? sourceLocals[slot] : removedLocals[slot]
    }
}
