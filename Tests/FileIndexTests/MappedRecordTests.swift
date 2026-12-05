import XCTest
import SearchCore
@testable import FileIndex

final class MappedRecordTests: XCTestCase {
    private func fixture(_ count: Int) throws -> (URL, IndexWriter, IncrementalTree) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (tree, _) = try PagedSnapshotTests().fixture(count)
        _ = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        return (directory, writer, try PersistentIndexStore(directory: directory).loadTree().tree)
    }
    func testSparseOverlayDenseFallbackObservationCOWAndRetiredBase() throws {
        let (directory, writer, original) = try fixture(800)
        let path = "/fixture/file-000257.docx"
        var tree = original
        XCTAssertEqual(tree.entries.mappedRecordRows, 800)
        let before = try XCTUnwrap(tree.entries[path]), m = before.metadata
        let observation = EntryObservation(object: ObjectObservation(device: m.device, inode: m.inode,
            birthSeconds: .min, birthNanoseconds: 999_999_999, generation: .max, type: m.mode & 0o170000), links: .max)
        _ = try tree.entries.restoreIdentity(observation, at: path)
        XCTAssertEqual(tree.entries.mappedRecordRows, 800)
        XCTAssertEqual(tree.entries[path]?.observation, observation)
        XCTAssertNil(original.entries[path]?.observation)
        let observed = tree
        for row in 256..<384 {
            let changed = "/fixture/file-\(String(format: "%06d", row)).docx"
            let old = try XCTUnwrap(tree.entries[changed]), m = old.metadata
            tree.entries[changed] = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: .max, modificationSeconds: .min, modificationNanoseconds: 999_999_999, mode: m.mode), observation: old.observation)
        }
        XCTAssertEqual(tree.entries.mappedRecordRows, 800 - 128)
        let last = "/fixture/file-000384.docx"
        tree.entries[last] = tree.entries[path]
        XCTAssertEqual(tree.entries.mappedRecordRows, 800 - 256, "129 modified slots bound a page's sparse overlay")
        XCTAssertEqual(tree.entries[path]?.observation, observation)
        XCTAssertEqual(observed.entries[path]?.metadata, before.metadata)
        XCTAssertEqual(observed.entries[path]?.observation, observation)
        _ = try tree.entries.restoreIdentity(nil, at: path)
        XCTAssertNil(tree.entries[path]?.observation)
        let oldFile = try PersistentIndexStore(directory: directory).status().segment
        _ = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(oldFile).path))
        XCTAssertEqual(original.entries[path]?.metadata, before.metadata)
        XCTAssertEqual(observed.entries[path]?.observation, observation)
    }
    func testDeletedMappedSlotsAreReusedWithoutOldMetadataOrObservations() throws {
        let (_, _, original) = try fixture(800)
        var tree = original
        let path = "/fixture/file-000010.docx", replacement = "/fixture/replacement"
        let id = try XCTUnwrap(tree.entries.localNode(at: path)), entry = try XCTUnwrap(tree.entries[path])
        tree.entries[path] = nil
        XCTAssertEqual(tree.entries.mappedRecordRows, 799)
        let m = entry.metadata
        tree.entries[replacement] = TreeEntry(kind: 7, metadata: EntryMetadata(device: m.device, inode: 99999, size: 123456,
            modificationSeconds: 12, modificationNanoseconds: 0, mode: m.mode))
        XCTAssertEqual(tree.entries.localNode(at: replacement), id)
        XCTAssertEqual(tree.entries[replacement]?.metadata.inode, 99999)
        XCTAssertNil(tree.entries[replacement]?.observation)
        XCTAssertNil(tree.entries[path]); XCTAssertNotNil(original.entries[path])
        XCTAssertEqual(tree.entries.mappedRecordRows, 799)
        try tree.entries.validateHierarchy()
    }
    func testMetadataFastPathMatchesRecordsAcrossAllOverlayBitmapWords() throws {
        let (_, _, original) = try fixture(800)
        var tree = original
        let slots = [0, 63, 64, 127, 128, 191, 192, 255]
        for slot in slots {
            let path = "/fixture/file-\(String(format: "%06d", 255 + slot)).docx"
            let old = try XCTUnwrap(tree.entries[path]), m = old.metadata
            tree.entries[path] = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: UInt64.max - UInt64(slot), modificationSeconds: Int64.min + Int64(slot),
                modificationNanoseconds: UInt32(slot), mode: m.mode))
        }
        let page = try XCTUnwrap(tree.entries.recordPage(1)), old = try XCTUnwrap(original.entries.recordPage(1))
        for row in 0..<256 {
            XCTAssertEqual(page.metadata(at: row), page[row].metadata)
            if slots.contains(row) { XCTAssertNotEqual(page.metadata(at: row), old.metadata(at: row)) }
            else { XCTAssertEqual(page.metadata(at: row), old.metadata(at: row)) }
        }
        XCTAssertEqual(tree.entries.mappedRecordRows, 800 - slots.count)
        // Batches can be sparse, reversed or repeatedly cross record pages.
        let localNodes: [UInt32] = [1, 257, 320, 512, 800, 2, 257, 319, 448, 449]
        let entries = try PageEntries(nodes: localNodes, table: tree.entries)
        let order = [UInt64(9), 1, 0, 7, 8, 4, 3, 2, 5, 6]
        var observed: [EntryMetadata] = []
        entries.forEachMetadata(order[...]) { _, m in observed.append(m) }
        XCTAssertEqual(observed, order.map { entries[Int($0)].metadata })
        let owned = PageEntries(Array(entries)); observed = []
        owned.forEachMetadata(order[2..<8]) { _, m in observed.append(m) }
        XCTAssertEqual(observed, order[2..<8].map { owned[Int($0)].metadata })
        enum Stop: Error { case requested }
        var seen = 0
        XCTAssertThrowsError(try entries.forEachMetadata(order[...]) { _, _ in
            seen += 1; if seen == 3 { throw Stop.requested }
        })
        XCTAssertEqual(seen, 3)
    }
}
