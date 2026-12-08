import Foundation
import Darwin
import SearchCore



/// A pinned immutable generation and arbitrary-offset pages. Complete unsorted
/// results use an implicit interval; filtered unsorted results keep adaptive bits/rows.
/// Whole-result sorting never copies all paths/metadata into the window process.
final class BrowseResult {
    enum Reuse: Equatable { case none, identical, filtered, merged, repacked, reversed, sortedIndex }
    let snapshot: PagedFileIndexSnapshot
    let status: ResidentStatus
    let rows: BrowseRows // High 32 bits: page; low 32 bits: local row.
    let elapsedMs: Double
    let selectedRow: Int?
    let reuse: Reuse
    private let pattern: FilenamePattern
    private let sort: BrowseSort
    private let ordered: Bool
    private let ascending: Bool

    init(snapshot: PagedFileIndexSnapshot, status: ResidentStatus, query: String, sort: BrowseSort,
         ascending: Bool, selection: StableEntryID?, cancellation: CancellationToken,
         previous: BrowseResult? = nil, ordered: Bool = true, sortCache: BrowseSortCache? = nil) throws {
        let began = monotonicMilliseconds()
        let pattern = FilenamePattern(query)
        self.pattern = pattern; self.sort = sort; self.ascending = ascending; self.ordered = ordered
        if cancellation.isCancelled { throw SearchError.cancelled }
        if !ordered && pattern.matchesEveryName {
            self.snapshot = snapshot; self.status = status
            rows = BrowseRows(all: snapshot); reuse = .none
            if let selection, let path = snapshot.path(for: selection), let address = snapshot.address(atPath: path) {
                selectedRow = rows.firstIndex(of: address)
            } else { selectedRow = nil }
            if cancellation.isCancelled { throw SearchError.cancelled }
            elapsedMs = monotonicMilliseconds() - began
            return
        }
        if !ordered {
            let resultRows: BrowseRows
            if let previous, !previous.ordered, snapshot === previous.snapshot, pattern == previous.pattern {
                resultRows = previous.rows; reuse = .identical
            } else if let previous, !previous.ordered, snapshot === previous.snapshot,
                      pattern.isRefinement(of: previous.pattern), previous.rows.count < max(4096, snapshot.count / 8) {
                if let candidates = previous.rows.indexedMatches {
                    let filtered = try candidates.selectingMatches(pattern: pattern, cancellation: cancellation)
                    resultRows = try BrowseRows(matches: filtered, cancellation: cancellation)
                } else {
                    var addresses: [UInt64] = []
                    for (index, address) in previous.rows.enumerated() {
                        if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                        if pattern.matches(snapshot: snapshot.pages[Int(address >> 32)].search, row: Int(address & 0xffffffff)) {
                            addresses.append(address)
                        }
                    }
                    resultRows = BrowseRows(addresses)
                }
                reuse = .filtered
            } else {
                let matches = try SegmentedSearchEngine().search(pattern,
                    snapshot: snapshot.search, cancellation: cancellation)
                resultRows = try BrowseRows(matches: matches, cancellation: cancellation); reuse = .none
            }
            if cancellation.isCancelled { throw SearchError.cancelled }
            self.snapshot = snapshot; self.status = status; rows = resultRows
            if let selection, let path = snapshot.path(for: selection), let address = snapshot.address(atPath: path) {
                selectedRow = rows.firstIndex(of: address)
            } else { selectedRow = nil }
            elapsedMs = monotonicMilliseconds() - began
            return
        }
        if let previous, previous.ordered, snapshot === previous.snapshot, sort == previous.sort,
           ascending == previous.ascending,
           pattern == previous.pattern || pattern.matchesEveryName && previous.pattern.matchesEveryName {
            self.snapshot = snapshot; self.status = status; rows = previous.rows; reuse = .identical
            if let selection, let path = snapshot.path(for: selection), let address = snapshot.address(atPath: path) {
                selectedRow = rows.firstIndex(of: address)
            } else { selectedRow = nil }
            if cancellation.isCancelled { throw SearchError.cancelled }
            elapsedMs = monotonicMilliseconds() - began
            return
        }
        let resultRows: BrowseRows
        let cached = sortCache?.lookup(snapshot, sort: sort, ascending: ascending)
        let sparsePredecessor = previous.map { $0.ordered && snapshot === $0.snapshot &&
            $0.rows.count < max(4096, snapshot.count / 8) && sort == $0.sort && ascending == $0.ascending &&
            pattern.isRefinement(of: $0.pattern) } ?? false
        if let cached, let coordinates = cached.rows.packedCoordinates, !sparsePredecessor {
            if pattern.matchesEveryName, cached.coverage == nil {
                resultRows = cached.rows; reuse = .sortedIndex
            } else {
                let matches = try SegmentedSearchEngine().search(pattern, snapshot: snapshot.search, cancellation: cancellation)
                if matches.totalCount >= max(4096, snapshot.count / 16), try cached.covers(matches, cancellation: cancellation) {
                    resultRows = BrowseRows(ordered: try matches.selectingOrder(coordinates, cancellation: cancellation))
                    reuse = .sortedIndex
                } else {
                    resultRows = BrowseRows(try Self.collectAndSort(snapshot: snapshot, pattern: pattern, sort: sort,
                        ascending: ascending, cancellation: cancellation, matches: matches)); reuse = .none
                    sortCache?.store(resultRows, snapshot: snapshot, sort: sort, ascending: ascending, coverage: matches)
                }
            }
        } else if let previous, previous.ordered, let reversed = try previous.reversing(snapshot: snapshot, pattern: pattern, sort: sort,
                                                               ascending: ascending, cancellation: cancellation) {
            resultRows = BrowseRows(reversed); reuse = .reversed
        } else if let previous, previous.ordered, let refined = try previous.refining(snapshot: snapshot, pattern: pattern, sort: sort,
                                                                    ascending: ascending, cancellation: cancellation) {
            resultRows = BrowseRows(refined.0); reuse = refined.1
        } else if let sortCache, sortCache.canStore(snapshot), !pattern.matchesEveryName {
            let matches = try SegmentedSearchEngine().search(pattern, snapshot: snapshot.search, cancellation: cancellation)
            resultRows = BrowseRows(try Self.collectAndSort(snapshot: snapshot, pattern: pattern, sort: sort,
                ascending: ascending, cancellation: cancellation, matches: matches)); reuse = .none
            sortCache.store(resultRows, snapshot: snapshot, sort: sort, ascending: ascending, coverage: matches)
        } else {
            reuse = .none
            resultRows = BrowseRows(try Self.collectAndSort(snapshot: snapshot, pattern: pattern, sort: sort,
                ascending: ascending, cancellation: cancellation))
        }
        if cancellation.isCancelled { throw SearchError.cancelled }
        if let selection, let path = snapshot.path(for: selection), let address = snapshot.address(atPath: path) {
            selectedRow = resultRows.firstIndex(of: address)
        } else { selectedRow = nil }
        self.snapshot = snapshot; self.status = status; rows = resultRows
        sortCache?.store(resultRows, snapshot: snapshot, sort: sort, ascending: ascending)
        elapsedMs = monotonicMilliseconds() - began
    }

    /// Direction changes invert primary-key groups, not canonical path ties.
    /// Borrow the completed result only for this call; the new result owns its
    /// coordinates and never keeps a chain of earlier BrowseResult objects.
    private func reversing(snapshot: PagedFileIndexSnapshot, pattern: FilenamePattern, sort: BrowseSort,
                           ascending: Bool, cancellation: CancellationToken) throws -> [UInt64]? {
        guard snapshot === self.snapshot, sort == self.sort, ascending != self.ascending,
              pattern == self.pattern || pattern.matchesEveryName && self.pattern.matchesEveryName else { return nil }
        if sort == .size {
            return try reversingNumeric(snapshot: snapshot, cancellation: cancellation, key: SizeSortKey.self)
        }
        if sort == .modified {
            return try reversingNumeric(snapshot: snapshot, cancellation: cancellation, key: ModificationKey.self)
        }
        var output: [UInt64] = []
        var end = rows.count, comparisons = 0
        while end > 0 {
            if cancellation.isCancelled { throw SearchError.cancelled }
            var first = end - 1
            while first > 0 {
                comparisons += 1
                if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                guard Self.equalSortKey(rows[first - 1], rows[first], snapshot: snapshot, sort: sort) else { break }
                first -= 1
            }
            if end == rows.count {
                if first == 0 { return rows.materialized } // One tie group has the same order in either direction.
                output.reserveCapacity(rows.count)
            }
            // Equal-key rows already use ascending canonical coordinates even
            // in descending order. Preserve their internal order byte-for-byte.
            output.append(contentsOf: rows[first..<end])
            end = first
        }
        return output
    }

    /// Carry the next group's key across each boundary so every metadata row
    /// is decoded once. Adjacent pair comparison otherwise reads each row twice,
    /// which costs more than a fresh numeric sort on dense mapped results.
    private func reversingNumeric<Key: RecordSortKey>(snapshot: PagedFileIndexSnapshot,
        cancellation: CancellationToken, key: Key.Type) throws -> [UInt64] {
        guard !rows.isEmpty else { return rows.materialized }
        func value(at index: Int) -> Key {
            let address = rows[index]
            return snapshot.pages[Int(address >> 32)].entries.sortKey(at: Int(address & 0xffffffff), as: key)
        }
        var nextKey = value(at: rows.count - 1), end = rows.count, visited = 0
        var output: [UInt64] = []
        while end > 0 {
            if cancellation.isCancelled { throw SearchError.cancelled }
            let currentKey = nextKey
            var first = end - 1
            while first > 0 {
                visited += 1
                if visited & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                let previousKey = value(at: first - 1)
                if previousKey != currentKey { nextKey = previousKey; break }
                first -= 1
            }
            if end == rows.count {
                if first == 0 { return rows.materialized }
                output.reserveCapacity(rows.count)
            }
            output.append(contentsOf: rows[first..<end]); end = first
        }
        return output
    }

    private static func equalSortKey(_ lhs: UInt64, _ rhs: UInt64,
                                     snapshot: PagedFileIndexSnapshot, sort: BrowseSort) -> Bool {
        switch sort {
        case .name, .path: return compare(lhs, rhs, snapshot: snapshot, sort: sort) == 0
        case .size, .modified:
            let left = snapshot.pages[Int(lhs >> 32)].entries.metadata(at: Int(lhs & 0xffffffff))
            let right = snapshot.pages[Int(rhs >> 32)].entries.metadata(at: Int(rhs & 0xffffffff))
            if sort == .size {
                return (left.isDirectory ? 0 : left.size) == (right.isDirectory ? 0 : right.size)
            }
            return left.modificationSeconds == right.modificationSeconds &&
                left.modificationNanoseconds == right.modificationNanoseconds
        }
    }

    private struct Layout: Hashable {
        let names: ObjectIdentifier
        let parents: ObjectIdentifier
        init(_ page: FilePage) { names = ObjectIdentifier(page.search); parents = page.paths.parentLayoutIdentity }
    }

    private func refining(snapshot: PagedFileIndexSnapshot, pattern: FilenamePattern, sort: BrowseSort,
                          ascending: Bool, cancellation: CancellationToken) throws -> ([UInt64], Reuse)? {
        guard sort == self.sort, ascending == self.ascending, pattern.isRefinement(of: self.pattern) else { return nil }
        let samePattern = pattern == self.pattern || pattern.matchesEveryName && self.pattern.matchesEveryName
        if snapshot !== self.snapshot, samePattern, snapshot.sharesLogicalRows(with: self.snapshot) {
            // Compaction changes physical pages, not canonical row positions or
            // any sort keys. Preserve the complete sorted result, translating
            // only its eight-byte coordinates into the new immutable layout.
            if snapshot.search.starts == self.snapshot.search.starts { return (rows.materialized, .repacked) }
            var translated: [UInt64] = []; translated.reserveCapacity(rows.count)
            let starts = snapshot.search.starts
            for (index, address) in rows.enumerated() {
                if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                let global = self.snapshot.search.starts[Int(address >> 32)] + Int(address & 0xffffffff)
                var low = 0, high = starts.count
                while low < high {
                    let middle = (low + high) / 2
                    if starts[middle] <= global { low = middle + 1 } else { high = middle }
                }
                let page = low - 1
                translated.append(UInt64(page) << 32 | UInt64(global - starts[page]))
            }
            return (translated, .repacked)
        }
        var remap = Array(self.snapshot.pages.indices), changedPages: [Int] = []
        var sameCoordinates = true
        // Numeric keys may change even when names/paths are shared. Re-sort those
        // generations until a separate immutable metadata-column proof is available.
        if snapshot !== self.snapshot {
            guard sort == .name || sort == .path else { return nil }
            var layouts: [Layout: Int] = [:]
            layouts.reserveCapacity(snapshot.pages.count)
            for (index, page) in snapshot.pages.enumerated() {
                guard layouts.updateValue(index, forKey: Layout(page)) == nil else { return nil }
            }
            var kept = Set<Int>(), lastMapped = -1
            for (index, page) in self.snapshot.pages.enumerated() {
                let mapped = layouts[Layout(page)] ?? -1
                remap[index] = mapped
                if mapped >= 0 {
                    // Canonical path ties remain ordered only when unchanged page
                    // blocks retain their relative order in the new generation.
                    guard mapped > lastMapped else { return nil }
                    kept.insert(mapped); lastMapped = mapped
                }
                if mapped != index { sameCoordinates = false }
            }
            guard !kept.isEmpty else { return nil }
            changedPages = snapshot.pages.indices.filter { !kept.contains($0) }
            // Dense changes should use the contiguous, parallel full scan and sort.
            // A partial merge only pays when most immutable columns can be reused.
            let changedRows = changedPages.reduce(0) { $0 + snapshot.pages[$1].search.count }
            guard changedRows <= snapshot.count / 2 else { return nil }
            sameCoordinates = sameCoordinates && changedPages.isEmpty
        }
        if sameCoordinates, samePattern {
            // Array COW shares coordinates, while hits read the new snapshot's
            // metadata/identities. There is no retained chain of previous results.
            return (rows.materialized, .identical)
        }
        if sameCoordinates, !samePattern,
           try prefersFullScan(snapshot: snapshot, pattern: pattern, sort: sort, cancellation: cancellation) { return nil }
        var changed = changedPages.isEmpty ? [] : try Self.collectAndSort(snapshot: snapshot, pattern: pattern,
            sort: sort, ascending: ascending, cancellation: cancellation, pageIndices: changedPages)
        // One bit per old result avoids reserving a million-element array when a
        // refinement only keeps a few rows, without decoding names a second time.
        var included = [UInt64](repeating: 0, count: (rows.count + 63) / 64), count = 0
        for (index, address) in rows.enumerated() {
            if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            let page = remap[Int(address >> 32)], row = Int(address & 0xffffffff)
            guard page >= 0 else { continue }
            if samePattern || pattern.matches(snapshot: snapshot.pages[page].search, row: row) {
                included[index / 64] |= UInt64(1) << (index % 64); count += 1
            }
        }
        var output: [UInt64] = [], nextChanged = 0
        output.reserveCapacity(count + changed.count)
        for (wordIndex, value) in included.enumerated() {
            if wordIndex & 63 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            var word = value
            while word != 0 {
                let prior = rows[wordIndex * 64 + word.trailingZeroBitCount]
                let address = UInt64(remap[Int(prior >> 32)]) << 32 | (prior & 0xffffffff)
                while nextChanged < changed.count {
                    let compared = Self.compare(changed[nextChanged], address, snapshot: snapshot, sort: sort)
                    let precedes = compared == 0 ? changed[nextChanged] < address : ascending ? compared < 0 : compared > 0
                    if !precedes { break }
                    output.append(changed[nextChanged]); nextChanged += 1
                    if nextChanged & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                }
                output.append(address); word &= word - 1
            }
        }
        while nextChanged < changed.count {
            if nextChanged & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            output.append(changed[nextChanged]); nextChanged += 1
        }
        changed = []
        return (output, sameCoordinates ? .filtered : .merged)
    }

    /// A very selective query can be cheaper through the parallel SIMD scan and a
    /// tiny sort than through a large prior result. The sample chooses the algorithm
    /// only: neither path uses it to decide membership or truncate output.
    private func prefersFullScan(snapshot: PagedFileIndexSnapshot, pattern: FilenamePattern, sort: BrowseSort,
                                 cancellation: CancellationToken) throws -> Bool {
        guard rows.count >= 4096, rows.count >= snapshot.count / 8 else { return false }
        let samples = min(256, rows.count)
        var matched = 0
        for sample in 0..<samples {
            if sample & 63 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            let address = rows[sample * (rows.count - 1) / (samples - 1)]
            if pattern.matches(snapshot: snapshot.pages[Int(address >> 32)].search, row: Int(address & 0xffffffff)) { matched += 1 }
        }
        // Numeric sorting extracts cheap fixed-width keys, so it benefits from the
        // full scan at a larger match ratio than natural name/path comparisons.
        let factor = sort == .name || sort == .path ? 16 : 4
        return matched * factor <= samples
    }

    private static func collectAndSort(snapshot: PagedFileIndexSnapshot, pattern: FilenamePattern, sort: BrowseSort,
                                       ascending: Bool, cancellation: CancellationToken,
                                       pageIndices: [Int]? = nil, ordered: Bool = true,
                                       matches supplied: SegmentedResultHandle? = nil) throws -> [UInt64] {
        let indices = pageIndices ?? Array(snapshot.pages.indices)
        let search = pageIndices == nil ? snapshot.search : SegmentedIndexSnapshot(segments: indices.map { snapshot.pages[$0].search }, token: snapshot.manifest.token)
        let matches = try supplied ?? SegmentedSearchEngine().search(pattern, snapshot: search, cancellation: cancellation)
        let cursor = matches.makeCursor()
        var addresses: [UInt64] = [], page = 0
        addresses.reserveCapacity(matches.totalCount)
        while true {
            let batch = cursor.next(limit: 4096)
            if batch.isEmpty { break }
            if cancellation.isCancelled { throw SearchError.cancelled }
            for id in batch {
                let global = Int(id - 1)
                while page + 1 < indices.count && search.starts[page + 1] <= global { page += 1 }
                let row = global - search.starts[page], originalPage = indices[page]
                addresses.append(UInt64(originalPage) << 32 | UInt64(row))
            }
        }
        guard ordered else { return addresses }
        // Extract numeric keys once instead of chasing shared record pages for
        // every comparison. These arrays are temporary, never retained by results.
        if sort == .size {
            try sortNumeric(&addresses, snapshot: snapshot, ascending: ascending, cancellation: cancellation, key: SizeSortKey.self)
        } else if sort == .modified {
            try sortNumeric(&addresses, snapshot: snapshot, ascending: ascending, cancellation: cancellation, key: ModificationKey.self)
        } else if sort == .name {
            try sortNames(&addresses, snapshot: snapshot, ascending: ascending, cancellation: cancellation)
        } else if let base = snapshot.canonicalBaseForPathSort {
            try sortBasePaths(&addresses, base: base, ascending: ascending, cancellation: cancellation)
        } else if try sortMixedBasePaths(&addresses, snapshot: snapshot, ascending: ascending, cancellation: cancellation) {
            // Parent ranks cover mapped ranges and bounded overlay pages.
        } else {
            // Verified base parents use integer ranks; overlay parents compare
            // exact bytes without changing natural-name or canonical path ties.
            try sortAddresses(&addresses, ascending: ascending, cancellation: cancellation) { lhs, rhs in
                let lr = Int(lhs & 0xffffffff), rr = Int(rhs & 0xffffffff)
                let left = snapshot.pages[Int(lhs >> 32)], right = snapshot.pages[Int(rhs >> 32)]
                let parentOrder = left.paths.compareParent(at: lr, to: right.paths, row: rr)
                return parentOrder == 0 ? left.search.compareName(at: lr, to: right.search, row: rr) : parentOrder
            }
        }
        return addresses
    }

    private static func compare(_ lhs: UInt64, _ rhs: UInt64, snapshot: PagedFileIndexSnapshot, sort: BrowseSort) -> Int {
        let left = snapshot.pages[Int(lhs >> 32)], right = snapshot.pages[Int(rhs >> 32)]
        let lr = Int(lhs & 0xffffffff), rr = Int(rhs & 0xffffffff)
        if sort == .path {
            let parents = left.paths.compareParent(at: lr, to: right.paths, row: rr)
            if parents != 0 { return parents }
        }
        return left.search.compareName(at: lr, to: right.search, row: rr)
    }

    func hits(offset: Int, count: Int) throws -> [LiveHit] {
        guard offset >= 0, offset <= rows.count, (1...512).contains(count) else { throw SearchError.invalidRequest("Invalid result page") }
        return rows[offset..<min(rows.count, offset + count)].map { address in
            let page = Int(address >> 32), row = Int(address & 0xffffffff)
            let path = snapshot.pages[page].paths[row], metadata = snapshot.pages[page].entries.metadata(at: row)
            return LiveHit(rank: 0, path: path, identity: snapshot.identity(page: page, row: row), parentIdentity: snapshot.parentIdentity(page: page, row: row),
                           size: metadata.size, modificationSeconds: metadata.modificationSeconds, isDirectory: metadata.isDirectory)
        }
    }
}

/// Select the comparison outside the hot loop; preserve canonical path ties.
private func sortAddresses(_ addresses: inout [UInt64], ascending: Bool, cancellation: CancellationToken,
    order: (UInt64, UInt64) -> Int) throws {
    var comparisons = 0
    try addresses.sort { lhs, rhs in
        comparisons += 1
        if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let compared = order(lhs, rhs)
        return compared == 0 ? lhs < rhs : ascending ? compared < 0 : compared > 0
    }
}

/// Reuse the existing hit buffer for a name prefix and packed page/row address.
/// Real pages have at most 4096 rows; oversized custom layouts retain the general
/// comparator. No permanent cache, on-disk column or per-hit side array is added.
private func sortNames(_ addresses: inout [UInt64], snapshot: PagedFileIndexSnapshot,
                       ascending: Bool, cancellation: CancellationToken) throws {
    let rowBits = 12, rowMask: UInt64 = 4095
    guard addresses.count >= 4096, snapshot.pages.count <= 1 << (32 - rowBits),
          snapshot.pages.allSatisfy({ $0.search.count <= 1 << rowBits }) else {
        try sortAddresses(&addresses, ascending: ascending, cancellation: cancellation) { lhs, rhs in
            let left = snapshot.pages[Int(lhs >> 32)], right = snapshot.pages[Int(rhs >> 32)]
            return left.search.compareName(at: Int(lhs & 0xffffffff), to: right.search, row: Int(rhs & 0xffffffff))
        }
        return
    }
    let first = addresses[0]
    var plan = try NaturalNameSortPlan(first: snapshot.pages[Int(first >> 32)].search, row: Int(first & 0xffffffff))
    try addresses.withUnsafeBufferPointer { coordinates in
        var start = 0
        while start < coordinates.count {
            let page = Int(coordinates[start] >> 32)
            var end = start + 1
            while end < coordinates.count && Int(coordinates[end] >> 32) == page { end += 1 }
            try plan.observe(snapshot.pages[page].search, coordinates: UnsafeBufferPointer(rebasing: coordinates[start..<end]),
                page: UInt32(page), cancellation: cancellation)
            start = end
        }
    }
    try addresses.withUnsafeMutableBufferPointer { coordinates in
        var start = 0
        while start < coordinates.count {
            let page = Int(coordinates[start] >> 32)
            var end = start + 1
            while end < coordinates.count && Int(coordinates[end] >> 32) == page { end += 1 }
            try plan.pack(snapshot.pages[page].search, coordinates: UnsafeMutableBufferPointer(rebasing: coordinates[start..<end]),
                page: UInt32(page), cancellation: cancellation)
            start = end
        }
    }
    if let base = snapshot.canonicalBaseForPathSort {
        // This provenance check proves packed page*4096+row equals the row in
        // the retained base's flat names, including owned initial scan columns.
        if plan.usesNumericRange {
            try NaturalNameSortPlan.sortPackedCoordinates(&addresses, snapshot: base.search,
                ascending: ascending, cancellation: cancellation)
        } else {
            try NaturalNameSortPlan.sortRefiningPackedCoordinates(&addresses, snapshot: base.search,
                ascending: ascending, cancellation: cancellation)
        }
    } else {
        var comparisons = 0
        try addresses.sort { left, right in
            comparisons += 1
            if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            let a = left >> 32, b = right >> 32
            if a != b { return ascending ? a < b : a > b }
            let l = left & 0xffffffff, r = right & 0xffffffff
            let order = snapshot.pages[Int(l >> rowBits)].search.compareName(at: Int(l & rowMask),
                to: snapshot.pages[Int(r >> rowBits)].search, row: Int(r & rowMask))
            return order == 0 ? l < r : ascending ? order < 0 : order > 0
        }
    }
    for index in addresses.indices {
        if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let address = addresses[index] & 0xffffffff
        addresses[index] = ((address >> rowBits) << 32) | (address & rowMask)
    }
}

/// Reuse the eight bytes already allocated per hit: high word is the verified
/// parent path rank, low word the canonical base row. No N-element key sidecar.
/// On cancellation this local unpublished buffer is discarded by the caller.
private func sortBasePaths(_ addresses: inout [UInt64], base: BasePathColumns, ascending: Bool,
                           cancellation: CancellationToken) throws {
    let pageSize = PagedFileIndexSnapshot.pageSize, names = base.search
    try base.parents.withUnsafeBufferPointer { parents in
        for index in addresses.indices {
            if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            let address = addresses[index], row = Int(address >> 32) * pageSize + Int(address & 0xffffffff)
            let parent = parents[row], rank = parent == .max ? 0 : parent + 1
            addresses[index] = UInt64(rank) << 32 | UInt64(row)
        }
    }
    var comparisons = 0
    try addresses.sort { left, right in
        comparisons += 1
        if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let a = left >> 32, b = right >> 32
        if a != b { return ascending ? a < b : a > b }
        let lr = Int(left & 0xffffffff), rr = Int(right & 0xffffffff)
        let order = names.compareName(at: lr, to: names, row: rr)
        return order == 0 ? lr < rr : ascending ? order < 0 : order > 0
    }
    for index in addresses.indices {
        if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let row = Int(addresses[index] & 0xffffffff)
        addresses[index] = UInt64(row / pageSize) << 32 | UInt64(row % pageSize)
    }
}

/// Overlay pages invalidate the contiguous-base shortcut, but most parent paths
/// still have exact ranks in that base. Pack the rank into the hit buffer itself.
/// Only different overlay parents within one base gap need full comparisons.
private func sortMixedBasePaths(_ addresses: inout [UInt64], snapshot: PagedFileIndexSnapshot,
                                ascending: Bool, cancellation: CancellationToken) throws -> Bool {
    let rowBits = 12, rowMask: UInt64 = 4095
    guard addresses.count >= 4096, snapshot.pages.count <= 1 << (32 - rowBits),
          let base = snapshot.pages.lazy.compactMap({ $0.paths.parentRankBase }).first,
          base.count < Int(UInt32.max / 2) else { return false }
    // Establish all preconditions before rewriting any address. Foreign mapped
    // generations, out-of-scope custom pages and oversized pages use the exact
    // general comparator; they must never mix unrelated integer rankings.
    for (index, page) in snapshot.pages.enumerated() {
        if index & 63 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        guard page.search.count <= 1 << rowBits, page.paths.canRankParents(relativeTo: base) else { return false }
    }
    var start = 0
    while start < addresses.count {
        let page = Int(addresses[start] >> 32)
        var end = start
        while end < addresses.count, Int(addresses[end] >> 32) == page { end += 1 }
        let ranks = try snapshot.pages[page].paths.parentSortRanks(relativeTo: base,
            matching: addresses[start..<end], cancellation: cancellation)
        for index in start..<end {
            if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            let row = Int(addresses[index] & 0xffffffff)
            addresses[index] = UInt64(ranks.rank(at: row)) << 32 | UInt64(page << rowBits | row)
        }
        start = end
    }
    var comparisons = 0
    try addresses.sort { left, right in
        comparisons += 1
        if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let a = left >> 32, b = right >> 32
        if a != b { return ascending ? a < b : a > b }
        let l = left & 0xffffffff, r = right & 0xffffffff
        let lp = snapshot.pages[Int(l >> rowBits)], rp = snapshot.pages[Int(r >> rowBits)]
        let lr = Int(l & rowMask), rr = Int(r & rowMask)
        if a & 1 != 0 {
            let parents = lp.paths.compareParent(at: lr, to: rp.paths, row: rr)
            if parents != 0 { return ascending ? parents < 0 : parents > 0 }
        }
        let order = lp.search.compareName(at: lr, to: rp.search, row: rr)
        return order == 0 ? l < r : ascending ? order < 0 : order > 0
    }
    for index in addresses.indices {
        if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        let address = addresses[index] & 0xffffffff
        addresses[index] = (address >> rowBits) << 32 | (address & rowMask)
    }
    return true
}

private struct NumericSortRow<Key: Comparable> {
    let address: UInt64
    let key: Key
}

private func sortNumeric<Key: RecordSortKey>(_ addresses: inout [UInt64], snapshot: PagedFileIndexSnapshot, ascending: Bool,
    cancellation: CancellationToken, key: Key.Type) throws {
    var keys: [NumericSortRow<Key>] = []
    keys.reserveCapacity(addresses.count)
    var start = 0
    while start < addresses.count {
        let page = Int(addresses[start] >> 32)
        var end = start + 1
        while end < addresses.count, Int(addresses[end] >> 32) == page { end += 1 }
        try snapshot.pages[page].entries.forEachSortKey(addresses[start..<end], as: key) { address, value in
            if keys.count & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            keys.append(NumericSortRow(address: address, key: value))
        }
        start = end
    }
    // Do not keep the input buffer through the sort's scratch allocation.
    addresses = []
    var comparisons = 0
    try keys.sort { a, b in
        comparisons += 1
        if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        return a.key == b.key ? a.address < b.address : ascending ? a.key < b.key : b.key < a.key
    }
    addresses.reserveCapacity(keys.count)
    for (row, value) in keys.enumerated() {
        if row & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
        addresses.append(value.address)
    }
}

/// At most two active window sessions. New input cancels the same client's prior job;
/// abandoned sessions expire, so old immutable generations cannot accumulate indefinitely.
final class BrowseSessions {
    private final class Job {
        let id = UUID()
        let cancellation: CancellationToken
        var touched = monotonicMilliseconds()
        var result: BrowseResult?
        var error: String?
        init() throws { cancellation = try CancellationToken() }
    }
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "anyfile.browse", qos: .userInitiated)
    private let sortCache = BrowseSortCache() // Accessed only on worker.
    private var jobs: [UUID: Job] = [:]
    private var timer: DispatchSourceTimer?

    init() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in self?.expire() }
        timer.resume(); self.timer = timer
    }
    deinit { timer?.cancel(); for job in jobs.values { job.cancellation.cancel() } }
    private func expire() {
        lock.lock(); defer { lock.unlock() }
        for (client, job) in jobs where monotonicMilliseconds() - job.touched > 120_000 {
            job.cancellation.cancel(); jobs.removeValue(forKey: client)
        }
        worker.async { [weak self] in self?.sortCache.expire(before: monotonicMilliseconds() - 120_000) }
    }
    func touch(_ client: UUID?) {
        guard let client else { return }
        lock.lock(); defer { lock.unlock() }; jobs[client]?.touched = monotonicMilliseconds()
    }
    func cancel(_ client: UUID) {
        lock.lock(); defer { lock.unlock() }
        jobs.removeValue(forKey: client)?.cancellation.cancel()
        if jobs.isEmpty {
            worker.async { [weak self] in
                guard let self else { return }
                self.lock.lock(); let empty = self.jobs.isEmpty; self.lock.unlock()
                if empty { self.sortCache.clear() }
            }
        }
    }
    func begin(_ request: LiveRequest, resident: ResidentIndex) throws -> LiveResponse {
        let ordered = request.sort != "index"
        guard let client = request.client, let query = request.query,
              let sort = BrowseSort(rawValue: ordered ? request.sort ?? "name" : "name") else { throw SearchError.invalidRequest("Invalid browse request") }
        let job = try Job()
        lock.lock()
        // Capture before removing a same-client job. Only the submitted work owns
        // this predecessor. The worker separately owns at most one bounded
        // covered order, invalidated on generation/key changes or idle expiry.
        let previous = request.resultID.flatMap { id in jobs.values.first(where: { $0.id == id })?.result }
        jobs.removeValue(forKey: client)?.cancellation.cancel()
        if jobs.count >= 2, let oldest = jobs.min(by: { $0.value.touched < $1.value.touched }) {
            jobs.removeValue(forKey: oldest.key)?.cancellation.cancel()
        }
        jobs[client] = job
        lock.unlock()
        worker.async { [weak self, weak job] in
            guard let self, let job, !job.cancellation.isCancelled else { return }
            do {
                let (snapshot, status) = try resident.view()
                if request.strict && (snapshot.manifest.coverage.isPartial || status.lastError != nil || status.restoringIdentities == true || status.reconciling == true || status.replayingHistory == true) {
                    throw SearchError.invalidRequest("Resident index is recovering, reconciling, has partial coverage or failed updates")
                }
                let result = try BrowseResult(snapshot: snapshot, status: status, query: query, sort: sort,
                    ascending: request.ascending ?? true, selection: request.selection, cancellation: job.cancellation,
                    previous: previous, ordered: ordered, sortCache: self.sortCache)
                self.lock.lock()
                if self.jobs[client] === job { job.result = result }
                self.lock.unlock()
            } catch {
                self.lock.lock()
                if self.jobs[client] === job { job.error = String(describing: error) }
                self.lock.unlock()
            }
        }
        return LiveResponse(resultID: job.id, resultState: "building")
    }
    func page(_ request: LiveRequest) throws -> LiveResponse {
        guard let client = request.client, let id = request.resultID,
              let offset = request.offset, let size = request.pageSize,
              offset >= 0, (1...512).contains(size) else { throw SearchError.invalidRequest("Invalid page request") }
        lock.lock()
        guard let job = jobs[client], job.id == id else {
            lock.unlock(); return LiveResponse(resultID: id, resultState: "expired")
        }
        job.touched = monotonicMilliseconds()
        let result = job.result, error = job.error
        lock.unlock()
        if let error { return LiveResponse(error: error, resultID: id, resultState: "failed") }
        guard let result else { return LiveResponse(resultID: id, resultState: "building") }
        return LiveResponse(status: result.status, total: result.rows.count, hits: try result.hits(offset: offset, count: size),
            resultID: id, resultState: "ready", offset: offset, elapsedMs: result.elapsedMs, selectedRow: result.selectedRow)
    }
}
