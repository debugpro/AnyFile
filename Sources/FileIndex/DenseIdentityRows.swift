import Foundation

/// A fully occupied stable-ID interval needs an inverse permutation, not a
/// comparison sort and its merge workspace. Range shape is only a hint: every
/// staged ID is checked and every destination must be assigned exactly once.
enum DenseIdentityRows {
    static func make(count: Int, minimum: UInt64, maximum: UInt64,
        valueAt: (Int) throws -> UInt64) throws -> [UInt32]? {
        guard count >= 0, count < Int(UInt32.max) else { throw invalidIndex("dense identity row count") }
        guard count > 0, minimum > 0, maximum >= minimum,
              maximum - minimum == UInt64(count - 1) else { return nil }
        var rows = [UInt32](repeating: .max, count: count)
        for row in 0..<count {
            let value = try valueAt(row)
            guard value >= minimum, value - minimum < UInt64(count) else {
                throw invalidIndex("dense identity outside staged bounds")
            }
            let destination = Int(value - minimum)
            guard rows[destination] == .max else { throw invalidIndex("duplicate mapped source identity") }
            rows[destination] = UInt32(row)
        }
        // count distinct destinations in a count-element interval fills it.
        // Local row UInt32.max remains an impossible sentinel by the bound above.
        return rows
    }
}
