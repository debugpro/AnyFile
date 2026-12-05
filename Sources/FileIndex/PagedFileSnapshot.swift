import Foundation
import SearchCore

public struct MemoryUpdateReport: Codable {
    public let pages: Int
    public let reusedPages: Int
    public let rebuiltRows: Int
    public let rebuiltSearchRows: Int
}

final class FilePage {
    let paths: PagePaths
    let entries: PageEntries
    let search: IndexSnapshot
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
    private struct EditedRow {
        let entry: TreeEntry
        let origin: Int?
    }

    /// Dictionary construction already identifies every unchanged source row.
    /// Carry that proof through sorting and balanced splitting instead of
    /// comparing each resulting path with the source a second time. The local
    /// dictionary owns its original keys, including their exact Unicode bytes.
    static func rebuilding(_ old: FilePage?, changes: some DeltaBatch,
                           indices: [Int], root: String) throws -> [FilePage] {
        var rows: [String: EditedRow] = old.map { page in
            Dictionary(uniqueKeysWithValues: page.paths.indices.lazy.map { row in
                (page.paths[row], EditedRow(entry: page.entries[row], origin: row))
            })
        } ?? [:]
        for index in indices {
            let path = changes.fullPath(at: index, root: root)
            if let entry = changes.entry(at: index) {
                rows[path] = EditedRow(entry: entry, origin: rows[path]?.origin)
            } else if rows.removeValue(forKey: path) == nil {
                throw invalidIndex("page delta deletes missing path")
            }
        }
        let paths = rows.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let pieces = max(1, (paths.count + PagedFileIndexSnapshot.pageSize - 1) / PagedFileIndexSnapshot.pageSize)
        let length = max(1, (paths.count + pieces - 1) / pieces)
        var pages: [FilePage] = []
        for start in stride(from: 0, to: paths.count, by: length) {
            let slice = Array(paths[start..<min(paths.count, start + length)])
            let values = slice.map { rows[$0]! }
            pages.append(try FilePage(paths: slice, rows: values, borrowing: old))
        }
        return pages
    }

    /// Only rebuilding() constructs this proof; a path supplied by an external
    /// caller can never choose an origin without the dictionary's original key.
    private init(paths: [String], rows: [EditedRow], borrowing old: FilePage?) throws {
        precondition(paths.count == rows.count && paths.count <= PagedFileIndexSnapshot.pageSize)
        entries = PageEntries(rows.map(\.entry))
        if let old, rows.count == old.paths.count,
           rows.enumerated().allSatisfy({ $0.element.origin == $0.offset && $0.element.entry.kind == old.search.kind(at: $0.offset) }) {
            search = old.search; self.paths = old.paths; return
        }
        let sources = old.map { [$0] } ?? []
        let insertedCount = rows.reduce(0) { $0 + ($1.origin == nil ? 1 : 0) }
        var builder = SnapshotBuilder(reserving: insertedCount)
        var addresses: [UInt32] = [], insertedPaths: [String] = []
        addresses.reserveCapacity(rows.count); insertedPaths.reserveCapacity(insertedCount)
        for row in rows.indices {
            if let origin = rows[row].origin {
                precondition(old != nil && origin < old!.paths.count)
                addresses.append(UInt32(origin))
            } else {
                var path = paths[row]
                try path.withUTF8 { bytes in
                    guard let slash = bytes.lastIndex(of: 47) else { throw invalidIndex("query page path without parent") }
                    try builder.append(name: String(decoding: bytes[(slash + 1)...], as: UTF8.self), kind: rows[row].entry.kind)
                }
                addresses.append(UInt32(sources.count) << 16 | UInt32(insertedPaths.count))
                insertedPaths.append(paths[row])
            }
        }
        let inserted = builder.finish()
        if insertedCount == paths.count {
            search = inserted; self.paths = PagePaths(paths, names: search)
        } else {
            search = try IndexSnapshot.composing(sources: sources.map(\.search) + [inserted], addresses: addresses,
                kinds: rows.map { $0.entry.kind })
            self.paths = PagePaths(composing: sources.map(\.paths) + [PagePaths(insertedPaths, names: inserted)],
                addresses: addresses, names: search, fallbackPaths: paths)
        }
    }

    /// Existing paths retain the compact parent columns; kind changes only copy
    /// the already-normalized name columns, without rebuilding full paths.
    init(paths: PagePaths, entries: [TreeEntry], reusing old: FilePage) throws {
        self.entries = PageEntries(entries)
        if zip(old.entries, entries).allSatisfy({ $0.kind == $1.kind }) { search = old.search }
        else {
            search = try IndexSnapshot.composing(sources: [old.search], addresses: entries.indices.map(UInt32.init), kinds: entries.map(\.kind))
        }
        self.paths = paths.reusingParents(names: search)
    }
    init(paths: PagePaths, entries: PageEntries, reusing old: FilePage, changedKinds: Bool) throws {
        self.entries = entries
        if !changedKinds { search = old.search }
        else {
            search = try IndexSnapshot.composing(sources: [old.search], addresses: entries.indices.map(UInt32.init), kinds: entries.map(\.kind))
        }
        self.paths = paths.reusingParents(names: search)
    }
    private init(paths: PagePaths, entries: PageEntries, search: IndexSnapshot) {
        self.paths = paths; self.entries = entries; self.search = search
    }
    func rebinding(to table: EntryTable) throws -> FilePage {
        let updated = try entries.rebinding(to: table, paths: paths)
        return updated === entries ? self : FilePage(paths: paths, entries: updated, search: search)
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
        guard manifest.formatVersion == 4, previous.manifest.formatVersion == 4,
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
        // Group change ordinals, not another dense array of complete paths and
        // TreeEntry copies. Materialize boundary strings one page at a time.
        var groups: [Int: [Int]] = [:]
        for index in changes.indices {
            var path = changes.fullPath(at: index, root: root)
            if let shared {
                let local = lookup?.localNode(at: path)
                guard observedEqual(local.flatMap { shared.entry(atNode: $0) }, changes.entry(at: index)) else {
                    throw invalidIndex("shared update differs from durable delta")
                }
            }
            let target = path.withUTF8 { bytes -> Int in
                var lo = 0, hi = pages.count
                while lo < hi {
                    let mid = (lo + hi) / 2, paths = pages[mid].paths
                    if paths.compare(at: paths.count - 1, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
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
                for index in updates {
                    guard let entry = changes.entry(at: index) else { break }
                    var path = changes.fullPath(at: index, root: root)
                    let lo = path.withUTF8 { bytes -> Int in
                        var lo = 0, hi = old.paths.count
                        while lo < hi {
                            let mid = (lo + hi) / 2
                            if old.paths.compare(at: mid, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
                        }
                        return lo
                    }
                    guard lo < old.paths.count, old.paths[lo] == path else { break }
                    if shared != nil, old.entries.localNode(at: lo).map(UInt64.init) != lookup?.localNode(at: path) {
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
            for page in try FilePage.rebuilding(old, changes: changes, indices: updates, root: root) {
                result.append(try share(page))
            }
        }
        // Bound fragmentation after deletions. Only a small neighboring page is rebuilt.
        var merged: [FilePage] = []
        for page in result {
            if let last = merged.last, (last.paths.count < Self.pageSize / 2 || page.paths.count < Self.pageSize / 2),
               last.paths.count + page.paths.count <= Self.pageSize {
                merged.removeLast()
                merged.append(try share(FilePage(paths: Array(last.paths) + Array(page.paths), entries: Array(last.entries) + Array(page.entries), borrowing: [last, page])))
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
        return FileIndexSnapshot(manifest: manifest, search: packed.search, parents: packed.parents, metadata: packed.metadata)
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
