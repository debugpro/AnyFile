import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class SparseMappedNodeTests: XCTestCase {
    private func entry(_ id: UInt64, directory: Bool = false) -> TreeEntry {
        TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: id, size: id + 100,
            modificationSeconds: 2000, modificationNanoseconds: 123,
            mode: directory ? 0o040755 : 0o100644))
    }
    private func name(_ id: UInt32) -> String { String(format: "file-%05u.txt", id) }
    private func fixture(_ count: Int, hierarchical: Bool = false) throws -> CompactTreeStorage {
        var builder = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = []
        for row in 0..<count {
            let directory = hierarchical && row % 256 == 0
            let e = entry(UInt64(row + 1), directory: directory)
            try builder.append(name: directory ? String(format: "dir-%05d", row) : name(UInt32(row + 1)), kind: e.kind)
            parents.append(hierarchical && !directory ? UInt32(row / 256 * 256) : .max)
            metadata.append(e.metadata)
        }
        let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: metadata)
        let data = Segment.encode(scan)
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: scan.root,
            startedAt: scan.startedAt, completedAt: scan.completedAt, entryCount: count, coverage: scan.coverage,
            segment: "test", segmentBytes: data.count, normalization: "NFC-lowercase-NFC-v1")
        return try CompactTreeStorage(decoded: Segment.decodeView(ImmutableColumn(Array(data)), manifest: manifest))
    }
    private func assertChildren(_ storage: CompactTreeStorage, parent: UInt32, expected: Set<UInt32>,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let children = storage.children(parent)
        XCTAssertEqual(children.count, expected.count, file: file, line: line)
        XCTAssertEqual(Set(children), expected, file: file, line: line)
        for (index, id) in children.enumerated() {
            let node = try XCTUnwrap(storage[id], file: file, line: line)
            XCTAssertEqual(node.parent, parent, file: file, line: line)
            XCTAssertEqual(node.previous, index == 0 ? 0 : children[index - 1], file: file, line: line)
            XCTAssertEqual(node.next, index + 1 == children.count ? 0 : children[index + 1], file: file, line: line)
        }
    }
    func testSparseEdgesBorrowAllOtherMappedRowsAndPreserveOldViews() throws {
        var storage = try fixture(4096)
        let old = storage
        XCTAssertEqual(storage.ownedNodeBytes, 0)
        storage.move(1, name: "renamed-报告.txt", parent: 0)
        XCTAssertFalse(storage.sameStorageView(as: old))
        XCTAssertLessThan(storage.ownedNodeBytes, 256 * MemoryLayout<CompactTreeStorage.Node>.stride / 8)
        XCTAssertEqual(storage[5]?.nameOffset, UInt32.max)
        XCTAssertEqual(storage.name(5), name(5))
        XCTAssertNotNil(storage.borrowedNameSource(5)); XCTAssertNil(storage.borrowedNameSource(1))
        XCTAssertEqual(storage.find(name: "renamed-报告.txt", parent: 0), 1)
        XCTAssertNil(storage.find(name: name(1), parent: 0))
        XCTAssertEqual(old.find(name: name(1), parent: 0), 1)
        XCTAssertEqual(old.name(1), name(1)); XCTAssertEqual(old.ownedNodeBytes, 0)
        try assertChildren(storage, parent: 0, expected: Set(UInt32(1)...4096))
        try assertChildren(old, parent: 0, expected: Set(UInt32(1)...4096))
    }
    func testBitmapWordBoundariesAndDensePromotionKeepPinnedSparseView() throws {
        var storage = try fixture(512)
        let old = storage
        for id in UInt32(1)...64 { storage.setEntry(nil, at: id) }
        let sparse = storage
        XCTAssertEqual(sparse.ownedNodeBytes, 64 * MemoryLayout<CompactTreeStorage.Node>.stride + 32)
        for id in UInt32(65)...190 { storage.setEntry(nil, at: id) }
        XCTAssertEqual(storage.ownedNodeBytes, 256 * MemoryLayout<CompactTreeStorage.Node>.stride)
        for id in UInt32(1)...512 {
            XCTAssertEqual(storage[id]?.present, id > 190)
            XCTAssertEqual(sparse[id]?.present, id > 64)
            XCTAssertEqual(old[id]?.present, true)
            XCTAssertEqual(storage.name(id), name(id)); XCTAssertEqual(sparse.name(id), name(id))
            if id > 190 { XCTAssertEqual(storage.entry(at: id), entry(UInt64(id))) }
        }
        var present = Set<UInt32>(); storage.forEachPresentNode { present.insert($0) }
        XCTAssertEqual(present, Set(UInt32(191)...512))
        XCTAssertEqual(storage.count, 322); XCTAssertEqual(sparse.count, 448); XCTAssertEqual(old.count, 512)
    }
    func testDeletedOverridesNeverReviveBaseNamesAndReusedSlotsHaveOwnedBytes() throws {
        var storage = try fixture(1024)
        let old = storage
        let removed: [UInt32] = [1, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255, 256, 257, 511, 512, 513, 1024]
        for id in removed { storage.setEntry(nil, at: id); storage.removeLeaf(id) }
        let deleted = storage
        for (index, expected) in removed.reversed().enumerated() {
            let n = "é-复用-\(index).txt", id = storage.insert(name: n, entry: entry(UInt64(5000 + index)), parent: 0)
            XCTAssertEqual(id, expected); XCTAssertNil(storage.borrowedNameSource(id))
            XCTAssertEqual(storage.find(name: "e\u{301}-复用-\(index).txt", parent: 0), id)
            XCTAssertEqual(Array(storage.name(id).utf8), Array(n.utf8))
        }
        for id in removed {
            XCTAssertNil(deleted[id]); XCTAssertNil(deleted.find(name: name(id), parent: 0))
            XCTAssertEqual(old.name(id), name(id)); XCTAssertEqual(old.find(name: name(id), parent: 0), id)
        }
        try assertChildren(storage, parent: 0, expected: Set(UInt32(1)...1024))
        XCTAssertEqual(storage.count, 1024); XCTAssertEqual(deleted.count, 1024 - removed.count)
    }
    func testScatteredParentEditsStaySparseAcrossPagesAndForks() throws {
        var storage = try fixture(8192, hierarchical: true)
        let old = storage
        let parents = stride(from: UInt32(1), to: 8192, by: 256).map { $0 }
        var inserted: [UInt32] = []
        for parent in parents {
            inserted.append(storage.insert(name: "新建-\(parent).txt", entry: entry(UInt64(10000 + parent)), parent: parent))
        }
        let fork = storage
        XCTAssertLessThan(storage.ownedNodeBytes, 33 * 256 * MemoryLayout<CompactTreeStorage.Node>.stride / 4)
        for (index, parent) in parents.enumerated() {
            let original = Set((parent + 1)...(parent + 255))
            try assertChildren(old, parent: parent, expected: original)
            try assertChildren(fork, parent: parent, expected: original.union([inserted[index]]))
            if parent != parents[0] { storage.move(inserted[index], name: "moved-\(parent).txt", parent: parents[0]) }
        }
        for (index, parent) in parents.enumerated() {
            XCTAssertEqual(fork.find(name: "新建-\(parent).txt", parent: parent), inserted[index])
            if index != 0 { XCTAssertNil(storage.find(name: "新建-\(parent).txt", parent: parent)) }
        }
        var ids = Set<UInt32>(); storage.forEachPresentNode { ids.insert($0) }
        XCTAssertEqual(ids.count, 8192 + parents.count)
        XCTAssertEqual(storage.count, ids.count); XCTAssertEqual(old.count, 8192)
    }
    func testSparseRenameArenaCompactsAndCompleteDeletionKeepsOldSnapshot() throws {
        var storage = try fixture(512)
        let old = storage
        for i in 0..<1000 { storage.move(127, name: "a-long-renamed-中文-é-\(i).txt", parent: 0) }
        XCTAssertLessThan(storage.nameBytes, 8192)
        XCTAssertEqual(old.name(127), name(127))
        for id in UInt32(1)...512 { storage.setEntry(nil, at: id); storage.removeLeaf(id) }
        XCTAssertEqual(storage.count, 0); XCTAssertEqual(storage.children(0), [])
        var ids: [UInt32] = []; storage.forEachPresentNode { ids.append($0) }; XCTAssertEqual(ids, [])
        for id in UInt32(1)...512 { XCTAssertNil(storage[id]); XCTAssertNil(storage.find(name: name(id), parent: 0)) }
        let reused = storage.insert(name: "reused.txt", entry: entry(90000), parent: 0)
        XCTAssertEqual(reused, 512); XCTAssertEqual(storage.name(reused), "reused.txt")
        XCTAssertNil(storage.borrowedNameSource(reused)); XCTAssertEqual(old.count, 512)
        try assertChildren(old, parent: 0, expected: Set(UInt32(1)...512))
    }
}
