import XCTest
@testable import FileIndex

final class DeferredQueryRepairTests: XCTestCase {
    func testPathByteCountScopeLimitsAndCanonicalAliasesRequestFallback() {
        var bytes = DeferredQueryRepair(root: "/fixture", byteLimit: 150)
        XCTAssertTrue(bytes.add(relative: "a", subtree: false))
        XCTAssertTrue(bytes.add(relative: "a", subtree: true))
        XCTAssertFalse(bytes.add(relative: "b", subtree: false))
        var count = DeferredQueryRepair(root: "/", byteLimit: 1_048_576)
        for row in 0..<8192 { XCTAssertTrue(count.add(relative: "f-\(row)", subtree: false)) }
        XCTAssertFalse(count.add(relative: "one-more", subtree: false))
        var scopes = DeferredQueryRepair(root: "/", byteLimit: 1_048_576)
        for row in 0..<64 { XCTAssertTrue(scopes.add(relative: "d-\(row)", subtree: true)) }
        XCTAssertFalse(scopes.add(relative: "extra", subtree: true))
        var unicode = DeferredQueryRepair(root: "/fixture", byteLimit: 1024)
        XCTAssertTrue(unicode.add(relative: "é/中文", subtree: true))
        XCTAssertTrue(unicode.add(relative: "é/中文", subtree: true))
        XCTAssertFalse(unicode.add(relative: "e\u{301}/中文", subtree: true))
    }

    func testSubtreeVisitorStopsInWideDirectoryAndRejectsByteAliases() {
        func entry(_ inode: UInt64, directory: Bool) -> TreeEntry {
            TreeEntry(kind: directory ? 1 : 3,
                metadata: EntryMetadata(device: 1, inode: inode, size: 0,
                    modificationSeconds: 0, modificationNanoseconds: 0,
                    mode: directory ? 0o40755 : 0o100644))
        }
        var table = EntryTable(root: "/fixture")
        let parent = table.insert(name: "é", entry: entry(1, directory: true), parent: 0)
        for row in 0..<10000 {
            _ = table.insert(name: "file-\(row)", entry: entry(UInt64(row + 2), directory: false), parent: parent)
        }
        var visits = 0
        XCTAssertFalse(table.visitSubtreePaths(at: "/fixture/é") { _ in visits += 1; return visits < 5 })
        XCTAssertEqual(visits, 5)
        visits = 0
        XCTAssertFalse(table.visitSubtreePaths(at: "/fixture/e\u{301}") { _ in visits += 1; return true })
        XCTAssertEqual(visits, 0)
        XCTAssertTrue(table.visitSubtreePaths(at: "/fixture/missing") { _ in visits += 1; return true })
        XCTAssertEqual(visits, 0)
    }
}
