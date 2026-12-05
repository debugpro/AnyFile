import XCTest
import SearchCore
@testable import FileIndex

final class NamePrefixSortTests: XCTestCase {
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
                    XCTAssertEqual(result.rows, expected, "layout \(pageSize), query \(query), ascending \(ascending)")
                }
            }
        }
    }
}
