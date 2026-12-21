import Foundation
import SearchCore



/// Immutable page paths, with a thread-safe, connection-local boundary cache.
/// No cold base path/ancestor reads after the first comparison of this page.
private final class FilePageBoundary {
    private let lock = NSLock()
    private var last: [UInt8]?
    func compare(_ paths: PagePaths, to bytes: UnsafeBufferPointer<UInt8>) -> Int {
        guard !paths.isEmpty else { return -1 }
        lock.lock()
        if last == nil { last = Array(paths[paths.count - 1].utf8) }
        let value = last!
        lock.unlock()
        if value.elementsEqual(bytes) { return 0 }
        return value.lexicographicallyPrecedes(bytes) ? -1 : 1
    }
}

final class FilePage {
    let paths: PagePaths
    let entries: PageEntries
    let search: IndexSnapshot
    private var boundary = FilePageBoundary()
    func compareLastPath(to bytes: UnsafeBufferPointer<UInt8>) -> Int { boundary.compare(paths, to: bytes) }
    /// Construct only from the validated base-coordinate binding, before delta
    /// replay. No full path, provenance map, or per-row record address is built.
    init(base: BasePathColumns, rows: Range<Int>, lineage: UUID,
         recordPage: (UInt32) -> EntryRecordPage?) throws {
        guard !rows.isEmpty, rows.count <= PagedFileIndexSnapshot.pageSize else { throw invalidIndex("base query page size") }
        search = try base.search.slicing(rows: rows)
        paths = try PagePaths(base: base, rows: rows, names: search)
        entries = try PageEntries(contiguousBaseRows: rows, lineage: lineage, recordPage: recordPage)
    }
    /// Canonical scan pages share the validated parent/name columns even when
    /// their records still live in the initial mutable working set.
    init(base: BasePathColumns, rows: Range<Int>, entries: PageEntries) throws {
        guard !rows.isEmpty, rows.count <= PagedFileIndexSnapshot.pageSize, entries.count == rows.count else {
            throw invalidIndex("canonical query page size")
        }
        search = try base.search.slicing(rows: rows)
        paths = try PagePaths(base: base, rows: rows, names: search)
        self.entries = entries
    }
    init(paths: [String], entries: PageEntries, search: IndexSnapshot) {
        self.paths = PagePaths(paths, names: search); self.entries = entries; self.search = search
    }
    convenience init(paths: [String], entries: [TreeEntry], search: IndexSnapshot) {
        self.init(paths: paths, entries: PageEntries(entries), search: search)
    }
    convenience init(paths: [String], entries: [TreeEntry], reusing old: FilePage? = nil) throws {
        try self.init(paths: paths, entries: entries, borrowing: old.map { [$0] } ?? [])
    }
    init(paths: [String], entries: [TreeEntry], borrowing sources: [FilePage]) throws {
        precondition(paths.count == entries.count && paths.count <= PagedFileIndexSnapshot.pageSize && sources.count < 16)
        self.entries = PageEntries(entries)
        if sources.count == 1, let old = sources.first, old.paths.matches(paths), zip(old.entries, entries).allSatisfy({ $0.kind == $1.kind }) {
            search = old.search
            self.paths = old.paths
        } else {
            // Only unmatched rows enter this builder. Reserving a whole page
            // for a single insertion would retain thousands of unused offsets.
            var builder = SnapshotBuilder(reserving: sources.isEmpty ? paths.count : 0)
            var addresses: [UInt32] = [], insertedPaths: [String] = []
            addresses.reserveCapacity(paths.count)
            // Production pages are ordered by exact UTF-8 path bytes. Resolve
            // unchanged row origins with one forward merge per source instead
            // of a fresh binary search for every output row. Keep the generic
            // path for callers providing an arbitrary output permutation.
            let ordered = zip(paths, paths.dropFirst()).allSatisfy {
                !$0.1.utf8.lexicographicallyPrecedes($0.0.utf8)
            }
            var cursors = [Int](repeating: 0, count: sources.count)
            for row in paths.indices {
                var path = paths[row]
                try path.withUTF8 { bytes in
                    // Provenance uses exact full-path bytes. Normalization or
                    // canonical String equality cannot authorize a borrowed row.
                    for (source, page) in sources.enumerated() {
                        if ordered {
                            var cursor = cursors[source]
                            while cursor < page.paths.count {
                                let order = page.paths.compare(at: cursor, utf8: bytes)
                                if order < 0 { cursor += 1; continue }
                                cursors[source] = cursor
                                if order == 0 {
                                    addresses.append(UInt32(source) << 16 | UInt32(cursor)); return
                                }
                                break
                            }
                            cursors[source] = cursor
                        } else {
                            var lo = 0, hi = page.paths.count
                            while lo < hi {
                                let mid = (lo + hi) / 2
                                if page.paths.compare(at: mid, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
                            }
                            if lo < page.paths.count, page.paths.compare(at: lo, utf8: bytes) == 0 {
                                addresses.append(UInt32(source) << 16 | UInt32(lo)); return
                            }
                        }
                    }
                    guard let slash = bytes.lastIndex(of: 47) else { throw invalidIndex("query page path without parent") }
                    // Paths are already absolute and canonical. Extract bytes
                    // directly: NSString path processing creates Objective-C
                    // temporaries for every row of a rebuilt page. A slash can
                    // also share a Character with a following combining scalar.
                    try builder.append(name: String(decoding: bytes[(slash + 1)...], as: UTF8.self), kind: entries[row].kind)
                    addresses.append(UInt32(sources.count) << 16 | UInt32(insertedPaths.count))
                    insertedPaths.append(paths[row])
                }
            }
            let inserted = builder.finish()
            if insertedPaths.count == paths.count {
                search = inserted; self.paths = PagePaths(paths, names: search)
            } else {
                search = try IndexSnapshot.composing(sources: sources.map(\.search) + [inserted], addresses: addresses,
                    kinds: entries.map(\.kind))
                self.paths = PagePaths(composing: sources.map(\.paths) + [PagePaths(insertedPaths, names: inserted)],
                    addresses: addresses, names: search, fallbackPaths: paths)
            }
        }
    }
    private enum EditTag { static let bit: UInt32 = 1 << 31 }
    /// Snapshot unknown accessors once, preserving the original boundary API.
    /// Production immutable batches borrow their existing paths and records.
    private struct FrozenPageChanges: DeltaBatch {
        let paths: [String]
        let values: [TreeEntry?]
        var startIndex: Int { 0 }; var endIndex: Int { paths.count }
        subscript(index: Int) -> DeltaChange { DeltaChange(relativePath: paths[index], entry: values[index]) }
        func fullPath(at index: Int, root: String) -> String { paths[index] }
        func entry(at index: Int) -> TreeEntry? { values[index] }
    }
    private struct EditSource<Changes: DeltaBatch> {
        let old: FilePage?
        let changes: Changes
        let indices: [Int]
        // At most the old page's row count can have an exact original row.
        let origins: [Int: Int]
        let root: String
        func origin(_ coordinate: UInt32) -> Int? {
            coordinate & EditTag.bit == 0 ? Int(coordinate) : origins[Int(coordinate & ~EditTag.bit)]
        }
        func entry(_ coordinate: UInt32) -> TreeEntry {
            coordinate & EditTag.bit == 0 ? old!.entries[Int(coordinate)] : changes.entry(at: indices[Int(coordinate & ~EditTag.bit)])!
        }
        func kind(_ coordinate: UInt32) -> UInt8 {
            coordinate & EditTag.bit == 0 ? old!.search.kind(at: Int(coordinate)) : entry(coordinate).kind
        }
        func path(_ coordinate: UInt32) -> String {
            coordinate & EditTag.bit == 0 ? old!.paths[Int(coordinate)] : changes.fullPath(at: indices[Int(coordinate & ~EditTag.bit)], root: root)
        }
    }
    private struct EditedPaths<Changes: DeltaBatch>: RandomAccessCollection {
        typealias Index = Int
        let source: EditSource<Changes>
        let rows: ArraySlice<UInt32>
        var startIndex: Int { 0 }; var endIndex: Int { rows.count }
        subscript(index: Int) -> String { source.path(rows[rows.startIndex + index]) }
    }

    /// The output group can be much larger than one page. Retain only edit
    /// ordinals and output coordinates, never one full path/record per edit.
    /// Optional shared records avoid a second owned-record copy of all pages.
    static func rebuilding<Changes: DeltaBatch>(_ old: FilePage?, changes: Changes,
                           indices: [Int], root: String, shared: EntryTable? = nil) throws -> [FilePage] {
        guard indices.count < Int(EditTag.bit) else { throw invalidIndex("too many page edits") }
        let immutable = changes is [DeltaChange] || changes is ReferencedDeltaBatch ||
            changes is CoordinateDeltaBatch || changes is ReconciliationDeltaBatch || changes is FrozenPageChanges
        if !immutable {
            var paths: [String] = [], records: [TreeEntry?] = []
            paths.reserveCapacity(indices.count); records.reserveCapacity(indices.count)
            for index in indices {
                paths.append(changes.fullPath(at: index, root: root)); records.append(changes.entry(at: index))
            }
            let frozen = FrozenPageChanges(paths: paths, values: records)
            return try rebuilding(old, changes: frozen, indices: Array(frozen.indices), root: root, shared: shared)
        }
        var unique = Set<String>()
        var packed = indices.count >= 4096 ? try CanonicalPathUniqueness(expectedCount: indices.count) : nil
        var ordered = true, duplicate = false, priorPath: String?
        for (ordinal, index) in indices.enumerated() {
            let path = changes.fullPath(at: index, root: root)
            if let priorPath, !recoveryPathPrecedes(priorPath, path) { ordered = false }
            priorPath = path
            let inserted: Bool
            if let packed { inserted = try packed.insert(path, ordinal: ordinal) { changes.fullPath(at: indices[$0], root: root) } }
            else { inserted = unique.insert(path).inserted }
            if !inserted { duplicate = true; break }
        }
        packed = nil; unique.removeAll(keepingCapacity: false); priorPath = nil
        if duplicate { return try rebuildingCanonicalAliases(old, changes: changes, indices: indices, root: root) }
        var order = indices
        if !ordered { order.sort { recoveryPathPrecedes(changes.fullPath(at: $0, root: root), changes.fullPath(at: $1, root: root)) } }
        var origins: [Int: Int] = [:]
        origins.reserveCapacity(min(order.count, old?.paths.count ?? 0))
        var rows: [UInt32] = [], cursor = 0, scratch = BasePathComparisonScratch()
        rows.reserveCapacity((old?.paths.count ?? 0) + order.count)
        for position in order.indices {
            let index = order[position]
            var path = changes.fullPath(at: index, root: root)
            var canonicalAlias = false
            try path.withUTF8 { bytes in
                var comparison = -1
                if let old, cursor < old.paths.count {
                    // Output still retains every coordinate, but only logarithmic
                    // path comparisons touch the mapped base for a sparse edit.
                    var lower = cursor, upper = old.paths.count
                    if order.count > max(1, old.paths.count / 32) {
                        // Dense edits retain the linear merge's bounded total work.
                        while lower < upper && old.paths.compare(at: lower, utf8: bytes, scratch: &scratch) < 0 { lower += 1 }
                    } else {
                        while lower < upper {
                            let middle = lower + (upper - lower) / 2
                            if old.paths.compare(at: middle, utf8: bytes, scratch: &scratch) < 0 { lower = middle + 1 }
                            else { upper = middle }
                        }
                    }
                    rows.append(contentsOf: (cursor..<lower).lazy.map(UInt32.init))
                    cursor = lower
                    if cursor < old.paths.count { comparison = old.paths.compare(at: cursor, utf8: bytes, scratch: &scratch) }
                }
                if let old, cursor < old.paths.count, comparison == 0 {
                    origins[position] = cursor; cursor += 1
                } else {
                    if let old, bytes.contains(where: { $0 >= 128 }) { canonicalAlias = try hasCanonicalAlias(old, path: bytes) }
                    if !canonicalAlias && changes.entry(at: index) == nil { throw invalidIndex("page change deletes missing path") }
                }
                if changes.entry(at: index) != nil { rows.append(EditTag.bit | UInt32(position)) }
            }
            if canonicalAlias { return try rebuildingCanonicalAliases(old, changes: changes, indices: indices, root: root) }
        }
        if let old { while cursor < old.paths.count { rows.append(UInt32(cursor)); cursor += 1 } }
        let source = EditSource(old: old, changes: changes, indices: order, origins: origins, root: root)
        let pieces = max(1, (rows.count + PagedFileIndexSnapshot.pageSize - 1) / PagedFileIndexSnapshot.pageSize)
        let length = max(1, (rows.count + pieces - 1) / pieces)
        var pages: [FilePage] = []
        for start in stride(from: 0, to: rows.count, by: length) {
            pages.append(try autoreleasepool {
                try FilePage(source: source, rows: rows[start..<min(rows.count, start + length)], shared: shared)
            })
        }
        return pages
    }

    private static func hasCanonicalAlias(_ old: FilePage, path: UnsafeBufferPointer<UInt8>) throws -> Bool {
        guard let slash = path.lastIndex(of: 47) else { return false }
        let name = String(decoding: path[(slash + 1)...], as: UTF8.self)
        let parent = String(decoding: path[..<slash], as: UTF8.self)
        let candidates = try CompactSearchEngine(configuration: .init(workers: 1)).search(
            SearchRequest(literal: name, topK: 0), snapshot: old.search).makeCursor()
        while true {
            let batch = candidates.next(limit: 4096)
            if batch.isEmpty { return false }
            for id in batch {
                let row = Int(id - 1)
                if old.search.name(at: row) == name && old.paths.parent(at: row) == parent { return true }
            }
        }
    }

    /// Compatibility for sequential duplicate edits and canonical spelling
    /// aliases. Ordinary byte-exact edits use the compact ordered merge above.
    private static func rebuildingCanonicalAliases(_ old: FilePage?, changes: some DeltaBatch,
                                                   indices: [Int], root: String) throws -> [FilePage] {
        var values = old.map { Dictionary(uniqueKeysWithValues: zip($0.paths, $0.entries)) } ?? [:]
        for index in indices {
            let path = changes.fullPath(at: index, root: root)
            if let entry = changes.entry(at: index) { values[path] = entry }
            else if values.removeValue(forKey: path) == nil { throw invalidIndex("page change deletes missing path") }
        }
        let paths = values.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let pieces = max(1, (paths.count + PagedFileIndexSnapshot.pageSize - 1) / PagedFileIndexSnapshot.pageSize)
        let length = max(1, (paths.count + pieces - 1) / pieces)
        return try stride(from: 0, to: paths.count, by: length).map { start in
            let slice = Array(paths[start..<min(paths.count, start + length)])
            return try FilePage(paths: slice, entries: slice.map { values[$0]! }, borrowing: old.map { [$0] } ?? [])
        }
    }

    private static func sharedEntries<Changes: DeltaBatch>(source: EditSource<Changes>, rows: ArraySlice<UInt32>,
                                                          paths: PagePaths, table: EntryTable) throws -> PageEntries {
        guard let old = source.old, old.entries.lineage == table.lineage else {
            return try PageEntries(paths: paths, table: table)
        }
        var lookup = table.makePathLookup(), resolved = 0
        let nodes = try rows.enumerated().map { row, coordinate -> UInt32 in
            // Only retained rows carry a coordinate proof. A replacement can
            // have the same path/kind but a different, recycled local slot.
            if coordinate & EditTag.bit == 0, let local = old.entries.localNode(at: Int(coordinate)) { return local }
            resolved += 1
            guard let id = lookup.localNode(at: paths[row]), let local = UInt32(exactly: id) else {
                throw invalidIndex("missing edited record path")
            }
            return local
        }
        return try PageEntries(nodes: nodes, table: table, pathLookupRows: resolved)
    }

    private init<Changes: DeltaBatch>(source: EditSource<Changes>, rows: ArraySlice<UInt32>, shared: EntryTable?) throws {
        precondition(rows.count <= PagedFileIndexSnapshot.pageSize)
        if let old = source.old, rows.count == old.paths.count,
           rows.enumerated().allSatisfy({ source.origin($0.element) == $0.offset && source.kind($0.element) == old.search.kind(at: $0.offset) }) {
            if let shared { entries = try Self.sharedEntries(source: source, rows: rows, paths: old.paths, table: shared) }
            else { entries = PageEntries(rows.map { source.entry($0) }) }
            search = old.search; paths = old.paths; boundary = old.boundary; return
        }
        let sources = source.old.map { [$0] } ?? []
        let insertedCount = rows.reduce(0) { $0 + (source.origin($1) == nil ? 1 : 0) }
        var builder = SnapshotBuilder(reserving: insertedCount)
        var addresses: [UInt32] = [], insertedPaths: [String] = []
        addresses.reserveCapacity(rows.count); insertedPaths.reserveCapacity(insertedCount)
        for coordinate in rows {
            if let origin = source.origin(coordinate) {
                precondition(source.old != nil && origin < source.old!.paths.count)
                addresses.append(UInt32(origin))
            } else {
                var path = source.path(coordinate)
                let name = path.withUTF8 { bytes -> String in
                    guard let slash = bytes.lastIndex(of: 47) else { preconditionFailure("page path without a parent") }
                    return String(decoding: bytes[(slash + 1)...], as: UTF8.self)
                }
                try builder.append(name: name, kind: source.kind(coordinate))
                addresses.append(UInt32(sources.count) << 16 | UInt32(insertedPaths.count))
                insertedPaths.append(path)
            }
        }
        let inserted = builder.finish(), selectedPaths = EditedPaths(source: source, rows: rows)
        let builtSearch: IndexSnapshot, builtPaths: PagePaths
        if insertedCount == rows.count {
            builtSearch = inserted; builtPaths = PagePaths(Array(selectedPaths), names: builtSearch)
        } else {
            builtSearch = try IndexSnapshot.composing(sources: sources.map(\.search) + [inserted], addresses: addresses,
                kinds: rows.map { source.kind($0) })
            builtPaths = PagePaths(composing: sources.map(\.paths) + [PagePaths(insertedPaths, names: inserted)],
                addresses: addresses, names: builtSearch, fallbackPaths: Array(selectedPaths))
        }
        if let shared { entries = try Self.sharedEntries(source: source, rows: rows, paths: builtPaths, table: shared) }
        else { entries = PageEntries(rows.map { source.entry($0) }) }
        search = builtSearch; paths = builtPaths
    }

    /// Existing paths retain the compact parent columns; kind changes only copy
    /// the already-normalized name columns, without rebuilding full paths.
    init(paths: PagePaths, entries: [TreeEntry], reusing old: FilePage) throws {
        self.entries = PageEntries(entries)
        if zip(old.entries, entries).allSatisfy({ $0.kind == $1.kind }) { search = old.search }
        else {
            search = try IndexSnapshot.composing(sources: [old.search], addresses: entries.indices.map(UInt32.init), kinds: entries.map(\.kind))
        }
        self.paths = paths.reusingParents(names: search); boundary = old.boundary
    }
    init(paths: PagePaths, entries: PageEntries, reusing old: FilePage, changedKinds: Bool) throws {
        self.entries = entries
        if !changedKinds { search = old.search }
        else {
            search = try IndexSnapshot.composing(sources: [old.search], addresses: entries.indices.map(UInt32.init), kinds: entries.map(\.kind))
        }
        self.paths = paths.reusingParents(names: search); boundary = old.boundary
    }
    private init(paths: PagePaths, entries: PageEntries, search: IndexSnapshot, boundary: FilePageBoundary) {
        self.paths = paths; self.entries = entries; self.search = search; self.boundary = boundary
    }
    func rebinding(to table: EntryTable) throws -> FilePage {
        let updated = try entries.rebinding(to: table, paths: paths)
        return updated === entries ? self : FilePage(paths: paths, entries: updated, search: search, boundary: boundary)
    }
    /// Merge two adjacent canonical pages without materializing full paths or
    /// re-resolving shared local coordinates when both sides share the table lineage.
    static func merging(_ left: FilePage, _ right: FilePage, shared: EntryTable?) throws -> FilePage {
        let leftCount = left.paths.count, rightCount = right.paths.count
        var addresses: [UInt32] = [], kinds: [UInt8] = []
        addresses.reserveCapacity(leftCount + rightCount)
        kinds.reserveCapacity(leftCount + rightCount)
        for row in 0..<leftCount {
            addresses.append(UInt32(row))
            kinds.append(left.search.kind(at: row))
        }
        for row in 0..<rightCount {
            addresses.append((UInt32(1) << 16) | UInt32(row))
            kinds.append(right.search.kind(at: row))
        }
        let builtSearch = try IndexSnapshot.composing(sources: [left.search, right.search], addresses: addresses, kinds: kinds)
        let builtPaths = PagePaths(composing: [left.paths, right.paths], addresses: addresses, names: builtSearch,
            fallbackPaths: Array(left.paths) + Array(right.paths))
        let builtEntries: PageEntries
        if let shared, left.entries.lineage == shared.lineage, right.entries.lineage == shared.lineage {
            var nodes: [UInt32] = []
            nodes.reserveCapacity(leftCount + rightCount)
            var allBound = true
            for row in 0..<leftCount {
                if let local = left.entries.localNode(at: row) { nodes.append(local) }
                else { allBound = false; break }
            }
            if allBound {
                for row in 0..<rightCount {
                    if let local = right.entries.localNode(at: row) { nodes.append(local) }
                    else { allBound = false; break }
                }
            }
            builtEntries = allBound ? try PageEntries(nodes: nodes, table: shared, pathLookupRows: 0) :
                try PageEntries(paths: builtPaths, table: shared)
        } else if let shared {
            builtEntries = try PageEntries(paths: builtPaths, table: shared)
        } else {
            builtEntries = PageEntries(Array(left.entries) + Array(right.entries))
        }
        return FilePage(paths: builtPaths, entries: builtEntries, search: builtSearch, boundary: right.boundary)
    }
}

/// Canonical path order equals the disk delta replay order. Query rows are snapshot-scoped;
/// inserting a path can shift later row IDs, but unchanged page columns stay shared.
public final class PagedFileIndexSnapshot {
    private final class LogicalRows {}
    private let logicalRows: LogicalRows
    static let pageSize = 4096
    public let manifest: IndexManifest
    let pages: [FilePage]
    public let search: SegmentedIndexSnapshot
    public let memoryUpdate: MemoryUpdateReport
    let identities: EntryIdentities?
    public var identitySession: UUID? { identities?.session }
    public var count: Int { search.count }
    init(manifest: IndexManifest, pages: [FilePage], memoryUpdate: MemoryUpdateReport, identities: EntryIdentities? = nil) {
        logicalRows = LogicalRows()
        self.manifest = manifest; self.pages = pages; self.memoryUpdate = memoryUpdate
        self.identities = identities
        search = SegmentedIndexSnapshot(segments: pages.map(\.search), token: manifest.token)
    }
    private init(repacked source: PagedFileIndexSnapshot, logicalRows: LogicalRows) {
        self.logicalRows = logicalRows
        manifest = source.manifest; pages = source.pages; search = source.search
        memoryUpdate = source.memoryUpdate; identities = source.identities
    }
    /// Only storage installation establishes this proof: validated compaction
    /// replay preserves the current generation's complete canonical row order.
    /// Matching public tokens alone never authorizes result-coordinate reuse.
    func repacked(preservingRowsOf previous: PagedFileIndexSnapshot) throws -> PagedFileIndexSnapshot {
        guard manifest.usesMappedBase, previous.manifest.usesMappedBase,
              manifest.token == previous.manifest.token, count == previous.count,
              recoveryPathEqual(manifest.root, previous.manifest.root),
              let identities, let prior = previous.identities,
              identities.token == manifest.token, prior.token == manifest.token,
              identities.session == prior.session, identities.nextID == prior.nextID else {
            throw invalidIndex("repacked snapshot does not preserve the published generation")
        }
        return PagedFileIndexSnapshot(repacked: self, logicalRows: previous.logicalRows)
    }
    func sharesLogicalRows(with other: PagedFileIndexSnapshot) -> Bool { logicalRows === other.logicalRows }
    static func build(_ tree: IncrementalTree) throws -> [FilePage] {
        try makePages(tree, columns: nil, capturePaths: false).pages
    }
    static func basePages(_ base: BasePathColumns, lineage: UUID,
                          recordPage: (UInt32) -> EntryRecordPage?) throws -> [FilePage] {
        var result: [FilePage] = []
        result.reserveCapacity((base.count + pageSize - 1) / pageSize)
        for first in stride(from: 0, to: base.count, by: pageSize) {
            result.append(try FilePage(base: base, rows: first..<min(first + pageSize, base.count),
                                       lineage: lineage, recordPage: recordPage))
        }
        return result
    }
    /// Exact provenance needed to temporarily encode a hit as parent-rank/row.
    /// Mixed overlays, moved paths, independently mapped bases, and copied or
    /// changed keys retain the general comparison path.
    var canonicalBaseForPathSort: BasePathColumns? {
        guard let first = pages.first?.paths.baseRange, first.rows.lowerBound == 0,
              first.base.count == count else { return nil }
        for (index, page) in pages.enumerated() {
            let lower = index * Self.pageSize, upper = min(lower + Self.pageSize, count)
            guard lower < count, let layout = page.paths.baseRange, layout.base === first.base,
                  layout.rows == (lower..<upper),
                  page.search.sharesNameSlice(of: first.base.search, rows: layout.rows) else { return nil }
        }
        return first.base
    }
    static func restoring(_ tree: IncrementalTree, columns: RecoverySearchColumns, capturePaths: Bool = true) throws -> (pages: [FilePage], report: SearchColumnReuseReport, paths: PagedSlotMap<String>) {
        try makePages(tree, columns: columns, capturePaths: capturePaths)
    }
    private static func makePages(_ tree: IncrementalTree, columns: RecoverySearchColumns?, capturePaths: Bool) throws -> (pages: [FilePage], report: SearchColumnReuseReport, paths: PagedSlotMap<String>) {
        // Keep full paths for at most one output page. The tree traversal sorts
        // integer sibling tasks instead of materializing and sorting every path.
        var rows: [(id: UInt32, path: String, name: String)] = []
        var sharedPaths = PagedSlotMap<String>()
        rows.reserveCapacity(pageSize)
        var pages: [FilePage] = [], report = SearchColumnReuseReport()
        pages.reserveCapacity((tree.entries.count + pageSize - 1) / pageSize)
        func flush() throws {
            let slice = rows[...]
            let entries = try PageEntries(nodes: slice.map(\.id), table: tree.entries)
            // Most replayed rows still form a contiguous range of the base. Pin
            // that validated range instead of copying both name arenas again.
            if let columns, let first = slice.first, let base = columns.row(for: UInt64(first.id), name: first.name),
               slice.enumerated().allSatisfy({ index, row in
                   columns.row(for: UInt64(row.id), name: row.name) == base + index &&
                   columns.source.kind(at: base + index) == entries[index].kind
               }) {
                let search = try columns.source.slicing(rows: base..<base + slice.count)
                pages.append(FilePage(paths: slice.map(\.path), entries: entries, search: search))
                report.copiedRows += slice.count
                return
            }
            var builder = SnapshotBuilder(reserving: slice.count)
            for (index, row) in slice.enumerated() {
                let kind = entries[index].kind
                if let columns, let old = columns.row(for: UInt64(row.id), name: row.name) {
                    try builder.append(copying: columns.source, row: old, kind: kind)
                    report.copiedRows += 1
                } else {
                    try builder.append(name: row.name, kind: kind)
                    report.normalizedRows += 1
                }
            }
            pages.append(FilePage(paths: slice.map(\.path), entries: entries, search: builder.finish()))
        }
        try tree.entries.forEachCanonicalNode { id, path, name in
            rows.append((id, path, name))
            if capturePaths { sharedPaths[UInt64(id)] = path }
            if rows.count == pageSize {
                try flush()
                rows.removeAll(keepingCapacity: true)
            }
        }
        if !rows.isEmpty { try flush() }
        return (pages, report, sharedPaths)
    }
    static func initial(manifest: IndexManifest, tree: IncrementalTree) throws -> PagedFileIndexSnapshot {
        let pages = try build(tree)
        return PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                rebuiltRows: tree.entries.count, rebuiltSearchRows: tree.entries.count), identities: try EntryIdentities(pages: pages, entries: tree.entries))
    }
    func applying(_ changes: some DeltaBatch, root: String, entries shared: EntryTable? = nil) throws -> (pages: [FilePage], report: MemoryUpdateReport) {
        if let shared, !recoveryPathEqual(shared.root, root) { throw invalidIndex("shared update root mismatch") }
        func share(_ page: FilePage) throws -> FilePage {
            if let shared { return try page.rebinding(to: shared) }
            return page
        }
        var lookup = shared?.makePathLookup()
        let verified: VerifiedLocalNodes? = shared.flatMap { after in
            guard let before = identities?.entryTable, recoveryPathEqual(before.root, root),
                  let value = changes.verifiedLocalNodes(before: before, after: after),
                  value.count == changes.count, value.matches(before: before, after: after) else { return nil }
            return value
        }
        func updatedLocal(at index: Int, path: String) -> UInt64? {
            if let verified {
                let local = verified.after(at: index)
                return local == 0 ? nil : UInt64(local)
            }
            return lookup?.localNode(at: path)
        }
        // Group change ordinals, not another dense array of complete paths and
        // TreeEntry copies. Materialize boundary strings one page at a time.
        var groups: [Int: [Int]] = [:]
        for index in changes.indices {
            var path = changes.fullPath(at: index, root: root)
            if let shared {
                let local = updatedLocal(at: index, path: path)
                guard observedEqual(local.flatMap { shared.entry(atNode: $0) }, changes.entry(at: index)) else {
                    throw invalidIndex("shared update differs from durable delta")
                }
            }
            let target = path.withUTF8 { bytes -> Int in
                var lo = 0, hi = pages.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if pages[mid].compareLastPath(to: bytes) < 0 { lo = mid + 1 } else { hi = mid }
                }
                return max(0, min(lo, pages.count - 1))
            }
            groups[target, default: []].append(index)
        }
        var result: [FilePage] = []
        for page in 0..<max(1, pages.count) {
            guard let updates = groups.removeValue(forKey: page) else { if page < pages.count { result.append(pages[page]) }; continue }
            let old = page < pages.count ? pages[page] : nil
            if let old {
                // Existing paths need no dictionary rebuild or sort. In the common
                // metadata-only case the shared path only rebinds record references.
                var replacements: [(Int, TreeEntry)] = []
                var coordinatesChanged = false
                var scratch = BasePathComparisonScratch()
                for index in updates {
                    guard let entry = changes.entry(at: index) else { break }
                    var path = changes.fullPath(at: index, root: root)
                    let lo = path.withUTF8 { bytes -> Int in
                        var lo = 0, hi = old.paths.count
                        while lo < hi {
                            let mid = (lo + hi) / 2
                            if old.paths.compare(at: mid, utf8: bytes, scratch: &scratch) < 0 { lo = mid + 1 } else { hi = mid }
                        }
                        return lo
                    }
                    guard lo < old.paths.count, old.paths[lo] == path else { break }
                    if shared != nil, old.entries.localNode(at: lo).map(UInt64.init) != updatedLocal(at: index, path: path) {
                        coordinatesChanged = true
                    }
                    replacements.append((lo, entry))
                }
                if replacements.count == updates.count {
                    if let shared {
                        // A sweep followed by replay can recycle a local slot while
                        // preserving the exact path and file observation. In that
                        // case resolve this page's addresses again, not just pages.
                        let records = try coordinatesChanged ? PageEntries(paths: old.paths, table: shared) :
                            old.entries.rebinding(to: shared, paths: old.paths)
                        for (row, entry) in replacements {
                            guard observedEqual(records[row], entry) else { throw invalidIndex("shared update record mismatch") }
                        }
                        let kinds = replacements.contains { old.search.kind(at: $0.0) != $0.1.kind }
                        result.append(try FilePage(paths: old.paths, entries: records, reusing: old, changedKinds: kinds))
                    } else {
                        var entries = Array(old.entries)
                        for (row, entry) in replacements { entries[row] = entry }
                        result.append(try FilePage(paths: old.paths, entries: entries, reusing: old))
                    }
                    continue
                }
            }
            for page in try FilePage.rebuilding(old, changes: changes, indices: updates, root: root, shared: shared) {
                result.append(try share(page))
            }
        }
        // Bound fragmentation after deletions. Only a small neighboring page is rebuilt.
        var merged: [FilePage] = []
        for page in result {
            if let last = merged.last, (last.paths.count < Self.pageSize / 2 || page.paths.count < Self.pageSize / 2),
               last.paths.count + page.paths.count <= Self.pageSize {
                merged.removeLast()
                merged.append(try FilePage.merging(last, page, shared: shared))
            } else { merged.append(page) }
        }
        let oldPages = Set(pages.map(ObjectIdentifier.init)), oldColumns = Set(pages.map { ObjectIdentifier($0.search) })
        let reused = merged.filter { oldPages.contains(ObjectIdentifier($0)) }.count
        let rows = merged.filter { !oldPages.contains(ObjectIdentifier($0)) }.reduce(0) { $0 + $1.paths.count }
        let searchRows = merged.filter { !oldColumns.contains(ObjectIdentifier($0.search)) }.reduce(0) { $0 + $1.paths.count }
        // Report logical path/search-page work before rebinding record references.
        // Every unchanged page must also switch any changed 256-row record page;
        // a record page can straddle two search pages after splits or insertions.
        if let shared { merged = try merged.map { try $0.rebinding(to: shared) } }
        return (merged, MemoryUpdateReport(pages: merged.count, reusedPages: reused, rebuiltRows: rows, rebuiltSearchRows: searchRows))
    }
    public func path(at row: Int) -> String {
        precondition((0..<count).contains(row))
        var lo = 0, hi = pages.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if search.starts[mid] <= row { lo = mid + 1 } else { hi = mid }
        }
        return pages[lo - 1].paths[row - search.starts[lo - 1]]
    }
    private func location(at row: Int) -> (page: Int, row: Int) {
        precondition((0..<count).contains(row))
        var lo = 0, hi = pages.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if search.starts[mid] <= row { lo = mid + 1 } else { hi = mid }
        }
        return (lo - 1, row - search.starts[lo - 1])
    }
    public func identity(at row: Int) -> StableEntryID? {
        guard identities != nil else { return nil }
        let address = location(at: row)
        return identity(page: address.page, row: address.row)
    }
    func identity(page: Int, row: Int) -> StableEntryID? {
        guard let identities else { return nil }
        let source = pages[page]
        if source.entries.lineage == identities.lineage,
           let lineage = source.entries.lineage, let local = source.entries.localNode(at: row) {
            return identities.identity(atLocal: local, lineage: lineage)
        }
        return identities.identity(at: source.paths[row])
    }
    /// Read only the displayed row; the GUI never materializes the full index.
    public func metadata(at row: Int) -> EntryMetadata {
        precondition((0..<count).contains(row))
        var lo = 0, hi = pages.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if search.starts[mid] <= row { lo = mid + 1 } else { hi = mid }
        }
        return pages[lo - 1].entries.metadata(at: row - search.starts[lo - 1])
    }
    public func parentIdentity(at row: Int) -> StableEntryID? {
        guard identities != nil else { return nil }
        let address = location(at: row)
        return parentIdentity(page: address.page, row: address.row)
    }
    func parentIdentity(page: Int, row: Int) -> StableEntryID? {
        guard let identities else { return nil }
        let source = pages[page]
        if source.entries.lineage == identities.lineage,
           let lineage = source.entries.lineage, let local = source.entries.localNode(at: row) {
            return identities.parentIdentity(atLocal: local, lineage: lineage)
        }
        return identities.identity(at: source.paths.parent(at: row))
    }
    /// Resolve an old selection against this snapshot. A deleted or foreign-session ID returns nil.
    public func path(for identity: StableEntryID) -> String? { identities?.path(for: identity) }
    public func query(_ request: SearchRequest, configuration: EngineConfiguration = EngineConfiguration(),
                      cancellation: CancellationToken? = nil) throws -> SegmentedResultHandle {
        try SegmentedSearchEngine(configuration: configuration).search(request, snapshot: search, cancellation: cancellation)
    }
    /// Explicit compatibility/export path; regular resident queries never materialize this.
    public func materialized() throws -> FileIndexSnapshot {
        let packed = try Self.packed(pages: pages, root: manifest.root, token: manifest.token,
                                     startedAt: manifest.startedAt, coverage: manifest.coverage)
        return FileIndexSnapshot(manifest: manifest, search: packed.search, parents: packed.parents, metadata: packed.metadata.materialized)
    }
    /// Pages already have canonical path order and normalized search columns. Compaction
    /// must not sort the working tree or normalize every filename a second time.
    static func packed(pages: [FilePage], root: String, token: SnapshotToken,
                       startedAt: Date, coverage: ScanCoverage) throws -> ScannedIndex {
        let count = pages.reduce(0) { $0 + $1.paths.count }
        var builder = SnapshotBuilder(reserving: count), metadata: [EntryMetadata] = [], parents: [UInt32] = []
        metadata.reserveCapacity(count); parents.reserveCapacity(count)
        var directories: [String: UInt32] = [root: UInt32.max]
        for page in pages {
            for row in page.paths.indices {
                let path = page.paths[row], entry = page.entries[row]
                let bytes = path.utf8
                guard let slash = bytes.lastIndex(of: 47) else { throw invalidIndex("page snapshot invalid path") }
                // A filename can begin with a combining scalar, which would join the slash
                // into one Character. Path separators must be located by UTF-8 byte.
                let parentPath = slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self)
                guard let parent = directories[parentPath] else { throw invalidIndex("page snapshot missing parent") }
                if entry.metadata.isDirectory { directories[path] = UInt32(metadata.count) }
                try builder.append(copying: page.search, row: row, kind: entry.kind)
                metadata.append(entry.metadata); parents.append(parent)
            }
        }
        return ScannedIndex(root: root, startedAt: startedAt, completedAt: Date(), coverage: coverage,
            search: builder.finish(token: token), parents: parents, metadata: metadata)
    }
    private static func less(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.lexicographicallyPrecedes(rhs.utf8) }
}
