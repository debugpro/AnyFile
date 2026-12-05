import XCTest
import SearchCore
@testable import FileIndex

final class MappedParentRunsTests: XCTestCase {
    func testMixedParentRunsEncodeIdenticalBytesAcrossPageBoundaries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var (tree, _) = try PagedSnapshotTests().fixture(9000)
        var inode: UInt64 = 10000
        func add(_ path: String, directory: Bool = false) {
            inode += 1
            tree.entries[path] = TreeEntry(kind: directory ? 1 : 3,
                metadata: EntryMetadata(device: 1, inode: inode, size: inode,
                    modificationSeconds: Int64(inode), modificationNanoseconds: 123,
                    mode: directory ? 0o40755 : 0o100644))
        }
        let parent = "/fixture/d-" + String(repeating: "目录", count: 25)
        add(parent, directory: true)
        for row in 0..<5000 { add(parent + String(format: "/file-%06d", row)) }
        // UTF-8 path order interleaves punctuation siblings and child paths.
        for name in ["d.", "d0", "é", "e\u{301}x", "\u{301}parent"] {
            add("/fixture/" + name, directory: true)
            add("/fixture/" + name + "/\u{301}child")
        }
        try tree.entries.validateHierarchy()
        let pages = try PagedFileIndexSnapshot.build(tree)
        let identities = try EntryIdentities(pages: pages, entries: tree.entries)
        let writer = try IndexWriter(directory: directory)
        let loaded = try writer.commitMapped(pages: pages, identities: identities, root: tree.root,
            coverage: ScanCoverage(), token: writer.nextToken(), startedAt: Date(), recovery: nil)
        let snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        let ids = try XCTUnwrap(snapshot.identities)
        XCTAssertGreaterThan(snapshot.pages.count, 3)
        for ownedPages in [Set<Int>(), Set([0, 2]), Set([1, 3])] {
            let mixed = snapshot.pages.enumerated().map { index, page in
                ownedPages.contains(index)
                    ? FilePage(paths: Array(page.paths), entries: page.entries, search: page.search)
                    : page
            }
            let source = try MappedBaseSourceAdapter(pages: mixed, identities: ids,
                root: tree.root, token: snapshot.manifest.token)
            let paths = mixed.flatMap { Array($0.paths) }
            let positions = Dictionary(uniqueKeysWithValues: paths.enumerated().map { (Data($0.element.utf8), UInt32($0.offset)) })
            var visited = 0
            try source.forEachRecord { record in
                let bytes = Array(paths[record.row].utf8)
                let slash = try XCTUnwrap(bytes.lastIndex(of: 47))
                let prefix = Data(bytes[..<slash])
                let expected: UInt32
                if prefix == Data(tree.root.utf8) { expected = .max }
                else { expected = try XCTUnwrap(positions[prefix]) }
                XCTAssertEqual(record.parent, expected)
                XCTAssertEqual(record.metadata, snapshot.metadata(at: record.row))
                XCTAssertEqual(record.stableID, snapshot.identity(at: record.row)?.value)
                visited += 1
            }
            XCTAssertEqual(visited, snapshot.count)
            let staged = try MappedBaseFormat.stage(source: source, directory: directory)
            XCTAssertEqual(try Data(contentsOf: staged.url),
                try Data(contentsOf: directory.appendingPathComponent(snapshot.manifest.segment)))
            _ = try MappedBaseFormat.decode(ReadOnlyMapping(url: staged.url, expectedBytes: staged.byteCount).bytes)
        }
    }
}
