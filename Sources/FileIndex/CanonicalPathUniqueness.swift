import Foundation

/// Transaction-local duplicate checking without retaining path Strings. Swift's
/// canonical String hash/equality semantics remain authoritative. A matching
/// hash fingerprint resolves the original ordinal and compares actual Strings.
/// The writer owns this mutable table; it is not shared with query workers.
final class CanonicalPathUniqueness {
    // High word: hash fingerprint. Low word: ordinal + 1 (zero = empty).
    // The fingerprint uses upper hash bits, independent of bucket-index bits.
    private var slots: [UInt64]
    private let hash: (String) -> UInt64
    private let mask: Int
    private var inserted = 0
    var logicalStorageBytes: Int { slots.count * 8 }

    init(expectedCount: Int, hash: @escaping (String) -> UInt64 = {
        UInt64(bitPattern: Int64($0.hashValue))
    }) throws {
        guard expectedCount >= 0, expectedCount < Int(UInt32.max) else {
            throw invalidIndex("packed path validation count")
        }
        // ceil(4n/3), without an overflowing n*4; retain at least one free slot.
        let needed = expectedCount + expectedCount / 3 + (expectedCount % 3 == 0 ? 0 : 1)
        var capacity = 8
        while capacity < needed {
            guard capacity <= Int.max / 2 else { throw invalidIndex("packed path validation capacity") }
            capacity *= 2
        }
        slots = [UInt64](repeating: 0, count: capacity)
        mask = capacity - 1; self.hash = hash
    }
    func insert(_ path: String, ordinal: Int, previousPath: (Int) -> String) throws -> Bool {
        guard let value = UInt32(exactly: ordinal), value != .max else {
            throw invalidIndex("packed path validation ordinal")
        }
        let hashed = hash(path)
        let fingerprint = hashed & 0xffff_ffff_0000_0000
        var slot = Int(truncatingIfNeeded: hashed) & mask
        for _ in 0..<slots.count {
            let word = slots[slot], encoded = UInt32(truncatingIfNeeded: word)
            if encoded == 0 {
                // Keep an empty sentinel even for a caller exceeding its hint.
                guard inserted < slots.count - 1 else { throw invalidIndex("packed path validation full") }
                slots[slot] = fingerprint | UInt64(value + 1); inserted += 1
                return true
            }
            if word & 0xffff_ffff_0000_0000 == fingerprint && previousPath(Int(encoded - 1)) == path { return false }
            slot = (slot + 1) & mask
        }
        throw invalidIndex("packed path validation probe exhausted")
    }
}
