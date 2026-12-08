import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class VerifiedIdentityUpdateTests: XCTestCase {
    private final class Counter { var paths = 0 }
    private struct CountedBatch: DeltaBatch {
        let base: CoordinateDeltaBatch
        let counter: Counter
        var startIndex: Int { 0 }
        var endIndex: Int { base.count }
        subscript(index: Int) -> DeltaChange { base[index] }
        func entry(at index: Int) -> TreeEntry? { base.entry(at: index) }
        func fullPath(at index: Int, root: String) -> String {
            counter.paths += 1
            return base.fullPath(at: index, root: root)
        }
        func validPath(at index: Int) -> Bool { base.validPath(at: index) }
        func relativePathByteCount(at index: Int) -> Int { base.relativePathByteCount(at: index) }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    private func entry(_ inode: UInt64, size: UInt64 = 1, directory: Bool = false) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 100, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: 1))
    }
    private func fixture() throws -> (IncrementalTree, EntryIdentities) {
        var names = SnapshotBuilder(), parents: [UInt32] = [], records: [TreeEntry] = []
        try names.append(name: "dir", kind: 1); parents.append(.max); records.append(entry(1, directory: true))
        for i in 0..<40 {
            try names.append(name: "file-\(i)", kind: 3); parents.append(0); records.append(entry(UInt64(i + 2)))
        }
        try names.append(name: "é.txt", kind: 3); parents.append(.max); records.append(entry(999))
        let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: parents, metadata: records.map(\.metadata), observations: records.map { $0.observation! })
        let tree = IncrementalTree(scan, storage: "/storage")
        return (tree, try EntryIdentities(pages: PagedFileIndexSnapshot.build(tree), entries: tree.entries))
    }
    private func reference(_ old: IncrementalTree, _ new: IncrementalTree) -> [DeltaChange] {
        DeltaSegment.reconciliationChanges(from: old, to: new, touching: Set(old.entries.keys).union(new.entries.keys))
    }
    private func same(_ actual: EntryIdentities, _ expected: EntryIdentities, _ tree: IncrementalTree) {
        XCTAssertEqual(actual.session, expected.session); XCTAssertEqual(actual.nextID, expected.nextID)
        for (path, _) in tree.entries {
            let id = expected.identity(at: path)
            XCTAssertEqual(actual.identity(at: path), id)
            if let id { XCTAssertEqual(actual.path(for: id).map { Data($0.utf8) }, expected.path(for: id).map { Data($0.utf8) }) }
        }
    }
    func testExactViewsAvoidPathLookupAndMatchArrayAcrossMoveAndRecycledSlots() throws {
        let (old, ids) = try fixture()
        var new = old
        new.entries["/fixture/dir/file-0"] = entry(2, size: 99)
        new.entries["/fixture/dir/file-1"] = nil
        new.entries["/fixture/dir/new"] = entry(900)
        try new.entries.moveSubtree(from: "/fixture/dir", to: "/fixture/moved")
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: new.entries)
        XCTAssertNotNil(coordinate.verifiedLocalNodes(before: ids.entryTable, after: new.entries))
        let count = Counter(), batch = CountedBatch(base: coordinate, counter: count)
        let actual = try ids.applying(batch, root: old.root, entries: new.entries)
        let expected = try ids.applying(reference(old, new), root: old.root, entries: new.entries)
        same(actual, expected, new)
        XCTAssertEqual(count.paths, 0, "verified identity updates should consume local coordinates directly")
        XCTAssertNotNil(ids.identity(at: "/fixture/dir/file-1"), "original identity view remains pinned")
        let wrapped = ReconciliationDeltaBatch.coordinates(coordinate)
        XCTAssertNotNil(wrapped.verifiedLocalNodes(before: ids.entryTable, after: new.entries))
        same(try ids.applying(wrapped, root: old.root, entries: new.entries), expected, new)
    }
    func testStaleAfterViewAndAlternateRootUseOriginalPathRoute() throws {
        let (old, ids) = try fixture()
        var new = old
        new.entries["/fixture/dir/file-0"] = entry(2, size: 99)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: new.entries)
        var later = new
        later.entries["/fixture/dir/file-0"] = entry(2, size: 101)
        let count = Counter(), batch = CountedBatch(base: coordinate, counter: count)
        XCTAssertNil(batch.verifiedLocalNodes(before: ids.entryTable, after: later.entries))
        let actual = try ids.applying(batch, root: old.root, entries: later.entries)
        let expected = try ids.applying(reference(old, new), root: old.root, entries: later.entries)
        same(actual, expected, later)
        XCTAssertGreaterThan(count.paths, 0)
        count.paths = 0
        XCTAssertThrowsError(try ids.applying(batch, root: "/other", entries: new.entries))
        XCTAssertGreaterThan(count.paths, 0, "root-relative compatibility must not accidentally use exact-root hints")
    }
    func testCanonicalAliasFallbackRetainsPathSemantics() throws {
        let (old, ids) = try fixture()
        var new = old
        new.entries["/fixture/é.txt"] = nil
        new.entries["/fixture/e\u{301}.txt"] = entry(1000)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: new.entries)
        XCTAssertTrue(coordinate.usesPathFallback)
        let count = Counter(), batch = CountedBatch(base: coordinate, counter: count)
        let actual = try ids.applying(batch, root: old.root, entries: new.entries)
        let expected = try ids.applying(reference(old, new), root: old.root, entries: new.entries)
        same(actual, expected, new)
        XCTAssertGreaterThan(count.paths, 0)
    }
    func testMappedRecoveryWitnessSurvivesCommitAndReopenWithoutChangingHeldView() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-verified-ids-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (initial, initialIDs) = try fixture()
        _ = try writer.commitMapped(pages: PagedFileIndexSnapshot.build(initial), identities: initialIDs,
            root: initial.root, coverage: initial.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil)
        let store = PersistentIndexStore(directory: directory)
        let restored = try store.loadTree()
        let held = try XCTUnwrap(restored.mappedSnapshot)
        let oldIDs = try XCTUnwrap(held.identities)
        XCTAssertGreaterThan(restored.tree.entries.mappedRecordRows, 0)
        XCTAssertTrue(oldIDs.entryTable.sameStorageView(as: restored.tree.entries))
        let deleted = try XCTUnwrap(oldIDs.identity(at: "/fixture/dir/file-1"))
        let moved = try XCTUnwrap(oldIDs.identity(at: "/fixture/dir/file-2"))
        var new = restored.tree
        new.entries["/fixture/dir/file-0"] = entry(2, size: 55)
        new.entries["/fixture/dir/file-1"] = nil
        new.entries["/fixture/dir/new"] = entry(700)
        try new.entries.moveSubtree(from: "/fixture/dir", to: "/fixture/moved")
        let coordinate = try CoordinateDeltaBatch(from: restored.tree.entries, to: new.entries)
        let count = Counter(), counted = CountedBatch(base: coordinate, counter: count)
        XCTAssertNotNil(coordinate.verifiedLocalNodes(before: oldIDs.entryTable, after: new.entries))
        let direct = try oldIDs.applying(counted, root: new.root, entries: new.entries)
        XCTAssertEqual(count.paths, 0)
        let expected = try oldIDs.applying(reference(restored.tree, new), root: new.root, entries: new.entries)
        same(direct, expected, new)
        let published = try writer.commitPaged(previous: held, replacement: new, changes: coordinate, token: writer.nextToken())
        same(try XCTUnwrap(published.identities), expected, new)
        let reopened = try store.loadTree()
        same(try XCTUnwrap(reopened.mappedSnapshot?.identities), expected, new)
        XCTAssertNil(reopened.mappedSnapshot?.path(for: deleted))
        XCTAssertEqual(reopened.mappedSnapshot?.path(for: moved), "/fixture/moved/file-2")
        XCTAssertEqual(held.path(for: deleted), "/fixture/dir/file-1")
        XCTAssertEqual(held.path(for: moved), "/fixture/dir/file-2")
        XCTAssertTrue(oldIDs.entryTable.sameStorageView(as: restored.tree.entries))
    }
}
