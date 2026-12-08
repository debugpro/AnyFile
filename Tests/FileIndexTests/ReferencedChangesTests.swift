import XCTest
import SearchCore
@testable import FileIndex

final class ReferencedChangesTests: XCTestCase {
    private func entry(_ row: Int, changed: Bool = false, absent: Bool = false) -> TreeEntry {
        let mode: UInt32 = row == 0 ? 0o040755 : 0o100644
        let metadata = EntryMetadata(device: UInt64(row % 3 + 1), inode: UInt64(row + 1),
            size: UInt64.max - UInt64(row) - (changed ? 9 : 0), modificationSeconds: Int64.min + Int64(row),
            modificationNanoseconds: 999_999_999, mode: mode)
        let observation = absent ? nil : EntryObservation(object: ObjectObservation(device: metadata.device,
            inode: metadata.inode, birthSeconds: Int64.max - Int64(row), birthNanoseconds: 999_999_999,
            generation: UInt32.max - UInt32(row), type: mode & 0o170000), links: .max)
        return TreeEntry(kind: row == 0 ? 1 : 3, metadata: metadata, observation: observation)
    }
    private func summary(_ count: Int) -> ScanSummary {
        ScanSummary(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(), count: count, unreadablePaths: [])
    }
    private func reference(_ count: Int) -> EntryTable {
        var table = EntryTable(root: "/fixture")
        let parent = table.insert(name: "dir", entry: entry(0), parent: 0)
        for row in 1..<count { _ = table.insert(name: "é-long-\(row)-文档.txt", entry: entry(row), parent: parent) }
        return table
    }
    private func check(_ actual: ReferencedScan, _ expected: ArrayReferencedScan,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(actual.parents, expected.parents, file: file, line: line)
        XCTAssertEqual(actual.references, expected.references, file: file, line: line)
        XCTAssertEqual(actual.devices, expected.devices, file: file, line: line)
        XCTAssertEqual(actual.changes.count, expected.changes.count, file: file, line: line)
        for i in expected.changes.indices.reversed() {
            let a = actual.changes[i], e = expected.changes[i]
            XCTAssertEqual(a.row, e.row, file: file, line: line)
            XCTAssertEqual(actual.changes.row(at: i), e.row, file: file, line: line)
            XCTAssertEqual(Array(a.name.utf8), Array(e.name.utf8), file: file, line: line)
            XCTAssertEqual(a.entry.kind, e.entry.kind, file: file, line: line)
            XCTAssertEqual(a.entry.metadata, e.entry.metadata, file: file, line: line)
            XCTAssertEqual(a.entry.observation, e.entry.observation, file: file, line: line)
        }
        var rows: [(String, UInt32, TreeEntry)] = []
        try expected.forEachRow { rows.append(($0, $1, $2)) }
        var i = 0
        try actual.forEachRow { name, parent, value in
            let e = rows[i]; i += 1
            XCTAssertEqual(Array(name.utf8), Array(e.0.utf8), file: file, line: line)
            XCTAssertEqual(parent, e.1, file: file, line: line)
            XCTAssertEqual(value.kind, e.2.kind, file: file, line: line)
            XCTAssertEqual(value.metadata, e.2.metadata, file: file, line: line)
            XCTAssertEqual(value.observation, e.2.observation, file: file, line: line)
        }
        XCTAssertEqual(i, rows.count, file: file, line: line)
    }

    func testDenseMetadataBorrowedNamesKeepOriginalGenerationAndExactRecords() throws {
        let count = BlockedEntryRecords.blockRows * 3 + 7
        var table = reference(count)
        var actual = ReferencedScanBuilder(reference: table), expected = ArrayReferencedScanBuilder(reference: table)
        for row in 0..<count {
            let name = row == 0 ? "dir" : "é-long-\(row)-文档.txt"
            let e = entry(row, changed: row % 2 == 0, absent: row % 17 == 0)
            try actual.append(name: name, parent: row == 0 ? .max : 0, entry: e)
            try expected.append(name: name, parent: row == 0 ? .max : 0, entry: e)
            if row == 100 {
                table["/fixture/dir/é-long-1-文档.txt"] = nil
                table["/fixture/dir/reused"] = entry(90)
                table["/fixture/dir/é-long-2-文档.txt"] = entry(91)
            }
        }
        let scan = try actual.finish(summary: summary(count)), original = expected.finish(summary: summary(count))
        try check(scan, original)
        XCTAssertEqual(scan.changes.literalNameBytes, 0, "Metadata changes borrow byte-identical names")
        XCTAssertNil(scan.changes[0].entry.observation)
    }

    func testLiteralUnicodeNewSubtreesAndBlockBoundariesMatchArrayOracle() throws {
        for count in [1, BlockedEntryRecords.blockRows - 1, BlockedEntryRecords.blockRows,
                      BlockedEntryRecords.blockRows + 1, ReferencedChanges.batchRows - 1,
                      ReferencedChanges.batchRows, ReferencedChanges.batchRows + 1] {
            let table = reference(count)
            var actual = ReferencedScanBuilder(reference: table), expected = ArrayReferencedScanBuilder(reference: table)
            for row in 0..<(count + 13) {
                let name = row == 0 ? "new-parent" : (row % 2 == 0 ? "e\u{301}" : "\u{301}字") + "-\(row).txt"
                let e = entry(row, changed: true, absent: row % 5 == 0)
                try actual.append(name: name, parent: row == 0 ? .max : 0, entry: e)
                try expected.append(name: name, parent: row == 0 ? .max : 0, entry: e)
            }
            let scan = try actual.finish(summary: summary(count + 13))
            try check(scan, expected.finish(summary: summary(count + 13)))
            XCTAssertGreaterThan(scan.changes.literalNameBytes, 0)
        }
    }

    func testEmptyShapeBorrowValidationAndCodecFailureNeverPublishPartialResult() throws {
        let table = reference(2)
        var empty = ReferencedScanBuilder(reference: table)
        XCTAssertEqual(try empty.finish(summary: summary(0)).changes.count, 0)
        XCTAssertThrowsError(try empty.finish(summary: summary(0)))
        var mismatch = ReferencedScanBuilder(reference: table)
        XCTAssertThrowsError(try mismatch.finish(summary: summary(1)))
        var borrowed = ReferencedChangesBuilder(reference: table)
        XCTAssertThrowsError(try borrowed.append(row: 0, name: "wrong", borrowedName: 2, entry: entry(1)))
        XCTAssertThrowsError(try borrowed.finish())
        var invalid = ReferencedChangesBuilder(reference: table)
        let m = EntryMetadata(device: 1, inode: 1, size: 0, modificationSeconds: 0,
            modificationNanoseconds: 1_000_000_000, mode: 0o100644)
        try invalid.append(row: 0, name: "bad", borrowedName: nil, entry: TreeEntry(kind: 3, metadata: m))
        XCTAssertThrowsError(try invalid.finish())
        XCTAssertThrowsError(try invalid.finish())
    }
}
