import XCTest
@testable import SearchCore

final class PreparedNameBatchTests: XCTestCase {
    func testBulkAppendMatchesIndividualRowsAcrossSlicesAndUnicode() throws {
        var sourceBuilder = SnapshotBuilder()
        let names = ["", "ASCII-Report.TXT", "文件-İ.txt", "cafe\u{301}", "👨‍👩‍👧‍👦", "Straße", "*literal?", "tail"]
        for (row, name) in names.enumerated() { try sourceBuilder.append(name: name, kind: UInt8(row)) }
        let source = sourceBuilder.finish()
        for slice in [0..<source.count, 1..<7, 3..<3, 7..<8] {
            let sliced = try source.slicing(rows: slice)
            for range in [0..<sliced.count, sliced.count / 2..<sliced.count] {
                var actual = SnapshotBuilder(), expected = SnapshotBuilder()
                try actual.append(name: "prefix", kind: 9); try expected.append(name: "prefix", kind: 9)
                try actual.append(contentsOf: sliced, rows: range)
                for row in range { try expected.append(copying: sliced, row: row) }
                try actual.append(name: "suffix-É", kind: 8); try expected.append(name: "suffix-É", kind: 8)
                XCTAssertEqual(actual.finish().archiveColumns(), expected.finish().archiveColumns())
            }
        }
        for batchSize in [1, 7, 128, 4096] {
            var actual = SnapshotBuilder(), expected = SnapshotBuilder(), builder = SnapshotBuilder()
            for row in 0..<5003 { try builder.append(name: names[row % names.count] + "-\(row)", kind: UInt8(row % 9)) }
            let many = builder.finish()
            for first in stride(from: 0, to: many.count, by: batchSize) {
                try actual.append(contentsOf: many, rows: first..<min(many.count, first + batchSize))
            }
            for row in 0..<many.count { try expected.append(copying: many, row: row) }
            XCTAssertEqual(actual.finish().archiveColumns(), expected.finish().archiveColumns())
        }
    }

    func testFragmentFallbackAndInvalidRangesPreserveBuilder() throws {
        var a = SnapshotBuilder(), b = SnapshotBuilder()
        for name in ["Café", "文件", "REPORT"] { try a.append(name: name, kind: 1) }
        for name in ["İ", "tail"] { try b.append(name: name, kind: 3) }
        let source = try IndexSnapshot.composing(sources: [a.finish(), b.finish()],
            addresses: [0, 1 << 16, 2, 1 << 16 | 1], kinds: [7, 3, 1, 8])
        var actual = SnapshotBuilder(), expected = SnapshotBuilder()
        try actual.append(contentsOf: source, rows: 1..<source.count)
        for row in 1..<source.count { try expected.append(copying: source, row: row) }
        XCTAssertEqual(actual.finish().archiveColumns(), expected.finish().archiveColumns())
        let before = actual.finish().archiveColumns()
        XCTAssertThrowsError(try actual.append(contentsOf: source, rows: -1..<1))
        XCTAssertThrowsError(try actual.append(contentsOf: source, rows: 0..<source.count + 1))
        XCTAssertEqual(actual.finish().archiveColumns(), before)
    }
}
