import Foundation

/// Local coordinates only, never persisted or exposed as stable identities.
/// Zero means absence; max remains reserved. Two full-width IDs fit eight bytes.
struct LocalNodePair {
    private let bits: UInt64
    var before: UInt32 { UInt32(truncatingIfNeeded: bits >> 32) }
    var after: UInt32 { UInt32(truncatingIfNeeded: bits) }
    init(before: UInt32, after: UInt32) throws {
        guard before != .max, after != .max, before != 0 || after != 0 else {
            throw invalidIndex("invalid local node pair")
        }
        bits = UInt64(before) << 32 | UInt64(after)
    }
}
