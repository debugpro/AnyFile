import Foundation
import Darwin
import SearchCore

/// A proof tied to these immutable columns, never a caller-supplied order flag.
/// The format reader validates metadata/CSR separately and keeps this object.
final class ValidatedCanonicalPathColumns {
    let search: IndexSnapshot
    let parents: ImmutableColumn<UInt32>
    private init(search: IndexSnapshot, parents: ImmutableColumn<UInt32>) {
        self.search = search; self.parents = parents
    }

    /// Validate strict complete-path UTF-8 order without constructing any paths.
    /// Two reusable ancestor stacks are bounded by depth. Consecutive siblings
    /// compare only names; descending directly from the preceding row is ordered.
    static func validate(search: IndexSnapshot, parents: ImmutableColumn<UInt32>) throws -> ValidatedCanonicalPathColumns {
        guard parents.count == search.count, search.count < Int(UInt32.max) else { throw invalidIndex("base path column count") }
        // Borrow each immutable column once for the whole proof. Row-level
        // accessors repeatedly retain/check the same mapped name arena. These
        // pointers stay inside the borrow; the returned proof owns the columns.
        let columns = search.columns
        try columns.originalBytes.withUnsafeBufferPointer { names in
            try columns.originalOffsets.withUnsafeBufferPointer { offsets in
                try parents.withUnsafeBufferPointer { parentRows in
                    try validateRows(names: names, offsets: offsets, parents: parentRows)
                }
            }
        }
        return ValidatedCanonicalPathColumns(search: search, parents: parents)
    }

    private static func validateRows(names: UnsafeBufferPointer<UInt8>, offsets: UnsafeBufferPointer<UInt32>,
                                     parents: UnsafeBufferPointer<UInt32>) throws {
        func name(_ row: Int) -> UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(rebasing: names[Int(offsets[row])..<Int(offsets[row + 1])])
        }
        var previous: [UInt32] = [], current: [UInt32] = []
        var previousParent = UInt32.max
        for row in parents.indices {
            let parent = parents[row]
            guard parent == .max || parent < UInt32(row),
                  validName(name(row)) else { throw invalidIndex("invalid base path component or parent") }
            if row > 0, parent == previousParent {
                let before = name(row - 1), after = name(row), common = min(before.count, after.count)
                let prefixOrder = memcmp(before.baseAddress!, after.baseAddress!, common)
                let order = prefixOrder != 0 ? Int(prefixOrder) : before.count == after.count ? 0 : before.count < after.count ? -1 : 1
                guard order < 0 else { throw invalidIndex("base paths are not in strict UTF-8 order") }
                previous[previous.count - 1] = UInt32(row)
            } else if row > 0, parent == UInt32(row - 1) {
                previous.append(UInt32(row))
            } else {
                current.removeAll(keepingCapacity: true)
                var ancestor = parent
                while ancestor != .max { current.append(ancestor); ancestor = parents[Int(ancestor)] }
                current.reverse(); current.append(UInt32(row))
                guard previous.isEmpty || compare(previous, current, names: names, offsets: offsets) < 0 else {
                    throw invalidIndex("base paths are not in strict UTF-8 order")
                }
                swap(&previous, &current)
            }
            previousParent = parent
        }
    }

    private static func compare(_ left: [UInt32], _ right: [UInt32], names: UnsafeBufferPointer<UInt8>,
                                offsets: UnsafeBufferPointer<UInt32>) -> Int {
        func name(_ row: UInt32) -> UnsafeBufferPointer<UInt8> {
            UnsafeBufferPointer(rebasing: names[Int(offsets[Int(row)])..<Int(offsets[Int(row) + 1])])
        }
        var part = 0
        while part < min(left.count, right.count) {
            if left[part] == right[part] { part += 1; continue }
            let a = name(left[part]), b = name(right[part]), common = min(a.count, b.count)
            let order = memcmp(a.baseAddress!, b.baseAddress!, common)
            if order != 0 { return Int(order) }
            if a.count < b.count {
                return part + 1 == left.count || 47 < b[a.count] ? -1 : 1
            }
            if a.count > b.count {
                return part + 1 == right.count || a[b.count] > 47 ? 1 : -1
            }
            part += 1
        }
        return left.count == right.count ? 0 : left.count < right.count ? -1 : 1
    }

    /// Validate UTF-8 scalars directly; malformed bytes must not turn into a
    /// replacement character when a result path is eventually displayed/opened.
    private static func validName(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !bytes.isEmpty,
              !(bytes.count == 1 && bytes[0] == 46),
              !(bytes.count == 2 && bytes[0] == 46 && bytes[1] == 46) else { return false }
        var index = 0
        while index < bytes.count {
            let first = bytes[index]
            if first < 0x80 {
                guard first != 0, first != 47 else { return false }
                index += 1; continue
            }
            let length: Int, second: ClosedRange<UInt8>
            switch first {
            case 0xc2...0xdf: length = 2; second = 0x80...0xbf
            case 0xe0: length = 3; second = 0xa0...0xbf
            case 0xe1...0xec, 0xee...0xef: length = 3; second = 0x80...0xbf
            case 0xed: length = 3; second = 0x80...0x9f
            case 0xf0: length = 4; second = 0x90...0xbf
            case 0xf1...0xf3: length = 4; second = 0x80...0xbf
            case 0xf4: length = 4; second = 0x80...0x8f
            default: return false
            }
            guard bytes.count - index >= length, second.contains(bytes[index + 1]) else { return false }
            for offset in 2..<length where !(0x80...0xbf).contains(bytes[index + offset]) { return false }
            index += length
        }
        return true
    }
}

/// One lookup reuses depth-bounded storage across its binary-search probes.
/// Keep the cached owner alive so object-identifier reuse cannot alias a source.
/// This state is local to a lookup; immutable columns retain no mutable cache.
struct BasePathComparisonScratch {
    private var owner: BasePathColumns?
    private var parent = UInt32.max
    private(set) var ancestors: [UInt32] = []

    init() {}

    mutating func prepare(parent: UInt32, base: BasePathColumns) {
        if owner === base && self.parent == parent { return }
        ancestors.removeAll(keepingCapacity: true)
        var current = parent
        while current != .max {
            ancestors.append(current)
            current = base.parents[Int(current)]
        }
        owner = base; self.parent = parent
    }
}

/// Immutable path source shared by contiguous base query pages. It owns only the
/// validated base columns and one root prefix, never a mutable tree/page directory.
final class BasePathColumns {
    let root: String
    let validated: ValidatedCanonicalPathColumns
    private let prefix: [UInt8]
    var search: IndexSnapshot { validated.search }
    var parents: ImmutableColumn<UInt32> { validated.parents }
    var count: Int { search.count }

    init(root: String, validated: ValidatedCanonicalPathColumns) throws {
        let bytes = Array(root.utf8)
        guard bytes.first == 47, !bytes.contains(0), root == "/" ||
                bytes.dropFirst().split(separator: 47, omittingEmptySubsequences: false).allSatisfy({
                    !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46])
                }) else { throw invalidIndex("invalid mapped base root") }
        self.root = root; self.validated = validated; prefix = root == "/" ? [] : bytes
    }

    /// Rank is valid only within this verified full-path ordering. UInt32.max
    /// denotes the synthetic root, which sorts before every directory path.
    func parentRank(at row: Int) -> UInt32 { parents[row] == .max ? 0 : parents[row] + 1 }

    /// Exact base paths get even ranks; gaps between them get odd ranks. Two
    /// overlay parents in the same gap still require a byte comparison. The
    /// synthetic root (empty prefix for /) sorts before every contained path.
    func insertionRank(ofParent path: String) -> UInt32 {
        precondition(count < Int(UInt32.max / 2))
        var path = path
        return path.withUTF8 { bytes in
            if bytes.elementsEqual(prefix) { return 0 }
            var scratch = BasePathComparisonScratch()
            var lower = 0, upper = count
            while lower < upper {
                let middle = (lower + upper) / 2
                if comparePath(at: middle, names: search, nameRow: middle, utf8: bytes, scratch: &scratch) < 0 {
                    lower = middle + 1
                } else { upper = middle }
            }
            if lower < count, comparePath(at: lower, names: search, nameRow: lower, utf8: bytes, scratch: &scratch) == 0 {
                return UInt32(lower + 1) * 2
            }
            return UInt32(lower) * 2 + 1
        }
    }
    func containsParentPrefix(_ path: String) -> Bool {
        var path = path
        return path.withUTF8 { bytes in
            bytes.elementsEqual(prefix) || (bytes.count > prefix.count &&
                bytes.prefix(prefix.count).elementsEqual(prefix) && bytes[prefix.count] == 47)
        }
    }

    private func ancestors(of row: UInt32) -> [UInt32] {
        var result: [UInt32] = [], current = row
        while current != .max { result.append(current); current = parents[Int(current)] }
        result.reverse()
        return result
    }
    private func path(of row: UInt32) -> String {
        var bytes = prefix
        for part in ancestors(of: row) {
            bytes.append(47)
            search.withOriginalNameBytes(at: Int(part)) { bytes.append(contentsOf: $0) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    func path(at row: Int) -> String { path(of: UInt32(row)) }
    func parentPath(at row: Int) -> String { path(of: parents[row]) }

    /// Compare virtual path fragments directly against a possibly partial UTF-8
    /// probe. No concatenated parent/full path is allocated for binary lookup.
    private func compare(parent: UInt32, finalName: (IndexSnapshot, Int)?, utf8 target: UnsafeBufferPointer<UInt8>,
                         scratch: inout BasePathComparisonScratch) -> Int {
        var position = 0
        func consume(_ fragment: UnsafeBufferPointer<UInt8>) -> Int {
            let common = min(fragment.count, target.count - position)
            if common > 0 {
                let order = memcmp(fragment.baseAddress!, target.baseAddress! + position, common)
                if order != 0 { return Int(order) }
            }
            position += common
            return common == fragment.count ? 0 : 1
        }
        func slash() -> Int {
            guard position < target.count else { return 1 }
            let byte = target[position]
            guard byte == 47 else { return 47 < byte ? -1 : 1 }
            position += 1
            return 0
        }
        let rootOrder = prefix.withUnsafeBufferPointer(consume)
        if rootOrder != 0 { return rootOrder }
        scratch.prepare(parent: parent, base: self)
        for part in scratch.ancestors.reversed() {
            let separator = slash()
            if separator != 0 { return separator }
            let order = search.withOriginalNameBytes(at: Int(part), consume)
            if order != 0 { return order }
        }
        if let (names, row) = finalName {
            let separator = slash()
            if separator != 0 { return separator }
            let order = names.withOriginalNameBytes(at: row, consume)
            if order != 0 { return order }
        }
        return position == target.count ? 0 : -1
    }
    func compareParent(at row: Int, utf8 target: UnsafeBufferPointer<UInt8>) -> Int {
        var scratch = BasePathComparisonScratch()
        return compare(parent: parents[row], finalName: nil, utf8: target, scratch: &scratch)
    }
    func comparePath(at row: Int, names: IndexSnapshot, nameRow: Int, utf8 target: UnsafeBufferPointer<UInt8>) -> Int {
        var scratch = BasePathComparisonScratch()
        return comparePath(at: row, names: names, nameRow: nameRow, utf8: target, scratch: &scratch)
    }
    func comparePath(at row: Int, names: IndexSnapshot, nameRow: Int, utf8 target: UnsafeBufferPointer<UInt8>,
                     scratch: inout BasePathComparisonScratch) -> Int {
        compare(parent: parents[row], finalName: (names, nameRow), utf8: target, scratch: &scratch)
    }
}
