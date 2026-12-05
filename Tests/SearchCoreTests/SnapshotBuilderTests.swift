import XCTest
import Foundation
@testable import SearchCore

final class SnapshotBuilderTests: XCTestCase {
    func testBorrowedASCIIAndUnicodeAppendMatchCanonicalNormalizationExactly() throws {
        var names = ["", "README.TXT", "already-lowercase123.txt", ".hidden", "A[Z]_{90}~.JPEG",
            "报告.TXT", "cafe\u{301}.txt", "CAFÉ.TXT", "İΣẞ.txt", "🧩File", "\u{301}name"]
        // Every non-NUL ASCII scalar, including control bytes and punctuation,
        // must preserve bytes and normalize exactly like the Unicode path.
        for value in UInt8(1)...UInt8(127) {
            names.append(String(decoding: [65, value, 90], as: UTF8.self))
        }
        names.append(String(repeating: "ABC-xyz012_", count: 100))
        var builder = SnapshotBuilder()
        for (row, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(row % 5)) }
        let snapshot = builder.finish()
        XCTAssertEqual(snapshot.count, names.count)
        for (row, name) in names.enumerated() {
            XCTAssertEqual(Array(snapshot.name(at: row).utf8), Array(name.utf8))
            let expected = name.precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping
            XCTAssertEqual(Array(snapshot.key(at: row).utf8), Array(expected.utf8))
            XCTAssertEqual(snapshot.kind(at: row), UInt8(row % 5))
        }
    }

    func testRejectedNULLeavesBuilderAndPublishedSnapshotUnchanged() throws {
        var builder = SnapshotBuilder()
        try builder.append(name: "BEFORE.TXT", kind: 3)
        let published = builder.finish()
        for invalid in ["\0", "ASCII\0end", "中文\0end"] { XCTAssertThrowsError(try builder.append(name: invalid)) }
        try builder.append(name: "AFTER.TXT", kind: 4)
        let updated = builder.finish()
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(published.name(at: 0), "BEFORE.TXT")
        XCTAssertEqual(published.key(at: 0), "before.txt")
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(updated.name(at: 1), "AFTER.TXT")
        XCTAssertEqual(updated.key(at: 1), "after.txt")
        XCTAssertEqual(updated.kind(at: 1), 4)
    }
}
