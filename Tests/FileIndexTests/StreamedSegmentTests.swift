import XCTest
import SearchCore
@testable import FileIndex

final class StreamedSegmentTests: XCTestCase {
    func testStreamIsByteIdenticalToLegacyPackingIncludingParentBoundaries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for count in [0, 8300] {
            var (tree, _) = try PagedSnapshotTests().fixture(0)
            let names = ["foo", "foo.", "foo-", "foo0", "\u{301}目录", "Café", "Cafe\u{301}2"]
            for (i, name) in names.enumerated() where count > 0 {
                tree.entries["/fixture/" + name] = TreeEntry(kind: 1, metadata: EntryMetadata(device: 1, inode: UInt64(i + 1), size: 0,
                    modificationSeconds: -7, modificationNanoseconds: 999_999_999, mode: 0o40755))
            }
            for i in 0..<count {
                tree.entries["/fixture/" + names[i % names.count] + "/\u{301}文件-\(i).txt"] = TreeEntry(kind: 3,
                    metadata: EntryMetadata(device: .max, inode: UInt64(i + 10), size: .max, modificationSeconds: .min,
                        modificationNanoseconds: UInt32(i), mode: 0o100644))
            }
            let pages = try PagedFileIndexSnapshot.build(tree)
            let packed = try tree.pack(token: SnapshotToken(), startedAt: Date())
            let file = try Segment.stage(pages: pages, root: tree.root, directory: directory)
            let bytes = try Data(contentsOf: file.url)
            XCTAssertEqual(bytes.count, file.byteCount)
            XCTAssertEqual(bytes, Segment.encode(packed))
            let manifest = IndexManifest(formatVersion: 1, token: packed.search.token, root: tree.root, startedAt: Date(),
                completedAt: Date(), entryCount: tree.entries.count, coverage: tree.coverage, segment: file.url.lastPathComponent,
                segmentBytes: file.byteCount, normalization: "NFC-lowercase-NFC-v1")
            let mapping = try ReadOnlyMapping(url: file.url, expectedBytes: file.byteCount)
            let decoded = try Segment.decodeView(mapping.bytes, manifest: manifest)
            XCTAssertEqual(decoded.parents, packed.parents)
            XCTAssertEqual(decoded.search.archiveColumns(), packed.search.archiveColumns())
            XCTAssertEqual((0..<count + (count == 0 ? 0 : names.count)).map { decoded.metadata(at: $0) }, packed.metadata.materialized)
        }
    }
    func testMissingOrNondirectoryParentFailsWithoutLeavingStage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, snapshot) = try PagedSnapshotTests().fixture(1)
        let leaf = snapshot.pages[0].entries[0]
        for pages in [try [FilePage(paths: ["/fixture/missing/child"], entries: [leaf])],
                      try [FilePage(paths: ["/fixture/file", "/fixture/file/child"], entries: [leaf, leaf])]] {
            XCTAssertThrowsError(try Segment.stage(pages: pages, root: "/fixture", directory: directory))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".emstage") })
        }
    }
    func testLiveStageSurvivesWriterRestartOrphanReclaimedAndThrowCleansUp() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var writer: IndexWriter? = try IndexWriter(directory: directory)
        let canonical = writer!.canonical
        var staged: StagedSegment? = try Segment.stage(pages: [], root: "/", directory: canonical)
        let path = staged!.url.path
        let orphan = canonical.appendingPathComponent(UUID().uuidString + ".emstage")
        try Data("interrupted write".utf8).write(to: orphan)
        writer = nil
        writer = try IndexWriter(directory: canonical)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertNil(writer!.collectGarbage().error)
        withExtendedLifetime(staged) { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
        staged = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try StagedSegment(directory: canonical) { output in
            try output.integer(UInt64.max); throw Failure.injected
        })
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: canonical.path).contains { $0.hasSuffix(".emstage") })
    }
}
