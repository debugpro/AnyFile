import XCTest
@testable import SearchCore

final class SnapshotSelectionTests: XCTestCase {
    func testMixedColumnCopyUsesExactBytesAndCurrentKinds() throws {
        let names = ["", "A中文", "Cafe\u{301}", "É.txt", "ςΣ", "literal*?", String(repeating: "长A", count: 1000)]
        var original = SnapshotBuilder()
        for name in names { try original.append(name: name, kind: 1) }
        let source = try IndexSnapshot.restoreColumns(original.finish().archiveColumns(), token: SnapshotToken())
        XCTAssertTrue(source.hasName(names[2], at: 2))
        XCTAssertEqual(names[2], "Café") // Swift equality alone would incorrectly accept different bytes.
        XCTAssertFalse(source.hasName("Café", at: 2))
        XCTAssertFalse(source.hasName("", at: -1)); XCTAssertFalse(source.hasName("", at: source.count))
        var copied = SnapshotBuilder(), reference = SnapshotBuilder()
        for row in [6, 0, 3, 2, 2, 4, 5, 1] {
            try copied.append(copying: source, row: row, kind: UInt8(row))
            try reference.append(name: names[row], kind: UInt8(row))
        }
        try copied.append(name: "新文件.PNG", kind: 4); try reference.append(name: "新文件.PNG", kind: 4)
        XCTAssertThrowsError(try copied.append(copying: source, row: -1))
        XCTAssertThrowsError(try copied.append(copying: source, row: source.count))
        XCTAssertEqual(copied.finish().archiveColumns(), reference.finish().archiveColumns())
    }
    func testColumnSelectionMatchesIndependentNormalizationAndChecksBounds() throws {
        let names = ["", "A中文", "Cafe\u{301}", "É.txt", "ςΣ", "literal*?"]
        var original = SnapshotBuilder()
        for (i, name) in names.enumerated() { try original.append(name: name, kind: UInt8(i)) }
        let source = original.finish()
        for rows in [[5, 1, 3, 2, 0, 4], [2, 2, 1], [], [0]] {
            var reference = SnapshotBuilder()
            for i in rows { try reference.append(name: names[i], kind: UInt8(i)) }
            let selected = try source.selecting(rows: rows, token: source.token)
            XCTAssertEqual(selected.archiveColumns(), reference.finish().archiveColumns())
            XCTAssertEqual(selected.token, source.token)
        }
        XCTAssertThrowsError(try source.selecting(rows: [-1]))
        XCTAssertThrowsError(try source.selecting(rows: [source.count]))
    }
}
