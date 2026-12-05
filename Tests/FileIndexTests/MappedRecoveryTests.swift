import XCTest
import CryptoKit
import SearchCore
@testable import FileIndex

final class MappedRecoveryTests: XCTestCase {
    func testNoncanonicalLegacyBaseFallsBackWithoutChangingRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (tree, _) = try PagedSnapshotTests().fixture(5000)
        let source = try tree.pack(token: writer.nextToken(), startedAt: Date())
        let order = Array((0..<source.search.count).reversed())
        let reversed = ScannedIndex(root: source.root, startedAt: source.startedAt, completedAt: source.completedAt,
            coverage: source.coverage, search: try source.search.selecting(rows: order, token: source.search.token),
            parents: source.parents, metadata: order.map { source.metadata[$0] })
        _ = try writer.commit(reversed)
        let loaded = try PersistentIndexStore(directory: directory).loadTree()
        XCTAssertTrue(loaded.columns.source.hasMappedNames)
        let restored = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns, capturePaths: false)
        XCTAssertTrue(restored.pages.allSatisfy { !$0.search.hasMappedNames })
        XCTAssertEqual(restored.report.copiedRows, 5000)
        XCTAssertEqual(restored.report.normalizedRows, 0)
        let snapshot = PagedFileIndexSnapshot(manifest: loaded.manifest, pages: restored.pages,
            memoryUpdate: MemoryUpdateReport(pages: restored.pages.count, reusedPages: 0, rebuiltRows: 5000, rebuiltSearchRows: 0))
        try PagedSnapshotTests().assertMatches(snapshot, tree: tree)
    }

    func testRecoveredPagesShareMappingBoundedChangesAndRetiredInode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (tree, _) = try PagedSnapshotTests().fixture(10_000)
        let committed = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        let store = PersistentIndexStore(directory: directory)
        let loaded = try store.loadTree()
        let restored = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns, capturePaths: false)
        XCTAssertTrue(restored.pages.allSatisfy { $0.search.hasMappedNames })
        let original = PagedFileIndexSnapshot(manifest: loaded.manifest, pages: restored.pages,
            memoryUpdate: MemoryUpdateReport(pages: restored.pages.count, reusedPages: 0, rebuiltRows: 10_000, rebuiltSearchRows: 0))
        var changed = loaded.tree
        let path = "/fixture/file-005000-extra.docx"
        changed.entries[path] = loaded.tree.entries["/fixture/file-005000.docx"]
        let updated = try PagedSnapshotTests().update(original, from: loaded.tree, to: changed)
        XCTAssertTrue(updated.pages.contains { $0.search.hasMappedNames })
        XCTAssertLessThanOrEqual(updated.pages.filter { !$0.search.hasMappedNames }.reduce(0) { $0 + $1.search.count }, 8192)
        try PagedSnapshotTests().assertMatches(updated, tree: changed)
        try PagedSnapshotTests().assertMatches(original, tree: loaded.tree)
        // Reclamation unlinks the old base while both mapped readers remain live.
        _ = try writer.commit(changed.pack(token: writer.nextToken(), startedAt: Date()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(committed.manifest.segment).path))
        XCTAssertEqual(try original.query(SearchRequest(literal: "docx")).totalCount, 10_000)
        XCTAssertEqual(try updated.query(SearchRequest(literal: "docx")).totalCount, 10_001)
        XCTAssertEqual(try store.load().search.count, 10_001)
    }

    func testMappedMetadataExtremesAndChecksummedMalformedRecords() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var builder = SnapshotBuilder(); try builder.append(name: "é", kind: 3)
        let metadata = EntryMetadata(device: .max, inode: .max, size: .max, modificationSeconds: .min,
            modificationNanoseconds: 999_999_999, mode: 0o100644)
        let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: [.max], metadata: [metadata])
        let bytes = Segment.encode(scan)
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: scan.root, startedAt: scan.startedAt,
            completedAt: scan.completedAt, entryCount: 1, coverage: scan.coverage, segment: "fixture", segmentBytes: bytes.count,
            normalization: "NFC-lowercase-NFC-v1")
        let file = directory.appendingPathComponent("valid"); try bytes.write(to: file)
        let mapped = try ReadOnlyMapping(url: file, expectedBytes: bytes.count)
        let view = try Segment.decodeView(mapped.bytes, manifest: manifest)
        XCTAssertTrue(view.search.hasMappedNames)
        XCTAssertEqual(view.metadata(at: 0), metadata)
        XCTAssertEqual(view.materialized().metadata, [metadata])
        for (index, offset) in [bytes.count - 8, 40].enumerated() {
            var broken = bytes
            broken[offset] ^= 0xff
            if index == 0 {
                // A valid checksum must not bypass nanosecond range validation.
                broken.replaceSubrange((bytes.count - 8)..<(bytes.count - 4), with: [0xff, 0xff, 0xff, 0xff])
                broken.replaceSubrange(8..<40, with: Array(SHA256.hash(data: broken.dropFirst(40))))
            }
            let url = directory.appendingPathComponent("broken-\(index)"); try broken.write(to: url)
            let memory = try ReadOnlyMapping(url: url, expectedBytes: broken.count)
            XCTAssertThrowsError(try Segment.decodeView(memory.bytes, manifest: manifest))
        }
    }
}
