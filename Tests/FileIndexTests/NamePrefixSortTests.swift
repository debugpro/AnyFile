import XCTest
import SearchCore
@testable import FileIndex

final class NamePrefixSortTests: XCTestCase {
    func testCanonicalBorrowedNamesPreserveNumericUnicodeAndPathTies() throws {
        let stems = ["file-", "FILE-", "张三", "é", "e\u{301}", "😀", "", "IMG_202612061200"]
        let numbers = ["0", "00", "1", "01", "2", "10", "18446744073709551615",
            "18446744073709551616", String(repeating: "9", count: 100), String(repeating: "0", count: 120) + "2"]
        var builder = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = []
        for row in 0..<16385 {
            let directory = row == 0 || row % 2 == 1
            let file = row / 2
            let name = row == 0 ? "root" : directory ? "parent-\(row)" :
                stems[(file * 7) % stems.count] + numbers[(file * 3) % numbers.count] + (file % 2 == 0 ? ".txt" : "a")
            try builder.append(name: name, kind: directory ? 1 : 3)
            parents.append(row == 0 ? .max : directory ? 0 : UInt32(row - 1))
            metadata.append(EntryMetadata(device: 1, inode: UInt64(row + 1), size: 0,
                modificationSeconds: 0, modificationNanoseconds: 0, mode: directory ? 0o040755 : 0o100644))
        }
        let source = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: metadata)
        let canonical = try CanonicalScan(source), scan = canonical.scanned
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: scan.root,
            startedAt: Date(), completedAt: Date(), entryCount: scan.search.count, coverage: scan.coverage,
            segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        let pages = try canonical.pages()
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                rebuiltRows: scan.search.count, rebuiltSearchRows: scan.search.count))
        XCTAssertNotNil(snapshot.canonicalBaseForPathSort)
        for query in ["*", "*.txt", "*1844674407370955161*", "missing"] {
            let pattern = FilenamePattern(query)
            var matches: [UInt64] = []
            for (page, value) in snapshot.pages.enumerated() {
                for row in 0..<value.search.count where pattern.matches(snapshot: value.search, row: row) {
                    matches.append(UInt64(page) << 32 | UInt64(row))
                }
            }
            for ascending in [true, false] {
                let expected = matches.sorted { a, b in
                    let value = snapshot.pages[Int(a >> 32)].search.compareName(at: Int(a & 0xffffffff),
                        to: snapshot.pages[Int(b >> 32)].search, row: Int(b & 0xffffffff))
                    return value == 0 ? a < b : ascending ? value < 0 : value > 0
                }
                let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query,
                    sort: .name, ascending: ascending, selection: nil, cancellation: CancellationToken())
                XCTAssertEqual(Array(result.rows), expected)
            }
        }
    }
    func testAdaptiveNumericRangeAndMixedBranchesMatchFullScalarSort() throws {
        let values = ["0", "00", "1", "01", "2", "9", "10", "4294967295", "4294967296",
            "18446744073709551615", "18446744073709551616", String(repeating: "9", count: 90)]
        for kind in 0..<4 {
            let names = (0..<6144).map { row -> String in
                let value = values[(row * 7) % values.count]
                if kind == 0 { return "file-" + value + (row % 2 == 0 ? ".txt" : "a.txt") }
                if kind == 1 { return "IMG_20261206" + String(format: "%06d", (row * 37) % 10000) + ".jpg" }
                if kind == 2 { return "file-" + (row % 3 == 0 ? "" : value) }
                return (row % 2 == 0 ? "张三" : "e\u{301}") + value
            }
            for pageSize in [127, 4096, 20000] {
                var pages: [FilePage] = []
                for start in stride(from: 0, to: names.count, by: pageSize) {
                    let end = min(start + pageSize, names.count), rows = names[start..<end]
                    var builder = SnapshotBuilder()
                    for name in rows { try builder.append(name: name, kind: 3) }
                    let entry = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 1, size: 1,
                        modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644))
                    let paths = (start..<end).map { "/fixture/parent-" + String(format: "%06d", $0) + "/" + names[$0] }
                    pages.append(FilePage(paths: paths, entries: rows.map { _ in entry }, search: builder.finish()))
                }
                let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: "/fixture",
                    startedAt: Date(), completedAt: Date(), entryCount: names.count, coverage: ScanCoverage(),
                    segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
                let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
                    memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: names.count, rebuiltSearchRows: names.count))
                let addresses = pages.enumerated().flatMap { page, value in (0..<value.search.count).map { UInt64(page) << 32 | UInt64($0) } }
                for ascending in [true, false] {
                    let expected = addresses.sorted { a, b in
                        let value = pages[Int(a >> 32)].search.compareName(at: Int(a & 0xffffffff),
                            to: pages[Int(b >> 32)].search, row: Int(b & 0xffffffff))
                        return value == 0 ? a < b : ascending ? value < 0 : value > 0
                    }
                    let actual = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: .name,
                        ascending: ascending, selection: nil, cancellation: CancellationToken())
                    XCTAssertEqual(Array(actual.rows), expected, "kind \(kind), pageSize \(pageSize)")
                }
            }
        }
    }
    func testPackedPrefixMatchesGeneralComparatorAcrossLayoutsAndDirections() throws {
        let stems = ["a", "ab", "abc", "abcd", "abcde", "FILE", "file", "é", "e\u{301}", "张三", "😀", "-", ":"]
        let tails = ["1", "01", "0001", "2", "10", "0", "000", "9z", "10a",
            "9999999999999999999999999999", "10000000000000000000000000000"]
        var files: [(path: String, name: String)] = []
        for parent in 0..<64 {
            for stem in stems { for tail in tails {
                let name = stem + tail + ".txt"
                files.append(("/fixture/\(parent)/" + name, name))
            } }
        }
        files.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        // Normal pages, uneven small pages and an oversized fallback page.
        for pageSize in [4096, 127, 20000] {
            var pages: [FilePage] = []
            for start in stride(from: 0, to: files.count, by: pageSize) {
                let rows = files[start..<min(files.count, start + pageSize)]
                var builder = SnapshotBuilder()
                for row in rows { try builder.append(name: row.name, kind: 3) }
                let entry = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 1, size: 1,
                    modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644))
                pages.append(FilePage(paths: rows.map(\.path), entries: rows.map { _ in entry }, search: builder.finish()))
            }
            let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: "/fixture",
                startedAt: Date(), completedAt: Date(), entryCount: files.count, coverage: ScanCoverage(),
                segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
            let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
                memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                    rebuiltRows: files.count, rebuiltSearchRows: files.count))
            XCTAssertNil(snapshot.canonicalBaseForPathSort)
            for query in ["", "*.txt", "*a*", "é", "file0001", "no-such-name"] {
                let pattern = FilenamePattern(query)
                var matches: [UInt64] = []
                for (page, value) in pages.enumerated() {
                    for row in 0..<value.search.count where pattern.matches(name: value.search.name(at: row)) {
                        matches.append(UInt64(page) << 32 | UInt64(row))
                    }
                }
                for ascending in [true, false] {
                    let expected = matches.sorted { lhs, rhs in
                        let left = pages[Int(lhs >> 32)].search, right = pages[Int(rhs >> 32)].search
                        let order = left.compareName(at: Int(lhs & 0xffffffff), to: right, row: Int(rhs & 0xffffffff))
                        return order == 0 ? lhs < rhs : ascending ? order < 0 : order > 0
                    }
                    let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query,
                        sort: .name, ascending: ascending, selection: nil, cancellation: CancellationToken())
                    XCTAssertEqual(Array(result.rows), expected, "layout \(pageSize), query \(query), ascending \(ascending)")
                }
            }
        }
    }
}
