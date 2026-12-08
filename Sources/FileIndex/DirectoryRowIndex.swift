import Foundation

/// Immutable directory-coordinate -> canonical-row mapping. A bitmap and one
/// prefix count per 64 coordinates avoid hash capacity and per-file row slots.
/// Full directory values are ordered by local coordinate, indexed by popcount.
struct DirectoryRowIndex {
    private let limit: Int
    private let flags: [UInt64]
    private let prefixes: [UInt32]
    private let values: [UInt32]
    var storageBytes: Int { flags.count * 8 + prefixes.count * 4 + values.count * 4 }

    init(flags: [UInt64], coordinateLimit: Int, order: BlockedNodeOrder) throws {
        guard coordinateLimit > 0, coordinateLimit < Int(UInt32.max),
              flags.count == (coordinateLimit + 63) / 64, flags[0] & 1 == 0 else {
            throw invalidIndex("directory row bitmap shape")
        }
        let used = coordinateLimit & 63
        guard used == 0 || flags.last! >> used == 0 else { throw invalidIndex("directory row bitmap padding") }
        var prefixes: [UInt32] = [], total: UInt32 = 0
        prefixes.reserveCapacity(flags.count)
        for word in flags {
            prefixes.append(total); total += UInt32(word.nonzeroBitCount)
        }
        if total == 0 {
            self.limit = coordinateLimit; self.flags = []; self.prefixes = []; values = []
            return
        }
        var values = [UInt32](repeating: .max, count: Int(total))
        for (row, local) in order.enumerated() {
            guard local > 0, local < coordinateLimit, row < Int(UInt32.max) else {
                throw invalidIndex("directory row coordinate bounds")
            }
            let index = Int(local), word = index >> 6, bit = UInt64(1) << (index & 63)
            if flags[word] & bit == 0 { continue }
            let rank = Int(prefixes[word]) + (flags[word] & (bit - 1)).nonzeroBitCount
            guard values[rank] == .max else { throw invalidIndex("duplicate directory row coordinate") }
            values[rank] = UInt32(row)
        }
        guard !values.contains(.max) else { throw invalidIndex("missing directory row coordinate") }
        limit = coordinateLimit; self.flags = flags; self.prefixes = prefixes; self.values = values
    }
    subscript(local: UInt32) -> UInt32? {
        guard local > 0, local < limit, !values.isEmpty else { return nil }
        let index = Int(local), word = index >> 6, bit = UInt64(1) << (index & 63)
        guard flags[word] & bit != 0 else { return nil }
        let rank = Int(prefixes[word]) + (flags[word] & (bit - 1)).nonzeroBitCount
        return values[rank]
    }
    func forEachCanonicalRow(_ visit: (UInt32) throws -> Void) rethrows {
        for row in values { try visit(row) }
    }
}
