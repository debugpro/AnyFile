import CSearchKernels

/// A constant-space proof for one immutable matched set, never a saved column.
/// Unequal keys prove natural order; collisions always need the exact comparator.
public struct NaturalNameSortPlan {
    private var raw: EMNaturalSortPlan
    public var sharedLiteralBytes: Int { Int(raw.prefix_length) }
    public var usesNumericRange: Bool { raw.numeric != 0 }

    public init(first snapshot: IndexSnapshot, row: Int) throws {
        guard (0..<snapshot.count).contains(row) else { throw SearchError.invalidRequest("Natural sort seed outside names") }
        raw = EMNaturalSortPlan()
        let status = snapshot.withNormalizedNameBytes(at: row) {
            em_natural_sort_initialize(&raw, $0.baseAddress, $0.count)
        }
        try Self.check(status)
    }
    public mutating func observe(_ snapshot: IndexSnapshot, coordinates: UnsafeBufferPointer<UInt64>,
                                 page: UInt32, cancellation: CancellationToken) throws {
        let status = snapshot.withNaturalSortSources { sources, count, addresses in
            em_natural_sort_observe(&raw, sources, count, addresses, UInt32(snapshot.count),
                coordinates.baseAddress, coordinates.count, page, cancellation.pointer)
        }
        try Self.check(status)
    }
    public func pack(_ snapshot: IndexSnapshot, coordinates: UnsafeMutableBufferPointer<UInt64>,
                     page: UInt32, cancellation: CancellationToken) throws {
        var state = raw
        let status = snapshot.withNaturalSortSources { sources, count, addresses in
            em_natural_sort_pack(&state, sources, count, addresses, UInt32(snapshot.count),
                coordinates.baseAddress, coordinates.count, page, cancellation.pointer)
        }
        try Self.check(status)
    }

    /// The caller proves packed low words are canonical rows of this one flat
    /// snapshot. Borrow its columns once for the complete sort, so collisions
    /// don't repeatedly resolve page owners or enter two column borrows.
    /// High words are conservative keys; equal natural names keep row order in
    /// both directions. No borrowed pointer or extra row array escapes.
    public static func sortPackedCoordinates(_ coordinates: inout [UInt64], snapshot: IndexSnapshot,
                                             ascending: Bool, cancellation: CancellationToken) throws {
        guard snapshot.fragments == nil else { throw SearchError.invalidRequest("Natural sort requires flat canonical names") }
        for (index, coordinate) in coordinates.enumerated() {
            if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            guard coordinate & 0xffffffff < UInt64(snapshot.count) else {
                throw SearchError.invalidRequest("Packed natural sort row outside names")
            }
        }
        try snapshot.keys.withUnsafeBufferPointer { keys in
            try snapshot.offsets.withUnsafeBufferPointer { offsets in
                var comparisons = 0
                try coordinates.sort { left, right in
                    comparisons += 1
                    if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                    let a = left >> 32, b = right >> 32
                    if a != b { return ascending ? a < b : a > b }
                    let l = Int(left & 0xffffffff), r = Int(right & 0xffffffff)
                    let ls = Int(offsets[l]), le = Int(offsets[l + 1])
                    let rs = Int(offsets[r]), re = Int(offsets[r + 1])
                    let order = em_natural_compare(keys.baseAddress.map { $0.advanced(by: ls) }, le - ls,
                        keys.baseAddress.map { $0.advanced(by: rs) }, re - rs)
                    return order == 0 ? l < r : ascending ? order < 0 : order > 0
                }
            }
        }
        if cancellation.isCancelled { throw SearchError.cancelled }
    }
    private static func check(_ status: Int32) throws {
        if status == -1 { throw SearchError.cancelled }
        if status != 0 { throw SearchError.invalidRequest("Invalid natural sort coordinates or proof") }
    }
}

extension IndexSnapshot {
    fileprivate func withNormalizedNameBytes<R>(at row: Int, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let fragments { let value = fragments.resolve(row); return value.source.withNormalizedNameBytes(at: value.row, body) }
        let start = Int(offsets[row]), end = Int(offsets[row + 1])
        return keys.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[start..<end])) }
    }
    fileprivate func withNaturalSortSources<R>(_ body: (UnsafePointer<EMSearchFragment>?, Int, UnsafePointer<UInt32>?) -> R) -> R {
        if let fragments {
            return fragments.withSearchFragments { sources in
                fragments.addresses.withUnsafeBufferPointer { addresses in
                    body(sources.baseAddress, sources.count, addresses.baseAddress)
                }
            }
        }
        return keys.withUnsafeBufferPointer { keys in
            offsets.withUnsafeBufferPointer { offsets in
                var view = EMSearchFragment(keys: keys.baseAddress, offsets: offsets.baseAddress,
                    logical_rows: nil, row_count: UInt32(count))
                return withUnsafePointer(to: &view) { body($0, 1, nil) }
            }
        }
    }
}
