import XCTest
import SearchCore
@testable import FileIndex

final class CanonicalScanTests: XCTestCase {
    private func source(_ rows: [(String, UInt32, Bool)], root: String = "/fixture") throws -> ScannedIndex {
        var builder = SnapshotBuilder()
        for row in rows { try builder.append(name: row.0, kind: row.2 ? 1 : 3) }
        let now = Date()
        return ScannedIndex(root: root, startedAt: now, completedAt: now, coverage: ScanCoverage(),
            search: builder.finish(), parents: rows.map { $0.1 },
            metadata: rows.enumerated().map { row, value in
                EntryMetadata(device: 1, inode: UInt64(row + 1), size: UInt64(row + 100),
                    modificationSeconds: Int64(row), modificationNanoseconds: UInt32(row),
                    mode: value.2 ? 0o040755 : 0o100644)
            })
    }
    /// Independent oracle intentionally materializes complete paths and sorts
    /// bytes. Production must agree without retaining this full-path array.
    private func verify(_ scan: ScannedIndex, file: StaticString = #filePath, line: UInt = #line) throws {
        var paths: [String] = []
        for row in 0..<scan.search.count {
            let parent = scan.parents[row]
            paths.append((parent == .max ? (scan.root == "/" ? "" : scan.root) : paths[Int(parent)]) + "/" + scan.search.name(at: row))
        }
        let order = paths.indices.sorted { paths[$0].utf8.lexicographicallyPrecedes(paths[$1].utf8) }
        let canonical = try CanonicalScan(scan)
        XCTAssertEqual(canonical.scanned.search.token, scan.search.token, file: file, line: line)
        XCTAssertEqual(canonical.paths.count, order.count, file: file, line: line)
        for (row, old) in order.enumerated() {
            XCTAssertTrue(canonical.paths[row].utf8.elementsEqual(paths[old].utf8), file: file, line: line)
            XCTAssertTrue(canonical.scanned.search.name(at: row).utf8.elementsEqual(scan.search.name(at: old).utf8), file: file, line: line)
            XCTAssertEqual(canonical.scanned.metadata[row], scan.metadata[old], file: file, line: line)
            let parent = canonical.scanned.parents[row]
            let expectedParent = scan.parents[old]
            if expectedParent == .max { XCTAssertEqual(parent, .max, file: file, line: line) }
            else {
                XCTAssertLessThan(Int(parent), row, file: file, line: line)
                XCTAssertTrue(canonical.paths[Int(parent)].utf8.elementsEqual(paths[Int(expectedParent)].utf8), file: file, line: line)
            }
        }
        let pages = try canonical.pages()
        XCTAssertEqual(pages.reduce(0) { $0 + $1.paths.count }, order.count, file: file, line: line)
        XCTAssertTrue(pages.allSatisfy { $0.paths.usesBaseColumns && $0.paths.storedPathBytes == 0 }, file: file, line: line)
        var position = 0
        for page in pages {
            for path in page.paths {
                XCTAssertTrue(path.utf8.elementsEqual(paths[order[position]].utf8), file: file, line: line)
                position += 1
            }
        }
    }
    func testPrefixInterleavingUnicodeAndRootSlashMatchByteSort() throws {
        let rows: [(String, UInt32, Bool)] = [
            ("foo", .max, true), ("child", 0, false), ("foo.txt", .max, false),
            ("foo!", .max, false), ("foo0", .max, false), ("foo.", .max, true),
            ("sub", 5, true), ("leaf", 6, false), ("中文", .max, true),
            ("\u{301}leading", 8, false), ("cafe\u{301}", .max, true), ("a", 10, false),
            ("café.txt", .max, false), (".hidden", .max, false), ("😀", .max, true), ("z", 14, false)
        ]
        try verify(source(rows)); try verify(source(rows, root: "/"))
    }
    func testWideAndDeepTreeDoesNotRequireFullPathStorage() throws {
        var rows: [(String, UInt32, Bool)] = [("wide", .max, true), ("wide.txt", .max, false), ("deep", .max, true)]
        var parent: UInt32 = 2
        for depth in 0..<200 {
            rows.append(("level-\(depth)", parent, true)); parent = UInt32(rows.count - 1)
        }
        rows.append(("tail", parent, false))
        for index in (0..<5000).reversed() {
            rows.append((index % 7 == 0 ? "中文-\(index)" : "file-\(index)", 0, false))
        }
        try verify(source(rows))
    }
    func testBorrowedOrderHandlesNonzeroArenaOffsetsIncludingEmptySlices() throws {
        let examples: [[(String, UInt32, Bool)]] = [[], [
            ("z.txt", .max, false), ("foo", .max, true), ("child", 1, false),
            ("foo.txt", .max, false), ("e\u{301}", .max, true), ("\u{301}leaf", 4, false)
        ]]
        for rows in examples {
            let original = try source(rows)
            var builder = SnapshotBuilder()
            try builder.append(name: "unused-prefix-arena", kind: 3)
            for row in rows { try builder.append(name: row.0, kind: row.2 ? 1 : 3) }
            let sliced = try builder.finish().slicing(rows: 1..<(rows.count + 1))
            XCTAssertGreaterThan(sliced.columns.originalOffsets[0], 0)
            let scan = ScannedIndex(root: original.root, startedAt: original.startedAt,
                completedAt: original.completedAt, coverage: original.coverage,
                search: sliced, parents: original.parents, metadata: original.metadata.materialized)
            try verify(scan)
        }
    }
    func testEmptyAndMalformedParentGraphs() throws {
        try verify(source([]))
        XCTAssertThrowsError(try CanonicalScan(source([("self", 0, true)])))
        XCTAssertThrowsError(try CanonicalScan(source([("file", .max, false), ("child", 0, false)])))
        XCTAssertThrowsError(try CanonicalScan(source([("duplicate", .max, false), ("duplicate", .max, false)])))
    }
}
