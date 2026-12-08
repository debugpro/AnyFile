import Foundation

/// Checked EMDEL003 sizes. Never saturate a pre-compression count and later
/// subtract from it: overflow invalidates the count and disables the fast route.
/// Only final operation spelling is measured; Swift String equality is broader.
enum IdentityDeltaWireSize {
    static func adding(_ left: Int, _ right: Int) throws -> Int {
        let (sum, overflow) = left.addingReportingOverflow(right)
        guard left >= 0, right >= 0, !overflow else { throw invalidIndex("identity delta wire size overflow") }
        return sum
    }
    static func ordinary(pathBytes: Int, entry: TreeEntry?) throws -> Int {
        try adding(pathBytes, entry.map { 67 + ($0.observation == nil ? 0 : 22) } ?? 17)
    }
}

/// Encoder-local membership. Large immutable concrete batches retain hashes
/// and original ordinals, reconstructing a path only for an exact comparison.
/// Unknown batch implementations keep the original Dictionary snapshot rules.
/// Tombstones preserve probe chains; synthesized move deletions stay separate.
final class IdentityDeltaEdits<Changes: DeltaBatch> {
    private let changes: Changes
    private let root: String
    private let hash: (String) -> UInt64
    private var dictionary: [String: Int]?
    private var hashes: [UInt64] = []
    private var ordinals: [UInt32] = []
    private var synthesized: [String: Int] = [:]
    // Only a constructor-verified immutable path order can use original
    // ordinals as its sorting index. Tombstones in the hash table are not order.
    private var alive: [UInt64] = []
    private var ordered = false
    private var visiting = false
    private var active = 0
    // Optional scalar, never a per-row length array. Disabled for normal encode
    // and every dictionary/unordered fallback. Nil on requested overflow too;
    // the caller must use the original payload route, never treat nil as zero.
    private var wireBytes: Int?
    var ordinaryWireByteCount: Int? { wireBytes }
    private var prefixBytes: Int { root == "/" ? 1 : root.utf8.count + 1 }
    private static var empty: UInt32 { .max }
    private static var removed: UInt32 { .max - 1 }
    var usesPackedStorage: Bool { dictionary == nil }
    var packedStorageBytes: Int { hashes.count * 8 + ordinals.count * 4 + alive.count * 8 }
    var streamsOriginalPaths: Bool { dictionary == nil && ordered }
    var orderedBitmapBytes: Int { alive.count * 8 }
    var count: Int { dictionary?.count ?? active + synthesized.count }

    init(_ changes: Changes, root: String, countWireBytes: Bool = false,
         hash: @escaping (String) -> UInt64 = { UInt64(bitPattern: Int64($0.hashValue)) }) throws {
        self.changes = changes; self.root = root; self.hash = hash
        // Concrete types own immutable path storage. A wrapper can forward a
        // coordinate witness while substituting its accessors; never trust it.
        let immutable = changes is CoordinateDeltaBatch || changes is ReferencedDeltaBatch ||
            changes is ReconciliationDeltaBatch
        guard changes.count >= 4096 && immutable else {
            var original: [String: Int] = [:]
            for index in changes.indices {
                guard changes.validPath(at: index),
                      original.updateValue(index, forKey: changes.fullPath(at: index, root: root)) == nil else {
                    throw invalidIndex("invalid or duplicate encoded identity delta path")
                }
            }
            dictionary = original
            return
        }
        guard changes.count < Int(Self.removed) else { throw invalidIndex("encoded identity edit count") }
        let needed = changes.count + changes.count / 3 + (changes.count % 3 == 0 ? 0 : 1)
        var capacity = 8
        while capacity < needed {
            guard capacity <= Int.max / 2 else { throw invalidIndex("encoded identity edit capacity") }
            capacity *= 2
        }
        hashes = [UInt64](repeating: 0, count: capacity)
        ordinals = [UInt32](repeating: Self.empty, count: capacity)
        var previousPath: String?
        ordered = true
        wireBytes = countWireBytes ? 0 : nil
        for index in changes.indices {
            guard changes.validPath(at: index) else {
                throw invalidIndex("invalid or duplicate encoded identity delta path")
            }
            let path = changes.fullPath(at: index, root: root), value = hash(path)
            if ordered {
                if let previousPath, !recoveryPathPrecedes(previousPath, path) {
                    ordered = false; wireBytes = nil
                }
                previousPath = ordered ? path : nil
            }
            var slot = Int(truncatingIfNeeded: value) & (capacity - 1)
            while ordinals[slot] != Self.empty {
                if hashes[slot] == value && changes.fullPath(at: Int(ordinals[slot]), root: root) == path {
                    throw invalidIndex("invalid or duplicate encoded identity delta path")
                }
                slot = (slot + 1) & (capacity - 1)
            }
            hashes[slot] = value; ordinals[slot] = UInt32(index); active += 1
            accountInsertion(storedPath: path, ordinal: index)
        }
        if ordered {
            alive = [UInt64](repeating: .max, count: (changes.count + 63) / 64)
            let tail = changes.count % 64
            if tail != 0 { alive[alive.count - 1] = (UInt64(1) << tail) - 1 }
        }
    }
    private func contribution(storedPath: String, ordinal: Int) throws -> Int {
        let pathBytes = storedPath.utf8.count - prefixBytes
        return try IdentityDeltaWireSize.ordinary(pathBytes: pathBytes,
            entry: ordinal < 0 ? nil : changes.entry(at: ordinal))
    }
    private func accountInsertion(storedPath: String, ordinal: Int) {
        guard let bytes = wireBytes else { return }
        wireBytes = try? IdentityDeltaWireSize.adding(bytes, contribution(storedPath: storedPath, ordinal: ordinal))
    }
    private func accountRemoval(storedPath: String, ordinal: Int) {
        guard let bytes = wireBytes else { return }
        guard let size = try? contribution(storedPath: storedPath, ordinal: ordinal), size <= bytes else {
            wireBytes = nil; return
        }
        wireBytes = bytes - size
    }
    private func slot(for path: String) -> Int? {
        let value = hash(path), mask = ordinals.count - 1
        var slot = Int(truncatingIfNeeded: value) & mask
        for _ in ordinals.indices {
            let ordinal = ordinals[slot]
            if ordinal == Self.empty { return nil }
            if ordinal != Self.removed, hashes[slot] == value,
               changes.fullPath(at: Int(ordinal), root: root) == path { return slot }
            slot = (slot + 1) & mask
        }
        return nil
    }
    subscript(path: String) -> Int? {
        if let dictionary { return dictionary[path] }
        if let value = synthesized[path] { return value }
        return slot(for: path).map { Int(ordinals[$0]) }
    }
    @discardableResult
    func removeValue(forKey path: String) -> Int? {
        precondition(!visiting, "identity edits cannot mutate during ordered enumeration")
        if dictionary != nil { return dictionary!.removeValue(forKey: path) }
        if wireBytes != nil, let index = synthesized.index(forKey: path) {
            // Canonical aliases can differ in UTF-8 length. Dictionary removal
            // must charge the stored key, not the spelling of the lookup.
            let stored = synthesized[index]
            accountRemoval(storedPath: stored.key, ordinal: stored.value)
            synthesized.remove(at: index)
            return stored.value
        }
        if let value = synthesized.removeValue(forKey: path) { return value }
        guard let slot = slot(for: path) else { return nil }
        let ordinal = ordinals[slot]
        if wireBytes != nil {
            accountRemoval(storedPath: changes.fullPath(at: Int(ordinal), root: root), ordinal: Int(ordinal))
        }
        ordinals[slot] = Self.removed; active -= 1
        if ordered { alive[Int(ordinal) / 64] &= ~(UInt64(1) << (Int(ordinal) % 64)) }
        return Int(ordinal)
    }
    func insertSyntheticDeletion(at path: String) {
        precondition(!visiting, "identity edits cannot mutate during ordered enumeration")
        precondition(self[path] == nil)
        if dictionary != nil { dictionary![path] = -1 }
        else { synthesized[path] = -1; accountInsertion(storedPath: path, ordinal: -1) }
    }
    /// Move compression must finish before visiting. Callbacks receive the
    /// original record ordinal, or -1 for a synthesized deletion; they never
    /// rehash a path to rediscover its record. A throwing callback leaves all
    /// membership/order state intact, and can be retried after defer unlocks.
    /// The encoder-local class is neither concurrently mutable nor reentrant.
    func forEachSorted(_ body: (String, Int) throws -> Void) rethrows {
        precondition(!visiting, "identity edit enumeration cannot be reentered")
        visiting = true
        defer { visiting = false }
        guard streamsOriginalPaths else {
            for path in keys.sorted(by: recoveryPathPrecedes) { try body(path, self[path]!) }
            return
        }
        // Usually only a small number of removed descendants is synthesized.
        // This array is O(synthetic deletions), not O(all ordinary edits); the
        // worst case still has unbounded synthetic paths, which is not hidden.
        let synthetic = synthesized.keys.sorted(by: recoveryPathPrecedes)
        var nextSynthetic = 0
        for wordIndex in alive.indices {
            var word = alive[wordIndex]
            while word != 0 {
                let ordinal = wordIndex * 64 + word.trailingZeroBitCount
                word &= word - 1
                let path = changes.fullPath(at: ordinal, root: root)
                while nextSynthetic < synthetic.count && recoveryPathPrecedes(synthetic[nextSynthetic], path) {
                    try body(synthetic[nextSynthetic], -1); nextSynthetic += 1
                }
                try body(path, ordinal)
            }
        }
        while nextSynthetic < synthetic.count {
            try body(synthetic[nextSynthetic], -1); nextSynthetic += 1
        }
    }
    var keys: [String] {
        if let dictionary { return Array(dictionary.keys) }
        var result: [String] = []; result.reserveCapacity(count)
        for ordinal in ordinals where ordinal != Self.empty && ordinal != Self.removed {
            result.append(changes.fullPath(at: Int(ordinal), root: root))
        }
        result.append(contentsOf: synthesized.keys)
        return result
    }
}
