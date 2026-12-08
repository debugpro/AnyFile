import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class PackedCommitGuardTests: XCTestCase {
    func testLargeCommitRejectsLateAsciiCanonicalAliasAndInvalidPathsBeforePublication() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-packed-guard-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        var names = SnapshotBuilder(), metadata: [EntryMetadata] = []
        for row in 0..<5000 {
            try names.append(name: String(format: "file-%05d.txt", row), kind: 3)
            metadata.append(EntryMetadata(device: 1, inode: UInt64(row + 1), size: 1,
                modificationSeconds: 2, modificationNanoseconds: 0, mode: 0o100644))
        }
        let source = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: [UInt32](repeating: .max, count: metadata.count), metadata: metadata)
        let tree = IncrementalTree(source, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(tree)
        let ids = try EntryIdentities(pages: pages, entries: tree.entries)
        let durable = try writer.commitMapped(pages: pages, identities: ids, root: tree.root, coverage: tree.coverage,
            token: source.search.token, startedAt: Date(), recovery: nil)
        let previous = try XCTUnwrap(durable.mappedSnapshot)
        let original = (0..<5000).map { DeltaChange(relativePath: String(format: "file-%05d.txt", $0), entry: nil) }
        let extras: [[DeltaChange]] = [
            [original[0]],
            [DeltaChange(relativePath: "é.txt", entry: nil), DeltaChange(relativePath: "e\u{301}.txt", entry: nil)],
            [DeltaChange(relativePath: "parent/../invalid", entry: nil)]
        ]
        for extra in extras {
            XCTAssertThrowsError(try writer.commitPaged(previous: previous, replacement: tree,
                changes: original + extra, token: writer.nextToken())) { error in
                XCTAssertTrue(String(describing: error).contains("invalid or duplicate paged change path"))
            }
            XCTAssertEqual(try PersistentIndexStore(directory: directory).status().token, previous.manifest.token)
            XCTAssertEqual(try PersistentIndexStore(directory: directory).status().entryCount, 5000)
            XCTAssertEqual(previous.count, 5000)
        }
    }
}
