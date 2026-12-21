import Foundation

/// A bijection between local tree coordinates and durable IDs in one tree
/// lineage. Owned compatibility maps are retained directly. Mapped bases need
/// no initial owned pages; only changed local pages and non-base reverse pairs
/// are owned. Copies preserve published generations through value-type COW.
struct IdentityBindings {
    private struct LocalPage {
        var values: [UInt64]
        var differences = 0
    }

    let lineage: UUID
    private let base: MappedIdentityColumns?
    private var ownedLocal: PagedIdentityMap?
    private var localPages: [UInt32: LocalPage] = [:]
    /// In mapped mode only positive overrides are stored. A stale base reverse
    /// hit is rejected by the current forward pair, so deletions need no growing
    /// reverse tombstone set. Owned mode stores the complete reverse map here.
    private var reverse = PagedIdentityMap()
    private(set) var count: Int

    var mappedBaseRows: Int { base?.count ?? 0 }
    var allocatedLocalPages: Int { ownedLocal?.allocatedPages ?? localPages.count }
    /// Value buffers only; excludes dictionary capacity and allocator headers.
    var localOverlayValueBytes: Int { localPages.count * 256 * MemoryLayout<UInt64>.stride }
    var reverseOverrideCount: Int { base == nil ? 0 : reverse.count }
    var allocatedReversePages: Int { reverse.allocatedPages }
    var denseReversePages: Int { reverse.densePages }

    init(lineage: UUID) {
        self.lineage = lineage; base = nil; ownedLocal = PagedIdentityMap(); count = 0
    }

    /// Call only alongside initial base-tree construction, before delta replay.
    /// Its local coordinate space is `base row + 1`, not the durable ID space.
    init(base: MappedIdentityColumns, lineage: UUID) {
        self.lineage = lineage; self.base = base; ownedLocal = nil; count = base.count
    }

    /// The caller has already proved the two maps are a bijection over the same
    /// validated tree (legacy recovery does so). This does not rescan, rebind or
    /// copy their rows. Only the necessary count agreement is checked here.
    init(validatedLocal: PagedIdentityMap, validatedStable: PagedIdentityMap, lineage: UUID) throws {
        guard validatedLocal.count == validatedStable.count else {
            throw invalidIndex("validated identity map counts differ")
        }
        self.lineage = lineage; base = nil; ownedLocal = validatedLocal
        reverse = validatedStable; count = validatedLocal.count
    }

    @inline(__always) private func baseStable(at local: UInt32) -> UInt64 {
        guard let base, local > 0, Int(local) <= base.count else { return 0 }
        return base.stable(atBaseRow: Int(local) - 1)
    }

    @inline(__always) func stable(at local: UInt32) -> UInt64? {
        guard local > 0, local < UInt32.max else { return nil }
        if let ownedLocal { return ownedLocal[UInt64(local)] }
        let value = localPages[local >> 8]?.values[Int(local & 255)] ?? baseStable(at: local)
        // A zero inside an existing page is an explicit tombstone. It must not
        // fall through to the original base row after a deletion or slot reuse.
        return value == 0 ? nil : value
    }

    func local(for stable: UInt64) -> UInt32? {
        guard stable > 0 else { return nil }
        let local: UInt32
        if let value = reverse[stable] {
            guard let exact = UInt32(exactly: value), exact > 0, exact < UInt32.max else { return nil }
            local = exact
        } else {
            guard let row = base?.baseRow(for: stable) else { return nil }
            local = row + 1
        }
        return self.stable(at: local) == stable ? local : nil
    }

    /// `nextID` belongs to EntryIdentities/the authoritative transaction header,
    /// not this map. New IDs may exceed the immutable base's old high-water mark.
    mutating func bind(local: UInt32, stable: UInt64) throws {
        guard local > 0, local < UInt32.max, stable > 0,
              self.stable(at: local) == nil, self.local(for: stable) == nil else {
            throw invalidIndex("invalid or duplicate identity binding")
        }
        setLocal(stable, at: local)
        if baseStable(at: local) == stable { reverse[stable] = nil }
        else { reverse[stable] = UInt64(local) }
        count += 1
    }

    /// The validated forward/reverse bijection proves an existing pair without
    /// searching the full mapped ID permutation. Overrides still take precedence.
    func matches(local: UInt32, stable: UInt64) -> Bool {
        guard stable > 0, self.stable(at: local) == stable else { return false }
        if let explicit = reverse[stable] { return explicit == UInt64(local) }
        return ownedLocal == nil && baseStable(at: local) == stable
    }

    mutating func unbind(local: UInt32, expectedStable: UInt64) throws {
        guard matches(local: local, stable: expectedStable) else {
            throw invalidIndex("identity unbind differs from expected pair")
        }
        setLocal(0, at: local)
        reverse[expectedStable] = nil
        count -= 1
    }

    private mutating func setLocal(_ value: UInt64, at local: UInt32) {
        if ownedLocal != nil { ownedLocal![UInt64(local)] = value == 0 ? nil : value; return }
        let number = local >> 8, row = Int(local & 255), original = baseStable(at: local)
        let old = localPages[number]?.values[row] ?? original
        guard old != value else { return }
        if localPages[number] == nil {
            var values = [UInt64](repeating: 0, count: 256)
            if let base {
                let first = UInt64(number) << 8
                let lower = max(first, 1), upper = min(first + 256, UInt64(base.count) + 1)
                if lower < upper {
                    for id in lower..<upper { values[Int(id - first)] = base.stable(atBaseRow: Int(id) - 1) }
                }
            }
            localPages[number] = LocalPage(values: values)
        }
        localPages[number]!.values[row] = value
        localPages[number]!.differences += (value == original ? 0 : 1) - (old == original ? 0 : 1)
        if localPages[number]!.differences == 0 { localPages[number] = nil }
    }

    /// Merge the mapped ordering and the sparse positive overlay. No flattened
    /// N-row map or all-ID array is built. The overlay's existing paged iterator
    /// sorts page keys (not the stable-ID range); empty pages are already freed.
    func forEachStable(_ body: (UInt64, UInt32) throws -> Void) throws {
        var emitted = 0
        func emit(_ stable: UInt64, _ local: UInt32) throws {
            // The sorted base row or the current reverse entry already proves
            // the reverse pair. Re-running binary search here would turn a
            // full traversal into O(N log N) work unnecessarily.
            guard stable > 0, self.stable(at: local) == stable else {
                throw invalidIndex("inconsistent identity binding traversal")
            }
            try body(stable, local); emitted += 1
        }
        if let base {
            var cursor = 0
            func emitBase(before boundary: UInt64?) throws {
                while cursor < base.count {
                    let row = base.rowsByStableID[cursor], stable = base.stable(atBaseRow: Int(row))
                    if let boundary, stable >= boundary { break }
                    cursor += 1
                    // An override is emitted separately at the same stable ID;
                    // a deletion/reused slot fails the forward-pair check.
                    if reverse[stable] == nil, self.stable(at: row + 1) == stable { try emit(stable, row + 1) }
                }
            }
            try reverse.forEach { stable, rawLocal in
                try emitBase(before: stable)
                if cursor < base.count, base.stable(atBaseRow: Int(base.rowsByStableID[cursor])) == stable { cursor += 1 }
                guard let local = UInt32(exactly: rawLocal) else { throw invalidIndex("invalid identity local coordinate") }
                try emit(stable, local)
            }
            try emitBase(before: nil)
        } else {
            try reverse.forEach { stable, rawLocal in
                guard let local = UInt32(exactly: rawLocal) else { throw invalidIndex("invalid identity local coordinate") }
                try emit(stable, local)
            }
        }
        guard emitted == count else { throw invalidIndex("identity binding traversal count differs") }
    }
}
