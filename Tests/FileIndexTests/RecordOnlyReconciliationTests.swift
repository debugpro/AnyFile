import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class RecordOnlyReconciliationTests: XCTestCase {
    private func entry(_ inode: UInt64, size: UInt64 = 1, kind: UInt8 = 3,
                       birth: Int64 = 100, links: UInt16 = 1) -> TreeEntry {
        let mode: UInt32 = kind == 1 ? 0o040755 : kind == 2 ? 0o120777 : 0o100644
        return TreeEntry(kind: kind, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: birth, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: links))
    }
    private func fixture(root: String = "/fixture", count: Int = 8300) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        let date = Date(), token = SnapshotToken()
        let scan = ScannedIndex(root: root, startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: SnapshotBuilder().finish(token: token), parents: [], metadata: [])
        var tree = IncrementalTree(scan, storage: "/index-storage")
        let prefix = root == "/" ? "/" : root + "/"
        tree.entries[prefix + "dir"] = entry(1, kind: 1)
        tree.entries[prefix + "empty"] = entry(2, kind: 1)
        for i in 0..<count { tree.entries[prefix + "dir/file-\(i).txt"] = entry(UInt64(i + 10)) }
        for (i, name) in ["é.txt", "dir/e\u{301}.txt", "\u{301}leading.txt", "中文-🧑‍💻.txt"].enumerated() {
            tree.entries[prefix + name] = entry(UInt64(100000 + i))
        }
        let manifest = IndexManifest(formatVersion: 1, token: token, root: root, startedAt: date,
            completedAt: date, entryCount: tree.entries.count, coverage: ScanCoverage(),
            segment: token.identity.uuidString + ".emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        let initial = try PagedFileIndexSnapshot.initial(manifest: manifest, tree: tree)
        let pages = try initial.pages.map { try $0.rebinding(to: tree.entries) }
        return (tree, PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: initial.memoryUpdate, identities: initial.identities))
    }
    private func referenceScan(_ source: IncrementalTree, reference: EntryTable,
                               edit: (UInt32, TreeEntry) -> TreeEntry = { _, value in value }) throws -> DirectoryScan {
        var builder = ReferencedScanBuilder(reference: reference)
        var rows = [UInt32](repeating: .max, count: source.entries.coordinateLimit), count = 0
        try source.entries.forEachCanonicalNode { id, _, name in
            let parent = try XCTUnwrap(source.entries.parentNode(at: id))
            let value = try XCTUnwrap(source.entries.entry(atNode: UInt64(id)))
            try builder.append(name: name, parent: parent == 0 ? .max : rows[Int(parent)], entry: edit(id, value))
            rows[Int(id)] = UInt32(count); count += 1
        }
        return .referenced(try builder.finish(summary: ScanSummary(root: source.root, startedAt: Date(),
            completedAt: Date(), coverage: source.coverage, count: count, unreadablePaths: [])))
    }
    private func changed(_ old: IncrementalTree) throws -> IncrementalTree {
        let scan = try referenceScan(old, reference: old.entries) { id, value in
            if value.metadata.isDirectory || id % 2 == 0 { return value }
            return self.entry(value.metadata.inode, size: 99,
                kind: id % 7 == 0 ? 2 : value.kind, birth: id % 11 == 0 ? 101 : 100, links: id % 13 == 0 ? 2 : 1)
        }
        return try IncrementalTree(reconciling: scan, previous: old, captureChangedPaths: false)
    }
    private func oracle(_ old: IncrementalTree, _ new: IncrementalTree) -> [DeltaChange] {
        DeltaSegment.reconciliationChanges(from: old, to: new, touching: Set(old.entries.keys).union(new.entries.keys))
    }
    private func assertSame(_ actual: some DeltaBatch, _ expected: [DeltaChange],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (a, b) in zip(actual, expected) {
            XCTAssertEqual(Data(a.relativePath.utf8), Data(b.relativePath.utf8), file: file, line: line)
            XCTAssertTrue(observedEqual(a.entry, b.entry), file: file, line: line)
        }
    }
    private func batch(_ old: IncrementalTree, _ new: IncrementalTree, _ snapshot: PagedFileIndexSnapshot) throws -> ReconciliationDeltaBatch {
        try ReconciliationDeltaBatch.make(from: old, to: new, previous: snapshot, coordinatePlan: true, touching: new.changedPaths)
    }
    func testDenseRecordOnlyRowsMatchIndependentArrayAndFullCoordinateOracles() throws {
        let (old, snapshot) = try fixture()
        let next = try changed(old), selected = try batch(old, next, snapshot)
        XCTAssertTrue(selected.usedRecordHint, "the production factory must use the optimized route")
        assertSame(selected, oracle(old, next))
        let full = try CoordinateDeltaBatch(from: old.entries, to: next.entries)
        assertSame(selected, Array(full))
        XCTAssertNotNil(selected.verifiedLocalNodes(before: old.entries, after: next.entries))
        let direct = try XCTUnwrap(snapshot.identities).applying(selected, root: old.root, entries: next.entries)
        let reference = try XCTUnwrap(snapshot.identities).applying(oracle(old, next), root: old.root, entries: next.entries)
        for path in next.entries.keys { XCTAssertEqual(direct.identity(at: path), reference.identity(at: path)) }
        XCTAssertEqual(snapshot.count, old.entries.count)
    }
    func testUnicodeRootsAndRawNamesRemainExact() throws {
        for root in ["/", "/路径/é", "/路径/e\u{301}"] {
            let (old, snapshot) = try fixture(root: root, count: 200)
            let next = try changed(old), selected = try batch(old, next, snapshot)
            XCTAssertTrue(selected.usedRecordHint)
            assertSame(selected, oracle(old, next))
        }
    }
    func testCreatesDeletesMovesAndDirectoryTypeChangesUseCompleteFallback() throws {
        let (old, snapshot) = try fixture(count: 200)
        var create = old; create.entries["/fixture/new.txt"] = entry(200000)
        var remove = old; remove.entries["/fixture/dir/file-0.txt"] = nil
        var move = old; try move.entries.moveSubtree(from: "/fixture/dir", to: "/fixture/moved")
        var type = old; type.entries["/fixture/empty"] = entry(2, kind: 3)
        for source in [create, remove, move, type] {
            let scan = try referenceScan(source, reference: old.entries)
            let next = try IncrementalTree(reconciling: scan, previous: old, captureChangedPaths: false)
            let selected = try batch(old, next, snapshot)
            XCTAssertFalse(selected.usedRecordHint)
            assertSame(selected, oracle(old, next))
        }
    }
    func testLaterMutationAndDiscardInvalidateCapturedHintWithoutLosingChanges() throws {
        let (old, snapshot) = try fixture(count: 200)
        let next = try changed(old)
        var edited = next
        edited.entries["/fixture/dir/file-0.txt"] = entry(10, size: 777)
        XCTAssertFalse(try batch(old, edited, snapshot).usedRecordHint)
        assertSame(try batch(old, edited, snapshot), oracle(old, edited))
        var recycled = next
        recycled.entries["/fixture/dir/file-0.txt"] = nil
        recycled.entries["/fixture/dir/file-0.txt"] = entry(900000)
        XCTAssertFalse(try batch(old, recycled, snapshot).usedRecordHint)
        assertSame(try batch(old, recycled, snapshot), oracle(old, recycled))
        var discarded = next; discarded.discardCommittedChanges()
        XCTAssertNil(discarded.recordReconciliationHint)
        XCTAssertFalse(try batch(old, discarded, snapshot).usedRecordHint)
        assertSame(try batch(old, discarded, snapshot), oracle(old, discarded))
    }
    func testUnboundRowsAndDifferentBeforeViewUseCompleteFallback() throws {
        let (old, snapshot) = try fixture(count: 200)
        let next = try changed(old)
        let unbound = try snapshot.pages.map { try FilePage(paths: Array($0.paths), entries: Array($0.entries)) }
        let noCoordinates = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: unbound,
            memoryUpdate: snapshot.memoryUpdate, identities: snapshot.identities)
        XCTAssertFalse(try batch(old, next, noCoordinates).usedRecordHint)
        assertSame(try batch(old, next, noCoordinates), oracle(old, next))
        var different = old.entries
        different["/fixture/dir/file-0.txt"] = entry(10, size: 333)
        let ids = try XCTUnwrap(snapshot.identities).rebindingRecords(to: different)
        let stale = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: snapshot.pages,
            memoryUpdate: snapshot.memoryUpdate, identities: ids)
        XCTAssertFalse(try batch(old, next, stale).usedRecordHint)
        assertSame(try batch(old, next, stale), oracle(old, next))
    }
    func testCanonicalAliasAfterCaptureFallsBackAndKeepsOriginalByteSemantics() throws {
        let (old, snapshot) = try fixture(count: 200)
        var next = try changed(old)
        next.entries["/fixture/é.txt"] = nil
        next.entries["/fixture/e\u{301}.txt"] = entry(800000)
        let selected = try batch(old, next, snapshot)
        XCTAssertFalse(selected.usedRecordHint)
        assertSame(selected, oracle(old, next))
    }
    func testRealLateMetadataRefreshDropsHintAndIncludesBothScannedAndLateChanges() throws {
        let manager = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/anyfile-record-refresh-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), db = base.appendingPathComponent("index")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        for i in 0..<100 { try Data([1]).write(to: root.appendingPathComponent("file-\(i).txt")) }
        let original = try DirectoryIndexer.scan(root: root.path, excluding: db.path, limit: 1000,
            strict: true, token: SnapshotToken())
        let old = IncrementalTree(original, storage: db.path)
        let manifest = IndexManifest(formatVersion: 1, token: original.search.token, root: root.path,
            startedAt: original.startedAt, completedAt: original.completedAt, entryCount: old.entries.count,
            coverage: old.coverage, segment: "fixture.emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        let initial = try PagedFileIndexSnapshot.initial(manifest: manifest, tree: old)
        let pages = try initial.pages.map { try $0.rebinding(to: old.entries) }
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: initial.memoryUpdate, identities: initial.identities)
        for i in stride(from: 0, to: 100, by: 2) {
            try Data([2, 2]).write(to: root.appendingPathComponent("file-\(i).txt"))
        }
        let full = try DirectoryIndexer.scan(root: root.path, excluding: db.path, limit: 1000,
            strict: true, token: SnapshotToken())
        let source = IncrementalTree(full, storage: db.path)
        let scan = try referenceScan(source, reference: old.entries)
        var next = try IncrementalTree(reconciling: scan, previous: old, captureChangedPaths: false)
        XCTAssertTrue(try batch(old, next, snapshot).usedRecordHint)
        let late = root.appendingPathComponent("file-1.txt")
        try Data(repeating: 7, count: 31).write(to: late)
        _ = try next.refresh(paths: [late.path], limit: 1000)
        XCTAssertNil(next.recordReconciliationHint)
        let selected = try batch(old, next, snapshot)
        XCTAssertFalse(selected.usedRecordHint)
        assertSame(selected, oracle(old, next))
        XCTAssertEqual(selected.count, 51)
        XCTAssertEqual(next.entries[late.path]?.metadata.size, 31)
        XCTAssertEqual(next.entries[root.path + "/file-2.txt"]?.metadata.size, 2)
        XCTAssertEqual(old.entries[root.path + "/file-2.txt"]?.metadata.size, 1)
    }
}
