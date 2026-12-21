import Foundation
import AnyFileProtocol
import CSearchKernels

/// Bounded row indirection for one query page. Sources are flat immutable
/// snapshots; callers must flatten older compositions before constructing this
/// owner. No pointer survives a withSearchFragments borrow.
struct SnapshotFragments {
    static let sourceLimit = 16
    static let rowLimit = Int(UInt16.max)
    let sources: [IndexSnapshot]
    let addresses: ImmutableColumn<UInt32>
    private let inverse: [ImmutableColumn<UInt16>]
    var count: Int { addresses.count }
    var addressBytes: Int { count * 4 + inverse.reduce(0) { $0 + $1.count * 2 } }

    /// Address high16 = source, low16 = physical row. Each physical row may
    /// appear once; repeated references require the caller's bounded owned-page
    /// fallback. Unused sources are pruned so they cannot retain dead arenas.
    init(sources input: [IndexSnapshot], addresses inputAddresses: [UInt32]) throws {
        guard input.count <= Self.sourceLimit, inputAddresses.count <= Self.rowLimit else {
            throw SearchError.invalidRequest("Fragment page capacity exceeded")
        }
        var sources: [IndexSnapshot] = [], sourceSlots: [Int: Int] = [:]
        var addresses: [UInt32] = [], maps: [[UInt16]] = []
        addresses.reserveCapacity(inputAddresses.count)
        for (logical, address) in inputAddresses.enumerated() {
            let number = Int(address >> 16), row = Int(address & 0xffff)
            guard number < input.count, input[number].fragments == nil,
                  input[number].count <= Self.rowLimit, row < input[number].count else {
                throw SearchError.invalidRequest("Fragment row outside source bounds")
            }
            let slot: Int
            if let existing = sourceSlots[number] { slot = existing }
            else {
                slot = sources.count; sourceSlots[number] = slot
                sources.append(input[number])
                maps.append([UInt16](repeating: .max, count: input[number].count))
            }
            guard maps[slot][row] == .max else {
                throw SearchError.invalidRequest("Repeated physical fragment row")
            }
            maps[slot][row] = UInt16(logical)
            addresses.append(UInt32(slot) << 16 | UInt32(row))
        }
        self.sources = sources; self.addresses = ImmutableColumn(addresses)
        inverse = maps.map { ImmutableColumn($0) }
    }

    @inline(__always) func resolve(_ row: Int) -> (source: IndexSnapshot, row: Int) {
        let address = addresses[row]
        return (sources[Int(address >> 16)], Int(address & 0xffff))
    }

    func withSearchFragments<R>(_ body: (UnsafeBufferPointer<EMSearchFragment>) throws -> R) rethrows -> R {
        var descriptors: [EMSearchFragment] = []
        descriptors.reserveCapacity(sources.count)
        func borrow(_ index: Int) throws -> R {
            guard index < sources.count else {
                return try descriptors.withUnsafeBufferPointer(body)
            }
            let source = sources[index]
            return try source.keys.withUnsafeBufferPointer { keys in
                try source.offsets.withUnsafeBufferPointer { offsets in
                    try inverse[index].withUnsafeBufferPointer { rows in
                        descriptors.append(EMSearchFragment(keys: keys.baseAddress, offsets: offsets.baseAddress,
                            logical_rows: rows.baseAddress, row_count: UInt32(source.count)))
                        defer { descriptors.removeLast() }
                        return try borrow(index + 1)
                    }
                }
            }
        }
        return try borrow(0)
    }
}

extension IndexSnapshot {
    func keyByteCount(at row: Int) -> Int {
        if let fragments { let value = fragments.resolve(row); return value.source.keyByteCount(at: value.row) }
        return Int(offsets[row + 1] - offsets[row])
    }

    /// Number of owned column bytes retained by a flat source. The entire name
    /// arena matters, not only the selected range of an owned sliced source.
    private var ownedSourceBytes: Int {
        let names = originalBytes.ownedStorageBytes + keys.ownedStorageBytes
        let rows = originalOffsets.ownedStorageBytes + offsets.ownedStorageBytes
        return names + rows + kinds.ownedStorageBytes
    }

    /// A page-sized logical order, with kinds supplied by its current records.
    /// Older row compositions flatten to their immutable physical sources. Dead
    /// owned bytes, duplicate physical rows, or excessive source counts use one
    /// bounded owned page rather than growing a historical reference chain.
    public static func composing(sources input: [IndexSnapshot], addresses: [UInt32], kinds: [UInt8],
                                 token: SnapshotToken = SnapshotToken()) throws -> IndexSnapshot {
        guard addresses.count == kinds.count, addresses.count <= SnapshotFragments.rowLimit else {
            throw SearchError.invalidRequest("Composite page shape or capacity")
        }
        var sources: [IndexSnapshot] = [], sourceSlots: [ObjectIdentifier: Int] = [:]
        var flattened: [UInt32] = [], seen = Set<UInt32>()
        var upperOriginalBytes: UInt64 = 0, upperKeyBytes: UInt64 = 0
        var retainedOwnedBytes = 0, liveOwnedBytes = 0
        var borrow = true
        flattened.reserveCapacity(addresses.count)
        for address in addresses {
            let source = Int(address >> 16), row = Int(address & 0xffff)
            guard source < input.count, row < input[source].count else {
                throw SearchError.invalidRequest("Composite input row outside bounds")
            }
            let resolved = input[source].fragments?.resolve(row) ?? (source: input[source], row: row)
            if borrow {
                if resolved.source.count > SnapshotFragments.rowLimit {
                    borrow = false
                } else {
                    let identity = ObjectIdentifier(resolved.source), slot: Int
                    if let existing = sourceSlots[identity] { slot = existing }
                    else if sources.count < SnapshotFragments.sourceLimit {
                        slot = sources.count; sourceSlots[identity] = slot; sources.append(resolved.source)
                        retainedOwnedBytes += resolved.source.ownedSourceBytes
                        // Bound total original/key bytes in O(1) per source instead of
                        // reading 4,096 mapped originalOffsets + offsets rows per edit.
                        upperOriginalBytes &+= UInt64(resolved.source.originalOffsets.last! - resolved.source.originalOffsets.first!)
                        upperKeyBytes &+= UInt64(resolved.source.offsets.last! - resolved.source.offsets.first!)
                    } else {
                        borrow = false; slot = 0
                    }
                    if borrow {
                        let physical = UInt32(slot) << 16 | UInt32(resolved.row)
                        if seen.insert(physical).inserted {
                            if !resolved.source.hasMappedNames {
                                liveOwnedBytes += resolved.source.nameByteCount(at: resolved.row) +
                                    resolved.source.keyByteCount(at: resolved.row) + 9
                            }
                            flattened.append(physical)
                        } else { borrow = false }
                    }
                }
            }
        }
        // Only run exact per-row byte overflow checks if the O(1) per-source upper
        // bound exceeded UInt32.max or we fell out of the non-duplicate borrowed path.
        if !borrow || upperOriginalBytes > UInt64(UInt32.max) || upperKeyBytes > UInt64(UInt32.max) {
            var originalBytes = 0, keyBytes = 0
            for address in addresses {
                let source = Int(address >> 16), row = Int(address & 0xffff)
                let resolved = input[source].fragments?.resolve(row) ?? (source: input[source], row: row)
                let original = resolved.source.nameByteCount(at: resolved.row)
                let key = resolved.source.keyByteCount(at: resolved.row)
                guard original <= Int(UInt32.max) - originalBytes, key <= Int(UInt32.max) - keyBytes else {
                    throw SearchError.capacityExceeded
                }
                originalBytes += original; keyBytes += key
            }
        }
        if borrow, !addresses.isEmpty, retainedOwnedBytes <= max(65_536, liveOwnedBytes * 2),
           sources.reduce(0, { $0 + $1.count }) <= max(4096, addresses.count * 4) {
            return IndexSnapshot(token: token, fragments: try SnapshotFragments(sources: sources, addresses: flattened), kinds: kinds)
        }
        if let compact = try coalescingOwnedFragments(sources: input, addresses: addresses, kinds: kinds, token: token) {
            return compact
        }
        var builder = SnapshotBuilder(reserving: addresses.count)
        for (logical, address) in addresses.enumerated() {
            try builder.append(copying: input[Int(address >> 16)], row: Int(address & 0xffff), kind: kinds[logical])
        }
        return builder.finish(token: token)
    }

    /// Preserve mapped columns when a long series of small edits reaches the
    /// source/dead-byte budget. Only selected owned rows (and excess mapped
    /// sources) are compacted. Copying the complete logical page here would
    /// gradually turn an otherwise mapped index into owned name arenas.
    private static func coalescingOwnedFragments(sources input: [IndexSnapshot], addresses: [UInt32],
                                                 kinds: [UInt8], token: SnapshotToken) throws -> IndexSnapshot? {
        guard !addresses.isEmpty else { return nil }
        struct Origin: Hashable { let source: ObjectIdentifier; let row: Int }
        var seen = Set<Origin>(), slots: [ObjectIdentifier: Int] = [:]
        var mapped: [IndexSnapshot] = [], selectedOwnedRows: [Int] = []
        var output = [UInt32](repeating: .max, count: addresses.count)
        // Reserve space for the compact owned source before admitting physical
        // inverse maps. Logical rows remain bounded even after many splits.
        let physicalBudget = max(4096, addresses.count * 4) - addresses.count
        var physicalRows = 0
        for (logical, address) in addresses.enumerated() {
            let source = input[Int(address >> 16)], row = Int(address & 0xffff)
            let value = source.fragments?.resolve(row) ?? (source: source, row: row)
            let identity = ObjectIdentifier(value.source)
            guard seen.insert(Origin(source: identity, row: value.row)).inserted else { return nil }
            if let slot = slots[identity] {
                output[logical] = UInt32(slot) << 16 | UInt32(value.row)
            } else if value.source.ownedSourceBytes == 0,
                      value.source.count <= SnapshotFragments.rowLimit,
                      mapped.count < SnapshotFragments.sourceLimit - 1,
                      value.source.count <= physicalBudget - physicalRows {
                let slot = mapped.count
                slots[identity] = slot; mapped.append(value.source); physicalRows += value.source.count
                output[logical] = UInt32(slot) << 16 | UInt32(value.row)
            } else { selectedOwnedRows.append(logical) }
        }
        guard !mapped.isEmpty else { return nil }
        var builder = SnapshotBuilder(reserving: selectedOwnedRows.count)
        for (ownedRow, logical) in selectedOwnedRows.enumerated() {
            let address = addresses[logical]
            try builder.append(copying: input[Int(address >> 16)], row: Int(address & 0xffff), kind: kinds[logical])
            output[logical] = UInt32(mapped.count) << 16 | UInt32(ownedRow)
        }
        if !selectedOwnedRows.isEmpty { mapped.append(builder.finish()) }
        return IndexSnapshot(token: token, fragments: try SnapshotFragments(sources: mapped, addresses: output), kinds: kinds)
    }

    func materializedColumnsSnapshot() -> IndexSnapshot {
        guard fragments != nil else { return self }
        var builder = SnapshotBuilder(reserving: count)
        // composing() proved every address and combined arena capacity before
        // publication. The immutable representation cannot fail those checks.
        for row in 0..<count { try! builder.append(copying: self, row: row) }
        return builder.finish(token: token)
    }
}
