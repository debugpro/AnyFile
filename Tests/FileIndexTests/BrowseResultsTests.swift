import XCTest
import SearchCore
@testable import FileIndex

final class BrowseResultsTests: XCTestCase {
    func testUnsortedResultsKeepIndexOrderUntilAnExplicitSort() throws {
        let snapshot = try fixture()
        for query in ["", "张三-1", "*张三-1?.txt", "missing"] {
            let expected = (0..<snapshot.count).filter { row in
                let name = snapshot.pages[row / 4096].search.name(at: row % 4096)
                if query.isEmpty { return true }
                if query == "*张三-1?.txt" {
                    return name.hasPrefix("张三-1") && name.hasSuffix(".txt") && name.count == "张三-10.txt".count
                }
                return name.contains(query)
            }.map { snapshot.path(at: $0) }
            let prior = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                ascending: false, selection: nil, cancellation: CancellationToken())
            let unsorted = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                ascending: true, selection: nil, cancellation: CancellationToken(), previous: prior, ordered: false)
            var paths: [String] = []
            for offset in stride(from: 0, to: unsorted.rows.count, by: 512) {
                paths += try unsorted.hits(offset: offset, count: 512).map(\.path)
            }
            XCTAssertEqual(paths, expected)
            XCTAssertEqual(unsorted.reuse, .none)
            let sorted = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                ascending: true, selection: nil, cancellation: CancellationToken(), previous: unsorted)
            let independent = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                ascending: true, selection: nil, cancellation: CancellationToken())
            XCTAssertEqual(sorted.rows, independent.rows)
            XCTAssertEqual(sorted.reuse, .none, "An index-order predecessor is not a sorted result")
            if query.isEmpty { XCTAssertGreaterThan(paths.count, 500); XCTAssertNotEqual(sorted.rows, unsorted.rows) }
        }
    }

    private func fixture(_ count: Int = 5205) throws -> PagedFileIndexSnapshot {
        var builder = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = []
        for i in 0..<count {
            try builder.append(name: i < 2 ? "folder\(i)" : "张三-\(i).txt", kind: i < 2 ? 1 : 3)
            parents.append(i < 2 ? .max : UInt32(i % 2))
            metadata.append(EntryMetadata(device: 1, inode: UInt64(i + 1), size: UInt64((count - i) % 47),
                modificationSeconds: Int64(i % 17), modificationNanoseconds: UInt32(i % 5), mode: i < 2 ? 0o040755 : 0o100644))
        }
        let source = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: metadata)
        let scan = try CanonicalScan(source).scanned
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: source.root, startedAt: Date(), completedAt: Date(),
            entryCount: count, coverage: source.coverage, segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        return try PagedFileIndexSnapshot.initial(manifest: manifest, tree: IncrementalTree(scan, storage: "/not-index"))
    }

    func testEveryResultAcrossPagesAndEverySortDirection() throws {
        let snapshot = try fixture()
        let flat = try snapshot.materialized()
        for sort in BrowseSort.allCases {
            for ascending in [true, false] {
                let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "*张三*.txt", sort: sort,
                    ascending: ascending, selection: nil, cancellation: CancellationToken())
                let expected = (0..<flat.search.count).filter { flat.search.name(at: $0).contains("张三") }.sorted { a, b in
                    let order: Int
                    switch sort {
                    case .name:
                        order = (flat.search.name(at: a) as NSString).compare(flat.search.name(at: b), options: [.caseInsensitive, .numeric]).rawValue
                    case .path:
                        let pa = (flat.path(at: a) as NSString).deletingLastPathComponent, pb = (flat.path(at: b) as NSString).deletingLastPathComponent
                        order = pa == pb ? (flat.search.name(at: a) as NSString).compare(flat.search.name(at: b), options: .numeric).rawValue : pa < pb ? -1 : 1
                    case .size: order = flat.metadata[a].size == flat.metadata[b].size ? 0 : flat.metadata[a].size < flat.metadata[b].size ? -1 : 1
                    case .modified:
                        let ma = flat.metadata[a], mb = flat.metadata[b]
                        let ta = ma.modificationSeconds * 1_000_000_000 + Int64(ma.modificationNanoseconds)
                        let tb = mb.modificationSeconds * 1_000_000_000 + Int64(mb.modificationNanoseconds)
                        order = ta == tb ? 0 : ta < tb ? -1 : 1
                    }
                    return order == 0 ? a < b : ascending ? order < 0 : order > 0
                }
                var actual: [LiveHit] = []
                for offset in stride(from: 0, to: result.rows.count, by: 127) { actual += try result.hits(offset: offset, count: 127) }
                XCTAssertEqual(actual.map(\.path), expected.map { flat.path(at: $0) }, "\(sort) / \(ascending)")
                XCTAssertEqual(actual.count, 5203)
                XCTAssertEqual(Set(actual.compactMap(\.identity)).count, 5203)
                for (hit, row) in zip(actual, expected) { XCTAssertEqual(hit.size, flat.metadata[row].size) }
                XCTAssertEqual(try result.hits(offset: result.rows.count, count: 256).count, 0)
                XCTAssertThrowsError(try result.hits(offset: -1, count: 10))
                XCTAssertThrowsError(try result.hits(offset: result.rows.count + 1, count: 10))
                XCTAssertThrowsError(try result.hits(offset: 0, count: 513))
            }
        }
    }

    func testCancellationEmptyResultsAndStableSelectionPosition() throws {
        let snapshot = try fixture(1500)
        let selected = snapshot.identity(at: 1200)
        let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: .size,
            ascending: false, selection: selected, cancellation: CancellationToken())
        let row = try XCTUnwrap(result.selectedRow)
        XCTAssertEqual(try result.hits(offset: row, count: 1)[0].identity, selected)
        let cancellation = try CancellationToken(); cancellation.cancel()
        for sort in BrowseSort.allCases {
            let empty = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "*missing*.xyz", sort: sort,
                ascending: true, selection: selected, cancellation: CancellationToken())
            XCTAssertEqual(empty.rows.count, 0); XCTAssertNil(empty.selectedRow)
            XCTAssertThrowsError(try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "*", sort: sort,
                ascending: true, selection: nil, cancellation: cancellation))
        }
    }

    func testNumericSortFullWidthKeysDirectoryZeroAndStableTies() throws {
        let names = ["a", "b", "c", "d", "e", "f", "g"]
        let sizes: [UInt64] = [.max, 0, .max, 1, 1, .max - 1, 0]
        let seconds: [Int64] = [.min, 0, 0, .max, 0, -1, .max]
        let nanos: [UInt32] = [999_999_999, 0, 0, 0, 1, 999_999_999, 999_999_999]
        var pages: [FilePage] = []
        for start in stride(from: 0, to: names.count, by: 2) {
            let range = start..<min(names.count, start + 2)
            var builder = SnapshotBuilder()
            for row in range { try builder.append(name: names[row], kind: row == 2 ? 1 : 3) }
            let records = range.map { row in TreeEntry(kind: row == 2 ? 1 : 3,
                metadata: EntryMetadata(device: 1, inode: UInt64(row + 1), size: sizes[row],
                    modificationSeconds: seconds[row], modificationNanoseconds: nanos[row], mode: row == 2 ? 0o040755 : 0o100644)) }
            pages.append(FilePage(paths: range.map { "/fixture/" + names[$0] }, entries: records, search: builder.finish()))
        }
        let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: "/fixture", startedAt: Date(), completedAt: Date(),
            entryCount: names.count, coverage: ScanCoverage(), segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: names.count, rebuiltSearchRows: names.count))
        let expected: [(BrowseSort, Bool, [String])] = [
            (.size, true, ["b", "c", "g", "d", "e", "f", "a"]),
            (.size, false, ["a", "f", "d", "e", "b", "c", "g"]),
            (.modified, true, ["a", "f", "b", "c", "e", "d", "g"]),
            (.modified, false, ["g", "d", "e", "b", "c", "f", "a"])]
        for (sort, ascending, order) in expected {
            let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: sort,
                ascending: ascending, selection: nil, cancellation: CancellationToken())
            XCTAssertEqual(try result.hits(offset: 0, count: 20).map(\.path), order.map { "/fixture/" + $0 })
        }
    }

    func testLocationSortUsesExactParentBytesAcrossPagesAndSparseMatches() throws {
        let prefix = "/fixture/" + String(repeating: "shared-prefix-", count: 20)
        let parents = ["/", "/fixture", prefix, prefix + "x", prefix + "/nested", "/fixture/é", "/fixture/e\u{301}", "/fixture/\u{301}folder"]
        var files: [(parent: String, name: String, path: String)] = []
        for parent in parents {
            for number in 1...31 {
                for name in ["item\(number).txt", "ITEM00\(number).txt"] {
                    files.append((parent, name, (parent == "/" ? "" : parent) + "/" + name))
                }
            }
        }
        files.append(("/fixture", "\u{301}unique.txt", "/fixture/\u{301}unique.txt"))
        files.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var pages: [FilePage] = []
        for start in stride(from: 0, to: files.count, by: 127) {
            let rows = files[start..<min(files.count, start + 127)]
            var builder = SnapshotBuilder()
            for row in rows { try builder.append(name: row.name, kind: 3) }
            pages.append(FilePage(paths: rows.map(\.path), entries: rows.map { _ in TreeEntry(kind: 3,
                metadata: EntryMetadata(device: 1, inode: 1, size: 1, modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644)) }, search: builder.finish()))
        }
        let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: "/", startedAt: Date(), completedAt: Date(),
            entryCount: files.count, coverage: ScanCoverage(), segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: files.count, rebuiltSearchRows: files.count))
        for query in ["", "item1", "unique", "no-matches"] {
            for ascending in [true, false] {
                let expected = files.filter { query.isEmpty || $0.name.lowercased().contains(query) }.sorted { a, b in
                    let order: Int
                    if a.parent.utf8.elementsEqual(b.parent.utf8) {
                        order = (a.name as NSString).compare(b.name, options: [.caseInsensitive, .numeric]).rawValue
                    } else { order = a.parent.utf8.lexicographicallyPrecedes(b.parent.utf8) ? -1 : 1 }
                    return order == 0 ? a.path.utf8.lexicographicallyPrecedes(b.path.utf8) : ascending ? order < 0 : order > 0
                }
                let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .path,
                    ascending: ascending, selection: nil, cancellation: CancellationToken())
                var actual: [String] = []
                for offset in stride(from: 0, to: result.rows.count, by: 127) {
                    actual += try result.hits(offset: offset, count: 127).map(\.path)
                }
                XCTAssertEqual(actual.map { Array($0.utf8) }, expected.map { Array($0.path.utf8) }, "\(query) / \(ascending)")
            }
        }
    }
}
