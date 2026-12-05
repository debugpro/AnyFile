import XCTest
import SearchCore
@testable import FileIndex

final class MappedHierarchyTests: XCTestCase {
    func testEdgeEditsBorrowBaseNamesThroughRemovalReuseAndArenaCompaction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (source, _) = try PagedSnapshotTests().fixture(1024)
        _ = try writer.commit(source.pack(token: writer.nextToken(), startedAt: Date()))
        let original = try PersistentIndexStore(directory: directory).loadTree().tree
        var tree = original
        let removed = "/fixture/file-000100.docx", neighbor = "/fixture/file-000101.docx"
        let value = TreeEntry(kind: 1, metadata: EntryMetadata(device: 1, inode: 99999,
            size: 0, modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o40755))
        let coordinate = try XCTUnwrap(tree.entries.localNode(at: removed))
        tree.entries[removed] = nil
        XCTAssertGreaterThan(tree.entries.mutableHierarchyPages, 0)
        XCTAssertEqual(tree.entries.ownedHierarchyNameBytes, 0, "deleting base names only edits integer edges")
        let name = "e\u{301}-" + String(repeating: "x", count: 200)
        var path = "/fixture/" + name
        tree.entries[path] = value
        XCTAssertEqual(tree.entries.localNode(at: path), coordinate)
        XCTAssertEqual(tree.entries.ownedHierarchyNameBytes, name.utf8.count)
        let held = tree
        // Repeated renames force compaction of an arena containing one owned
        // name and many borrowed base names; old readers retain their spelling.
        for n in 0..<100 {
            let next = "/fixture/renamed-\(n)-" + String(repeating: "y", count: 200)
            try tree.entries.moveSubtree(from: path, to: next)
            path = next
        }
        XCTAssertLessThan(tree.entries.ownedHierarchyNameBytes, 5000)
        XCTAssertEqual(tree.entries[neighbor], original.entries[neighbor])
        XCTAssertEqual(Array(try XCTUnwrap(held.entries.edge(atNode: coordinate)).name.utf8), Array(name.utf8))
        XCTAssertEqual(held.entries["/fixture/" + name], value)
        XCTAssertNotNil(original.entries[removed]); XCTAssertNil(tree.entries[removed])
        XCTAssertEqual(tree.entries[path], value)
        try tree.entries.validateHierarchy(); try held.entries.validateHierarchy()
        _ = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        let reopened = try PersistentIndexStore(directory: directory).loadTree().tree
        XCTAssertEqual(reopened.entries, tree.entries)
        XCTAssertEqual(reopened.entries.ownedHierarchyNameBytes, 0)
    }

    func testMappedEdgesMoveDeletionWholePageReuseAndOldReader() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (source, _) = try PagedSnapshotTests().fixture(4096)
        _ = try writer.commit(source.pack(token: writer.nextToken(), startedAt: Date()))
        let old = try PersistentIndexStore(directory: directory).loadTree().tree
        XCTAssertEqual(old.entries.mutableHierarchyPages, 0)
        XCTAssertEqual(old.entries.ownedHierarchyNameBytes, 0)
        XCTAssertLessThan(old.entries.storageBytes, source.entries.storageBytes / 2)
        var tree = old
        let value = try XCTUnwrap(tree.entries["/fixture/file-000000.docx"])
        let folder = TreeEntry(kind: 1, metadata: EntryMetadata(device: 1, inode: 99999,
            size: 0, modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o40755))
        tree.entries["/fixture/folder"] = folder
        for i in 0..<800 { tree.entries["/fixture/folder/child-\(i)"] = value }
        let held = tree
        try tree.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/moved")
        XCTAssertNil(tree.entries["/fixture/folder"])
        XCTAssertNotNil(tree.entries["/fixture/moved/child-799"])
        XCTAssertNotNil(held.entries["/fixture/folder/child-799"])
        XCTAssertNil(held.entries["/fixture/moved"])
        // Remove every row of multiple base edge/record pages, then reuse them.
        var deleted = Set<UInt64>()
        for i in 255..<1023 {
            let path = "/fixture/file-\(String(format: "%06d", i)).docx"
            deleted.insert(try XCTUnwrap(tree.entries.localNode(at: path)))
            tree.entries[path] = nil
        }
        for i in 0..<768 {
            let path = "/fixture/reused-\(i)"
            tree.entries[path] = value
            XCTAssertTrue(deleted.contains(try XCTUnwrap(tree.entries.localNode(at: path))))
        }
        for i in 255..<1023 {
            let path = "/fixture/file-\(String(format: "%06d", i)).docx"
            XCTAssertNil(tree.entries[path]); XCTAssertNotNil(old.entries[path])
        }
        try tree.entries.validateHierarchy(); try old.entries.validateHierarchy()
        let packed = try tree.pack(token: writer.nextToken(), startedAt: Date())
        _ = try writer.commit(packed)
        let recovered = try PersistentIndexStore(directory: directory).loadTree().tree
        XCTAssertEqual(recovered.entries, tree.entries)
        XCTAssertEqual(old.entries.count, 4096)
        XCTAssertEqual(old.entries["/fixture/file-000256.docx"], source.entries["/fixture/file-000256.docx"])
    }

    func testCanonicalUnicodeLookupAndDuplicateRejection() throws {
        func decoded(_ names: [String]) throws -> DecodedSegment {
            var builder = SnapshotBuilder()
            for name in names { try builder.append(name: name) }
            let metadata = EntryMetadata(device: 1, inode: 2, size: 3,
                modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644)
            let scan = ScannedIndex(root: "/", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
                search: builder.finish(), parents: Array(repeating: .max, count: names.count),
                metadata: Array(repeating: metadata, count: names.count))
            let data = Segment.encode(scan)
            let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: "/", startedAt: scan.startedAt,
                completedAt: scan.completedAt, entryCount: names.count, coverage: scan.coverage, segment: "test",
                segmentBytes: data.count, normalization: "NFC-lowercase-NFC-v1")
            return try Segment.decodeView(ImmutableColumn(Array(data)), manifest: manifest)
        }
        let base = try decoded(["z", "é", "K", "a"])
        var table = try EntryTable(decoded: base)
        XCTAssertEqual(table.localNode(at: "/e\u{301}"), table.localNode(at: "/é"))
        XCTAssertEqual(table.localNode(at: "/K"), table.localNode(at: "/K"))
        let old = table, entry = try XCTUnwrap(table["/é"])
        table["/é"] = nil; table["/new"] = entry
        XCTAssertNil(table["/e\u{301}"]); XCTAssertNotNil(old["/e\u{301}"])
        XCTAssertThrowsError(try EntryTable(decoded: decoded(["é", "e\u{301}"])))
        XCTAssertThrowsError(try EntryTable(decoded: decoded(["K", "K"])))
    }
}
