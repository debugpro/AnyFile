import Foundation
import Darwin
import SearchCore

/// Bounded immutable path page. A validated base retains its parent column and
/// arithmetic row range; overlay pages retain distinct parent prefixes and a
/// two-byte parent index per row. No full leaf paths survive construction.
/// Metadata-only updates share the parent layout proof.
struct PagePaths: RandomAccessCollection {
    private final class ParentLayout {}
    private enum Storage {
        case owned(parents: [String], rows: [UInt16])
        case base(BasePathColumns, first: Int)
        case fragments(ParentFragments)
    }
    /// Flat parent storage deliberately retains neither search names nor file
    /// records. Compositions therefore cannot chain older query generations.
    private struct ParentSource {
        enum Payload {
            case owned(parents: [String], rows: [UInt16])
            case base(BasePathColumns, first: Int)
        }
        let payload: Payload
        let layout: ParentLayout
        let count: Int
        var ownedBytes: Int {
            if case .owned(let parents, let rows) = payload {
                return parents.reduce(rows.count * 2) { $0 + $1.utf8.count }
            }
            return 0
        }
        func parent(at row: Int) -> String {
            switch payload {
            case .owned(let parents, let rows): return parents[Int(rows[row])]
            case .base(let base, let first): return base.parentPath(at: first + row)
            }
        }
        func baseCoordinate(at row: Int) -> (BasePathColumns, Int)? {
            if case .base(let base, let first) = payload { return (base, first + row) }
            return nil
        }
    }
    private struct ParentFragments {
        let sources: [ParentSource]
        let addresses: [UInt32]
        func resolve(_ row: Int) -> (source: ParentSource, row: Int) {
            let address = addresses[row]
            return (sources[Int(address >> 16)], Int(address & 0xffff))
        }
    }
    typealias Index = Int
    typealias Element = String
    private let storage: Storage
    private let names: IndexSnapshot
    private let parentLayout: ParentLayout
    /// Identifies one exact immutable parent value without building its path.
    /// A key is valid only while this path page retains its source owners.
    struct ParentLookupKey: Equatable {
        let owner: ObjectIdentifier
        let coordinate: UInt32
    }
    func parentLookupKey(at row: Int) -> ParentLookupKey {
        func baseKey(_ base: BasePathColumns, _ physical: Int) -> ParentLookupKey {
            ParentLookupKey(owner: ObjectIdentifier(base), coordinate: base.parents[physical])
        }
        switch storage {
        case .base(let base, let first): return baseKey(base, first + row)
        case .owned(_, let rows):
            return ParentLookupKey(owner: ObjectIdentifier(parentLayout), coordinate: UInt32(rows[row]))
        case .fragments(let fragments):
            let value = fragments.resolve(row)
            switch value.source.payload {
            case .base(let base, let first): return baseKey(base, first + value.row)
            case .owned(_, let rows):
                return ParentLookupKey(owner: ObjectIdentifier(value.source.layout), coordinate: UInt32(rows[value.row]))
            }
        }
    }
    func name(at row: Int) -> String { names.name(at: row) }
    var startIndex: Int { 0 }
    var endIndex: Int { names.count }
    var parentCount: Int {
        switch storage {
        case .owned(let parents, _): return parents.count
        case .base(let base, let first): return Set(base.parents.slice(first..<first + count)).count
        case .fragments: return Set(indices.map { Data(parent(at: $0).utf8) }).count
        }
    }
    /// Exclusive page storage; the base already owns its shared parent column.
    var storedPathBytes: Int {
        if case .owned(let parents, let rows) = storage { return parents.reduce(0) { $0 + $1.utf8.count } + rows.count * 2 }
        if case .fragments(let fragments) = storage {
            return fragments.sources.reduce(fragments.addresses.count * 4) { $0 + $1.ownedBytes }
        }
        return 0
    }
    var usesBaseColumns: Bool { if case .base = storage { return true }; return false }
    var baseRange: (base: BasePathColumns, rows: Range<Int>)? {
        if case .base(let base, let first) = storage { return (base, first..<first + count) }
        return nil
    }
    /// A candidate rank space, not a proof of contiguous canonical rows. Mixed
    /// sorting still verifies every page against this base before using ranks.
    var parentRankBase: BasePathColumns? {
        switch storage {
        case .base(let base, _): return base
        case .owned: return nil
        case .fragments(let fragments):
            for source in fragments.sources {
                if case .base(let base, _) = source.payload { return base }
            }
            return nil
        }
    }

    func canRankParents(relativeTo base: BasePathColumns) -> Bool {
        switch storage {
        case .base(let source, _): return source === base
        case .owned(let parents, _): return parents.allSatisfy(base.containsParentPrefix)
        case .fragments(let fragments):
            return fragments.sources.allSatisfy { source in
                switch source.payload {
                case .base(let other, _): return other === base
                case .owned(let parents, _): return parents.allSatisfy(base.containsParentPrefix)
                }
            }
        }
    }
    /// Temporary keys only for this page's distinct overlay parents. Base pages
    /// borrow the original column; no per-result key array is retained.
    enum ParentSortRanks {
        case base(BasePathColumns, first: Int)
        case owned(keys: [UInt32], rows: [UInt16])
        case selected([UInt32])
        func rank(at row: Int) -> UInt32 {
            switch self {
            case .base(let base, let first): return base.parentRank(at: first + row) * 2
            case .owned(let keys, let rows): return keys[Int(rows[row])]
            case .selected(let keys): return keys[row]
            }
        }
    }
    func parentSortRanks(relativeTo base: BasePathColumns, matching addresses: ArraySlice<UInt64>,
                         cancellation: CancellationToken) throws -> ParentSortRanks {
        switch storage {
        case .base(let source, let first): return .base(source, first: first)
        case .owned(let parents, let rows):
            var keys = [UInt32](repeating: .max, count: parents.count)
            for (index, address) in addresses.enumerated() {
                if index & 63 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                let parent = Int(rows[Int(address & 0xffffffff)])
                if keys[parent] == .max { keys[parent] = base.insertionRank(ofParent: parents[parent]) }
            }
            return .owned(keys: keys, rows: rows)
        case .fragments(let fragments):
            var keys = [UInt32](repeating: .max, count: count)
            for (index, address) in addresses.enumerated() {
                if index & 63 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                let row = Int(address & 0xffffffff), value = fragments.resolve(row)
                if let (source, physical) = value.source.baseCoordinate(at: value.row), source === base {
                    keys[row] = source.parentRank(at: physical) * 2
                } else { keys[row] = base.insertionRank(ofParent: value.source.parent(at: value.row)) }
            }
            return .selected(keys)
        }
    }

    init(_ paths: [String], names: IndexSnapshot) {
        precondition(paths.count == names.count && paths.count <= Int(UInt16.max))
        var parents: [String] = [], rows: [UInt16] = []
        // Data keys preserve exact bytes even for canonically equivalent Unicode.
        var lookup: [Data: UInt16] = [:]
        rows.reserveCapacity(paths.count)
        for (row, original) in paths.enumerated() {
            var path = original
            path.withUTF8 { bytes in
                guard let slash = bytes.lastIndex(of: 47) else { preconditionFailure("page path without a parent") }
                let name = UnsafeBufferPointer(start: bytes.baseAddress! + slash + 1, count: bytes.count - slash - 1)
                precondition(names.hasName(utf8: name, at: row))
                // Most neighboring rows share a parent. Borrow it directly before
                // allocating a dictionary key for the less common parent changes.
                if let previous = rows.last {
                    var parent = parents[Int(previous)]
                    let same = parent.withUTF8 { prefix in
                        prefix.count == slash && (slash == 0 || memcmp(prefix.baseAddress!, bytes.baseAddress!, slash) == 0)
                    }
                    if same { rows.append(previous); return }
                }
                let key = Data(bytes: bytes.baseAddress!, count: slash)
                if let id = lookup[key] { rows.append(id) }
                else {
                    let id = UInt16(parents.count)
                    lookup[key] = id; rows.append(id); parents.append(String(decoding: key, as: UTF8.self))
                }
            }
        }
        storage = .owned(parents: parents, rows: rows); self.names = names; parentLayout = ParentLayout()
    }
    /// `names` must be the same base range (or an original-name-preserving kind
    /// update). FilePage creates the initial slice directly from base.search.
    init(base: BasePathColumns, rows: Range<Int>, names: IndexSnapshot) throws {
        guard rows.lowerBound >= 0, rows.upperBound <= base.count, rows.count == names.count,
              rows.count <= Int(UInt16.max) else { throw invalidIndex("base path page range") }
        storage = .base(base, first: rows.lowerBound); self.names = names; parentLayout = ParentLayout()
    }
    private init(storage: Storage, names: IndexSnapshot, parentLayout: ParentLayout) {
        self.storage = storage; self.names = names; self.parentLayout = parentLayout
    }
    private func sourceRow(at row: Int) -> (source: ParentSource, row: Int) {
        switch storage {
        case .owned(let parents, let rows):
            return (ParentSource(payload: .owned(parents: parents, rows: rows), layout: parentLayout, count: count), row)
        case .base(let base, let first):
            return (ParentSource(payload: .base(base, first: first), layout: parentLayout, count: count), row)
        case .fragments(let fragments): return fragments.resolve(row)
        }
    }
    /// Callers prove the exact full-path origin of every borrowed row. Only flat
    /// parent sources survive publication; old names and intermediate maps die.
    init(composing input: [PagePaths], addresses: [UInt32], names: IndexSnapshot, fallbackPaths: @autoclosure () -> [String]) {
        precondition(addresses.count == names.count && names.count <= Int(UInt16.max))
        func materializedPaths() -> [String] {
            let paths = fallbackPaths(); precondition(paths.count == names.count); return paths
        }
        var sources: [ParentSource] = [], slots: [ObjectIdentifier: Int] = [:]
        var flattened: [UInt32] = [], usedParents = Set<UInt32>()
        var retainedBytes = 0, liveBytes = 0
        flattened.reserveCapacity(addresses.count)
        for address in addresses {
            let source = Int(address >> 16), row = Int(address & 0xffff)
            precondition(source < input.count && row < input[source].count)
            let value = input[source].sourceRow(at: row), identity = ObjectIdentifier(value.source.layout)
            let slot: Int
            if let existing = slots[identity] { slot = existing }
            else {
                guard sources.count < 16 else {
                    self = Self.coalescingParents(input, addresses: addresses, names: names, paths: materializedPaths()); return
                }
                slot = sources.count; slots[identity] = slot; sources.append(value.source)
                retainedBytes += value.source.ownedBytes
            }
            if case .owned(let parents, let rows) = value.source.payload {
                liveBytes += 2
                let parent = rows[value.row]
                if usedParents.insert(UInt32(slot) << 16 | UInt32(parent)).inserted { liveBytes += parents[Int(parent)].utf8.count }
            }
            flattened.append(UInt32(slot) << 16 | UInt32(value.row))
        }
        guard retainedBytes <= Swift.max(65_536, liveBytes * 2) else {
            self = Self.coalescingParents(input, addresses: addresses, names: names, paths: materializedPaths()); return
        }
        self.init(storage: .fragments(ParentFragments(sources: sources, addresses: flattened)), names: names, parentLayout: ParentLayout())
    }
    /// Consolidate overlay parents without replacing the unaffected base parent
    /// coordinates. Both sources and row references remain flat and bounded.
    private static func coalescingParents(_ input: [PagePaths], addresses: [UInt32],
                                          names: IndexSnapshot, paths: [String]) -> PagePaths {
        var sources: [ParentSource] = [], slots: [ObjectIdentifier: Int] = [:]
        var output = [UInt32](repeating: .max, count: addresses.count), ownedRows: [Int] = []
        for (logical, address) in addresses.enumerated() {
            let source = Int(address >> 16), row = Int(address & 0xffff)
            precondition(source < input.count && row < input[source].count)
            let value = input[source].sourceRow(at: row), identity = ObjectIdentifier(value.source.layout)
            if let slot = slots[identity] { output[logical] = UInt32(slot) << 16 | UInt32(value.row) }
            else if case .base = value.source.payload, sources.count < 15 {
                let slot = sources.count; slots[identity] = slot; sources.append(value.source)
                output[logical] = UInt32(slot) << 16 | UInt32(value.row)
            } else { ownedRows.append(logical) }
        }
        guard !sources.isEmpty else { return PagePaths(paths, names: names) }
        var parents: [String] = [], rows: [UInt16] = [], lookup: [Data: UInt16] = [:]
        rows.reserveCapacity(ownedRows.count)
        for (ownedRow, logical) in ownedRows.enumerated() {
            var path = paths[logical]
            path.withUTF8 { bytes in
                guard let slash = bytes.lastIndex(of: 47) else { preconditionFailure("page path without a parent") }
                let key = Data(bytes: bytes.baseAddress!, count: slash)
                if let parent = lookup[key] { rows.append(parent) }
                else {
                    let parent = UInt16(parents.count); lookup[key] = parent; rows.append(parent)
                    parents.append(String(decoding: key, as: UTF8.self))
                }
            }
            output[logical] = UInt32(sources.count) << 16 | UInt32(ownedRow)
        }
        if !ownedRows.isEmpty {
            sources.append(ParentSource(payload: .owned(parents: parents, rows: rows), layout: ParentLayout(), count: ownedRows.count))
        }
        return PagePaths(storage: .fragments(ParentFragments(sources: sources, addresses: output)), names: names, parentLayout: ParentLayout())
    }
    func reusingParents(names: IndexSnapshot) -> PagePaths {
        precondition(names.count == count)
        return PagePaths(storage: storage, names: names, parentLayout: parentLayout)
    }
    /// Constant-time proof that page-local rows still have the same parent bytes.
    /// Name columns alone are insufficient: a moved directory may reuse its names.
    func sharesParentLayout(with other: PagePaths) -> Bool { parentLayout === other.parentLayout }
    var parentLayoutIdentity: ObjectIdentifier { ObjectIdentifier(parentLayout) }
    func parent(at row: Int) -> String {
        switch storage {
        case .owned(let parents, let rows): return parents[Int(rows[row])]
        case .base(let base, let first): return base.parentPath(at: first + row)
        case .fragments(let fragments):
            let value = fragments.resolve(row); return value.source.parent(at: value.row)
        }
    }
    private func baseCoordinate(at row: Int) -> (BasePathColumns, Int)? {
        switch storage {
        case .base(let base, let first): return (base, first + row)
        case .owned: return nil
        case .fragments(let fragments):
            let value = fragments.resolve(row); return value.source.baseCoordinate(at: value.row)
        }
    }
    /// Same-base ranks are exact only because the source proved complete UTF-8
    /// path order. Mixed generations and overlay pages compare exact parent bytes.
    func compareParent(at row: Int, to other: PagePaths, row otherRow: Int) -> Int {
        if let (left, physical) = baseCoordinate(at: row) {
            if let (right, otherPhysical) = other.baseCoordinate(at: otherRow), left === right {
                let a = left.parentRank(at: physical), b = right.parentRank(at: otherPhysical)
                return a == b ? 0 : a < b ? -1 : 1
            }
            var right = other.parent(at: otherRow)
            return right.withUTF8 { left.compareParent(at: physical, utf8: $0) }
        }
        if let (right, physical) = other.baseCoordinate(at: otherRow) {
            var left = parent(at: row)
            return left.withUTF8 { -right.compareParent(at: physical, utf8: $0) }
        }
        var left = parent(at: row), right = other.parent(at: otherRow)
        return left.withUTF8 { a in
            right.withUTF8 { b in
                let common = Swift.min(a.count, b.count)
                if common > 0 {
                    let order = memcmp(a.baseAddress!, b.baseAddress!, common)
                    if order != 0 { return Int(order) }
                }
                return a.count == b.count ? 0 : a.count < b.count ? -1 : 1
            }
        }
    }
    subscript(row: Int) -> String { parent(at: row) + "/" + names.name(at: row) }
    /// Compare the virtual parent + slash + basename directly. Binary lookup
    /// must not allocate a complete path at every probe of a million-row index.
    func compare(at row: Int, utf8 bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var scratch = BasePathComparisonScratch()
        return compare(at: row, utf8: bytes, scratch: &scratch)
    }
    func compare(at row: Int, utf8 bytes: UnsafeBufferPointer<UInt8>,
                 scratch: inout BasePathComparisonScratch) -> Int {
        if let (base, physical) = baseCoordinate(at: row) {
            return base.comparePath(at: physical, names: names, nameRow: row, utf8: bytes, scratch: &scratch)
        }
        var prefix = parent(at: row)
        return prefix.withUTF8 { parent in
            let common = Swift.min(parent.count, bytes.count)
            if common > 0 {
                let order = memcmp(parent.baseAddress!, bytes.baseAddress!, common)
                if order != 0 { return Int(order) }
            }
            if bytes.count <= parent.count { return 1 }
            if bytes[parent.count] != 47 { return 47 < bytes[parent.count] ? -1 : 1 }
            return names.compareOriginalName(at: row,
                utf8: UnsafeBufferPointer(rebasing: bytes[(parent.count + 1)...]))
        }
    }
    func matches(_ paths: [String]) -> Bool {
        count == paths.count && indices.allSatisfy { recoveryPathEqual(self[$0], paths[$0]) }
    }
}
