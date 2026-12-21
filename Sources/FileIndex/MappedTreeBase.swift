import Foundation
import Darwin
import SearchCore

/// Immutable hierarchy over the segment's original name arena. Legacy recovery
/// builds adjacency; the new base directly borrows validated integer columns.
/// Child values on disk are zero-based rows; mutable node IDs are row + 1.
final class MappedTreeBase {
    let search: IndexSnapshot
    let parents: ImmutableColumn<UInt32>
    private let offsets: ImmutableColumn<UInt32>
    private let children: ImmutableColumn<UInt32>
    private let positions: ImmutableColumn<UInt32>
    private let unicodeParents: ImmutableColumn<UInt8>
    var count: Int { search.count }
    var storageBytes: Int {
        [parents, offsets, children, positions].reduce(0) { $0 + ($1.isMapped ? 0 : $1.count * 4) } +
            (unicodeParents.isMapped ? 0 : unicodeParents.count)
    }

    init(_ decoded: DecodedSegment) throws {
        let search = decoded.search
        self.search = search; parents = ImmutableColumn(decoded.parents)
        let count = search.count
        var offsets = [UInt32](repeating: 0, count: count + 2)
        for parent in parents { offsets[parent == .max ? 1 : Int(parent) + 2] += 1 }
        for i in 1..<offsets.count { offsets[i] += offsets[i - 1] }
        var cursors = offsets
        var children = [UInt32](repeating: 0, count: count)
        for row in 0..<count {
            let parent = parents[row] == .max ? 0 : Int(parents[row]) + 1
            children[Int(cursors[parent])] = UInt32(row); cursors[parent] += 1
        }
        var positions = [UInt32](repeating: 0, count: count)
        var unicodeParents = [UInt8](repeating: 0, count: (count + 8) / 8)
        for parent in 0...count {
            let lower = Int(offsets[parent]), upper = Int(offsets[parent + 1])
            guard lower < upper else { continue }
            // Keep only row coordinates in the transient uniqueness table. A
            // million files in one directory must not allocate a million Strings.
            var capacity = 2
            while capacity < (upper - lower) * 2 { capacity *= 2 }
            var unique = [UInt32](repeating: 0, count: capacity)
            var previous: String?
            var ordered = true
            for index in lower..<upper {
                let name = search.name(at: Int(children[index]))
                var hasher = Hasher(); hasher.combine(name)
                var slot = Int(UInt(bitPattern: hasher.finalize()) & UInt(capacity - 1))
                while unique[slot] != 0 {
                    guard search.name(at: Int(unique[slot]) - 1) != name else { throw invalidIndex("duplicate base entries") }
                    slot = (slot + 1) & (capacity - 1)
                }
                unique[slot] = children[index] + 1
                if !name.utf8.allSatisfy({ $0 < 128 }) { unicodeParents[parent >> 3] |= 1 << (parent & 7) }
                if let previous, !previous.utf8.lexicographicallyPrecedes(name.utf8) { ordered = false }
                previous = name
            }
            if !ordered {
                children[lower..<upper].sort {
                    search.name(at: Int($0)).utf8.lexicographicallyPrecedes(search.name(at: Int($1)).utf8)
                }
            }
            for index in lower..<upper { positions[Int(children[index])] = UInt32(index) }
        }
        self.offsets = ImmutableColumn(offsets); self.children = ImmutableColumn(children)
        self.positions = ImmutableColumn(positions); self.unicodeParents = ImmutableColumn(unicodeParents)
    }
    /// Standalone callers must obtain the same path/name proof as the format reader.
    convenience init(search: IndexSnapshot, parents: ImmutableColumn<UInt32>, offsets: ImmutableColumn<UInt32>,
         children: ImmutableColumn<UInt32>, positions: ImmutableColumn<UInt32>,
         unicodeParents: ImmutableColumn<UInt8>, records: MappedEntryRecords) throws {
        try self.init(validated: ValidatedCanonicalPathColumns.validate(search: search, parents: parents),
            offsets: offsets, children: children, positions: positions, unicodeParents: unicodeParents, records: records)
    }
    /// Borrow validated names/parents instead of decoding every name to String
    /// and validating its UTF-8 twice. Other hierarchy/record checks remain here.
    init(validated: ValidatedCanonicalPathColumns, offsets: ImmutableColumn<UInt32>,
         children: ImmutableColumn<UInt32>, positions: ImmutableColumn<UInt32>,
         unicodeParents: ImmutableColumn<UInt8>, records: MappedEntryRecords) throws {
        let search = validated.search, parents = validated.parents
        let count = search.count
        guard count < Int(UInt32.max), parents.count == count, records.count == count,
              offsets.count == count + 2, children.count == count, positions.count == count,
              unicodeParents.count == (count + 8) / 8, offsets[0] == 0,
              offsets[count + 1] == UInt32(count) else { throw invalidIndex("mapped hierarchy column lengths") }
        let usedLastBits = (count + 1) & 7
        if usedLastBits != 0 {
            guard unicodeParents[unicodeParents.count - 1] >> usedLastBits == 0 else {
                throw invalidIndex("mapped hierarchy flag padding")
            }
        }
        // Validation owns these columns for the entire borrow. No pointer is
        // retained in the published hierarchy or escapes either validator.
        let columns = search.columns
        try columns.originalBytes.withUnsafeBufferPointer { names in
            try columns.originalOffsets.withUnsafeBufferPointer { nameOffsets in
                try parents.withUnsafeBufferPointer { parentRows in
                    try records.kinds.withUnsafeBufferPointer { recordKinds in
                        try search.kindColumn.withUnsafeBufferPointer { searchKinds in
                            try records.withMetadata { metadata in
                                try Self.validateRecords(count: count, names: names, nameOffsets: nameOffsets,
                                    parents: parentRows, recordKinds: recordKinds, searchKinds: searchKinds,
                                    metadata: metadata)
                            }
                        }
                    }
                    try offsets.withUnsafeBufferPointer { childOffsets in
                        try children.withUnsafeBufferPointer { childRows in
                            try positions.withUnsafeBufferPointer { childPositions in
                                try unicodeParents.withUnsafeBufferPointer { flags in
                                    try Self.validateChildren(count: count, names: names, nameOffsets: nameOffsets,
                                        parents: parentRows, offsets: childOffsets, children: childRows,
                                        positions: childPositions, unicodeParents: flags)
                                }
                            }
                        }
                    }
                }
            }
        }
        self.search = search; self.parents = parents; self.offsets = offsets
        self.children = children; self.positions = positions; self.unicodeParents = unicodeParents
    }
    private static func validateRecords(count: Int, names: UnsafeBufferPointer<UInt8>,
        nameOffsets: UnsafeBufferPointer<UInt32>, parents: UnsafeBufferPointer<UInt32>,
        recordKinds: UnsafeBufferPointer<UInt8>, searchKinds: UnsafeBufferPointer<UInt8>,
        metadata: (Int) -> EntryMetadata) throws {
        for row in 0..<count {
            let lower = Int(nameOffsets[row]), upper = Int(nameOffsets[row + 1])
            guard upper - lower <= 4096 else { throw invalidIndex("mapped hierarchy entry name") }
            let value = metadata(row), parent = parents[row]
            // Parents precede children, so their kind has already been checked
            // against mode. Do not decode the parent's complete record again.
            guard parent == .max || (parent < UInt32(row) &&
                recordKinds[Int(parent)] == 1),
                value.modificationNanoseconds < 1_000_000_000 else {
                throw invalidIndex("mapped hierarchy parent or metadata")
            }
            let expected = FileEntryKind.classify(mode: value.mode, name: UnsafeBufferPointer(rebasing: names[lower..<upper]))
            guard searchKinds[row] == expected, recordKinds[row] == expected else {
                throw invalidIndex("mapped hierarchy entry kind")
            }
        }
    }
    private static func validateChildren(count: Int, names: UnsafeBufferPointer<UInt8>,
        nameOffsets: UnsafeBufferPointer<UInt32>, parents: UnsafeBufferPointer<UInt32>,
        offsets: UnsafeBufferPointer<UInt32>, children: UnsafeBufferPointer<UInt32>,
        positions: UnsafeBufferPointer<UInt32>, unicodeParents: UnsafeBufferPointer<UInt8>) throws {
        func name(_ row: Int) -> UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(rebasing: names[Int(nameOffsets[row])..<Int(nameOffsets[row + 1])])
        }
        for parent in 0...count {
            let lower = Int(offsets[parent]), upper = Int(offsets[parent + 1])
            guard lower <= upper, upper <= count else { throw invalidIndex("mapped hierarchy child range") }
            let flagged = unicodeParents[parent >> 3] & (1 << (parent & 7)) != 0
            var unique: [UInt32] = []
            if flagged {
                var capacity = 2
                while capacity < (upper - lower) * 2 { capacity *= 2 }
                unique = [UInt32](repeating: 0, count: capacity)
            }
            var previous: Int?, hasUnicode = false
            for position in lower..<upper {
                let row = Int(children[position])
                guard row < count, positions[row] == UInt32(position),
                      parents[row] == (parent == 0 ? .max : UInt32(parent - 1)) else {
                    throw invalidIndex("mapped hierarchy child permutation")
                }
                let bytes = name(row)
                if let previous {
                    let prior = name(previous), common = min(prior.count, bytes.count)
                    let order = common == 0 ? 0 : memcmp(prior.baseAddress!, bytes.baseAddress!, common)
                    guard order < 0 || (order == 0 && prior.count < bytes.count) else {
                        throw invalidIndex("mapped hierarchy child order")
                    }
                }
                hasUnicode = hasUnicode || bytes.contains(where: { $0 >= 128 })
                previous = row
                if flagged {
                    let currentName = String(decoding: bytes, as: UTF8.self)
                    var hasher = Hasher(); hasher.combine(currentName)
                    var slot = Int(UInt(bitPattern: hasher.finalize()) & UInt(unique.count - 1))
                    while unique[slot] != 0 {
                        guard String(decoding: name(Int(unique[slot]) - 1), as: UTF8.self) != currentName else {
                            throw invalidIndex("duplicate mapped hierarchy name")
                        }
                        slot = (slot + 1) & (unique.count - 1)
                    }
                    unique[slot] = UInt32(row + 1)
                }
            }
            guard flagged == hasUnicode else { throw invalidIndex("mapped hierarchy Unicode flag") }
        }
    }
    func firstChild(_ parent: UInt32) -> UInt32 {
        guard Int(parent) <= count else { return 0 }
        let lower = offsets[Int(parent)], upper = offsets[Int(parent) + 1]
        return lower < upper ? children[Int(lower)] + 1 : 0
    }
    func forEachChild(of parent: UInt32, _ body: (UInt32) -> Void) {
        guard Int(parent) <= count else { return }
        let lower = Int(offsets[Int(parent)]), upper = Int(offsets[Int(parent) + 1])
        guard lower < upper else { return }
        for index in lower..<upper { body(children[index] + 1) }
    }
    func parent(_ id: UInt32) -> UInt32? {
        guard id > 0, Int(id) <= count else { return nil }
        let value = parents[Int(id) - 1]
        return value == .max ? 0 : value + 1
    }
    func node(_ id: UInt32) -> CompactTreeStorage.Node? {
        guard id > 0, Int(id) <= count else { return nil }
        let row = Int(id) - 1, parent = parents[row] == .max ? 0 : parents[row] + 1
        let position = Int(positions[row])
        return CompactTreeStorage.Node(parent: parent, firstChild: firstChild(id),
            next: position + 1 < Int(offsets[Int(parent) + 1]) ? children[position + 1] + 1 : 0,
            previous: position > Int(offsets[Int(parent)]) ? children[position - 1] + 1 : 0,
            nameOffset: 0, nameLength: UInt32(search.nameByteCount(at: row)), present: true)
    }
    func name(_ id: UInt32) -> String { search.name(at: Int(id) - 1) }
    func find(name: String, parent: UInt32) -> UInt32? {
        guard Int(parent) <= count else { return nil }
        let lower = Int(offsets[Int(parent)]), upper = Int(offsets[Int(parent) + 1])
        var name = name
        return name.withUTF8 { bytes in
            var lo = lower, hi = upper
            while lo < hi {
                let mid = (lo + hi) / 2
                if search.compareOriginalName(at: Int(children[mid]), utf8: bytes) < 0 { lo = mid + 1 }
                else { hi = mid }
            }
            if lo < upper, search.hasName(utf8: bytes, at: Int(children[lo])) { return children[lo] + 1 }
            // Exact bytes are the common path. Preserve Swift's canonical Unicode
            // equality when events spell an on-disk name in another normalization.
            guard unicodeParents[Int(parent) >> 3] & (1 << (Int(parent) & 7)) != 0 || bytes.contains(where: { $0 >= 128 }) else { return nil }
            let wanted = String(decoding: bytes, as: UTF8.self)
            for index in lower..<upper where self.name(children[index] + 1) == wanted { return children[index] + 1 }
            return nil
        }
    }
}
