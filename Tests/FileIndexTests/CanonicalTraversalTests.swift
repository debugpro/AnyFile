import XCTest
import SearchCore
@testable import FileIndex

final class CanonicalTraversalTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false) -> TreeEntry {
        TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: inode,
            modificationSeconds: Int64(inode), modificationNanoseconds: 0, mode: directory ? 0o40755 : 0o100644))
    }
    func testExactByteOrderWithPrefixSiblingsAndUnicode() throws {
        // Include every legal ASCII filename byte, particularly those on either
        // side of '/', plus Unicode prefixes and leading combining scalars.
        let names = ["a", "a.", "a..", "a-", "a0", "a00", "A", "é", "e\u{301}x", "\u{301}", "中文", "🙂"] +
            (1..<128).filter { $0 != 47 }.map { "a" + String(UnicodeScalar($0)!) + "tail" }
        for root in ["/", "/fixture/\u{301}root"] {
            var table = EntryTable(root: root)
            var expected: [(UInt32, String, String)] = []
            func add(_ name: String, parent: UInt64, prefix: String, directory: Bool = false) -> UInt64 {
                let id = table.insert(name: name, entry: entry(UInt64(expected.count + 1), directory: directory), parent: parent)
                expected.append((UInt32(id), prefix + name, name)); return id
            }
            let prefix = root == "/" ? "/" : root + "/"
            for name in names.reversed() {
                let id = add(name, parent: 0, prefix: prefix, directory: true)
                let childPrefix = prefix + name + "/"
                _ = add("z", parent: id, prefix: childPrefix)
                let nested = add("a", parent: id, prefix: childPrefix, directory: true)
                _ = add("a.txt", parent: id, prefix: childPrefix)
                _ = add("\u{301}child", parent: nested, prefix: childPrefix + "a/")
            }
            try table.validateHierarchy()
            expected.sort { $0.1.utf8.lexicographicallyPrecedes($1.1.utf8) }
            var actual: [(UInt32, String, String)] = []
            table.forEachCanonicalNode { actual.append(($0, $1, $2)) }
            XCTAssertEqual(actual.map(\.0), expected.map(\.0))
            XCTAssertEqual(actual.map { Data($0.1.utf8) }, expected.map { Data($0.1.utf8) })
            XCTAssertEqual(actual.map { Data($0.2.utf8) }, expected.map { Data($0.2.utf8) })
            XCTAssertEqual(Set(actual.map(\.0)).count, table.count)
            enum Stopped: Error { case expected }
            var visited = 0
            XCTAssertThrowsError(try table.forEachCanonicalNode { _, _, _ in
                visited += 1; if visited == 7 { throw Stopped.expected }
            }) { XCTAssertTrue($0 is Stopped) }
            XCTAssertEqual(visited, 7)
        }
    }
    func testWideDeepTreeMovesDeletedSlotsAndSnapshotIsolation() throws {
        var (tree, _) = try PagedSnapshotTests().fixture(0)
        let directory = tree.entries.insert(name: "wide", entry: entry(1, directory: true), parent: 0)
        for i in (0..<8300).reversed() {
            _ = tree.entries.insert(name: String(format: "file-%05d-", i) + String(repeating: "x", count: 150),
                entry: entry(UInt64(i + 2)), parent: directory)
        }
        var parent: UInt64 = 0
        for i in 0..<1024 { parent = tree.entries.insert(name: "d", entry: entry(UInt64(9000 + i), directory: true), parent: parent) }
        let held = tree.entries
        try tree.entries.moveSubtree(from: "/fixture/wide", to: "/fixture/d.")
        let deleted = "/fixture/d./file-00000-" + String(repeating: "x", count: 150)
        tree.entries[deleted] = nil
        tree.entries["/fixture/d-/new"] = entry(50_000) // placeholder parent is emitted only once present
        tree.entries["/fixture/d-"] = entry(50_001, directory: true)
        try tree.entries.validateHierarchy()
        let expected = tree.entries.map { ($0.key, $0.value) }.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        let pages = try PagedFileIndexSnapshot.build(tree)
        XCTAssertTrue(pages.allSatisfy { $0.paths.count <= PagedFileIndexSnapshot.pageSize })
        XCTAssertEqual(pages.flatMap(\.paths).map { Data($0.utf8) }, expected.map { Data($0.0.utf8) })
        XCTAssertEqual(pages.flatMap(\.entries), expected.map(\.1))
        var originalPaths: [String] = []
        held.forEachCanonicalNode { _, path, _ in originalPaths.append(path) }
        XCTAssertTrue(originalPaths.contains { $0.hasPrefix("/fixture/wide/") })
        XCTAssertFalse(originalPaths.contains { $0.hasPrefix("/fixture/d./") })
        XCTAssertEqual(originalPaths.count, held.count)
    }
    func testRecoveryCaptureIsOptionalAndCanonicalColumnsStayMapped() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (tree, _) = try PagedSnapshotTests().fixture(8300)
        let writer = try IndexWriter(directory: directory)
        _ = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        let loaded = try PersistentIndexStore(directory: directory).loadTree()
        let bounded = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns, capturePaths: false)
        XCTAssertEqual(bounded.paths.allocatedPages, 0)
        XCTAssertTrue(bounded.pages.allSatisfy { $0.search.hasMappedNames })
        XCTAssertEqual(bounded.report.copiedRows, 8300)
        XCTAssertEqual(bounded.report.normalizedRows, 0)
        let captured = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns)
        XCTAssertEqual(captured.pages.flatMap(\.paths), bounded.pages.flatMap(\.paths))
        loaded.tree.entries.forEachCanonicalNode { id, path, _ in
            XCTAssertEqual(captured.paths[UInt64(id)].map { Data($0.utf8) }, Data(path.utf8))
        }
    }
}
