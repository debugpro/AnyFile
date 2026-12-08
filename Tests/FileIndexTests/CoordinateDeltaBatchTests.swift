import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class CoordinateDeltaBatchTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false, size: UInt64 = 10) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3,
            metadata: EntryMetadata(device: 1, inode: inode, size: size, modificationSeconds: 2,
                modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 100, birthNanoseconds: 4, generation: 1, type: mode & 0o170000), links: 1))
    }
    private func scan() throws -> ScannedIndex {
        var builder = SnapshotBuilder()
        try builder.append(name: "folder", kind: 1)
        var records = [entry(1, directory: true)], parents: [UInt32] = [.max]
        for index in 0..<8300 {
            try builder.append(name: String(format: "file-%05d.txt", index), kind: 3)
            records.append(entry(UInt64(index + 2))); parents.append(0)
        }
        for (index, name) in ["\u{301}leading.txt", "中文😀.txt", "é.txt", "e\u{301}.txt"].enumerated() {
            try builder.append(name: name, kind: 3)
            records.append(entry(UInt64(records.count + 1))); parents.append(index == 3 ? 0 : .max)
        }
        return ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: records.map(\.metadata),
            observations: records.map { $0.observation! })
    }
    private func assertSame(_ batch: some DeltaBatch, _ expected: [DeltaChange],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(batch.count, expected.count, file: file, line: line)
        for (value, reference) in zip(batch, expected) {
            XCTAssertEqual(Array(value.relativePath.utf8), Array(reference.relativePath.utf8), file: file, line: line)
            XCTAssertTrue(observedEqual(value.entry, reference.entry), file: file, line: line)
        }
    }
    func testRootRelativeBytesAndWideDeepCanonicalOrderAgainstCallbackOracle() throws {
        for root in ["/", "/路径/é", "/路径/e\u{301}"] {
            let empty = ScannedIndex(root: root, startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
                search: SnapshotBuilder().finish(), parents: [], metadata: [])
            var old = IncrementalTree(empty, storage: "/storage")
            let prefix = root == "/" ? "/" : root + "/"
            for (i, name) in ["a", "a.b", "a/child", "a-/file", "中文/\u{301}leading", "é.txt"].enumerated() {
                old.entries[prefix + name] = entry(UInt64(i + 1), directory: name == "a")
            }
            var deep = "deep"
            for i in 0..<260 {
                old.entries[prefix + deep] = entry(UInt64(1000 + i), directory: true)
                deep += "/level"
            }
            var cursor = old.entries.makeCanonicalCursor(), actual: [String] = [], expected: [String] = []
            old.entries.forEachCanonicalNode { _, path, _ in expected.append(path) }
            while let row = cursor.next() { actual.append(row.path) }
            XCTAssertEqual(actual.map { Data($0.utf8) }, expected.map { Data($0.utf8) })
            var next = old
            next.entries[prefix + "a.b"] = entry(90, size: 12)
            next.entries.removeValue(forKey: prefix + "é.txt")
            next.entries[prefix + "new/\u{301}字"] = entry(91)
            let batch = try CoordinateDeltaBatch(from: old.entries, to: next.entries)
            let touched = Set(old.entries.keys).union(next.entries.keys)
            assertSame(batch, DeltaSegment.reconciliationChanges(from: old, to: next, touching: touched))
            for i in batch.indices {
                XCTAssertTrue(batch.validPath(at: i))
                XCTAssertEqual(batch.relativePathByteCount(at: i), batch[i].relativePath.utf8.count)
                XCTAssertEqual(Data(batch.fullPath(at: i, root: "/other").utf8),
                               Data(("/other/" + batch[i].relativePath).utf8))
            }
        }
    }
    func testCursorPinsCanonicalOrderAndBatchPinsRecycledCoordinates() throws {
        var old = IncrementalTree(try scan(), storage: "/storage")
        var expected: [String] = []
        old.entries.forEachCanonicalNode { _, path, _ in expected.append(path) }
        var cursor = old.entries.makeCanonicalCursor()
        var next = old
        next.entries.removeValue(forKey: "/fixture/é.txt")
        next.entries["/fixture/e\u{301}.txt"] = entry(90000, size: 81)
        next.entries.removeValue(forKey: "/fixture/folder/file-00001.txt")
        next.entries["/fixture/folder/reused.txt"] = entry(90001)
        try next.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/a.b")
        let touched = Set(old.entries.keys).union(next.entries.keys)
        let reference = DeltaSegment.reconciliationChanges(from: old, to: next, touching: touched)
        let batch = try CoordinateDeltaBatch(from: old.entries, to: next.entries)
        assertSame(batch, reference)
        XCTAssertTrue(batch.usesPathFallback, "Changed raw canonical spelling retains the established path route")
        XCTAssertEqual(batch.coordinateBytes, reference.count * 4)
        for i in batch.indices {
            XCTAssertTrue(batch.validPath(at: i))
            XCTAssertEqual(batch.relativePathByteCount(at: i), batch[i].relativePath.utf8.count)
        }
        old.entries["/fixture/later-old.txt"] = entry(90002)
        next.entries["/fixture/a.b/later-new.txt"] = entry(90003)
        assertSame(batch, reference)
        var actual: [String] = []
        while let row = cursor.next() { actual.append(row.path) }
        XCTAssertEqual(actual.map { Data($0.utf8) }, expected.map { Data($0.utf8) })
        XCTAssertThrowsError(try CoordinateDeltaBatch(from: old.entries,
            to: IncrementalTree(try scan(), storage: "/storage").entries))
    }

    func testReconciliationCanAvoidChangedPathCaptureWithExactCoordinateDiff() throws {
        let source = try scan(), old = IncrementalTree(source, storage: "/storage")
        var metadata = Array(source.metadata)
        for row in stride(from: 0, to: metadata.count, by: 2) {
            let m = metadata[row]
            metadata[row] = EntryMetadata(device: m.device, inode: m.inode, size: m.size + 5,
                modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds, mode: m.mode)
        }
        let changed = ScannedIndex(root: source.root, startedAt: Date(), completedAt: Date(),
            coverage: source.coverage, search: source.search, parents: source.parents,
            metadata: metadata, observations: source.observations.map { Array($0) })
        let standard = try IncrementalTree(reconciling: .full(changed), previous: old)
        let compact = try IncrementalTree(reconciling: .full(changed), previous: old, captureChangedPaths: false)
        XCTAssertEqual(compact.entries, standard.entries)
        XCTAssertTrue(compact.changedPaths.isEmpty)
        XCTAssertFalse(standard.changedPaths.isEmpty)
        let reference = DeltaSegment.reconciliationChanges(from: old, to: standard, touching: standard.changedPaths)
        assertSame(try CoordinateDeltaBatch(from: old.entries, to: compact.entries), reference)
    }
    func testMappedBatchMatchesArrayThroughPagesIdentitiesCommitFailureAndReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("em-borrowed-batch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let scanned = try scan(), initial = IncrementalTree(scanned, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(initial)
        let ids = try EntryIdentities(pages: pages, entries: initial.entries)
        let durable = try writer.commitMapped(pages: pages, identities: ids, root: initial.root,
            coverage: initial.coverage, token: scanned.search.token, startedAt: Date(), recovery: nil)
        let previous = try XCTUnwrap(durable.mappedSnapshot)
        let old = try PersistentIndexStore(directory: directory).loadTree().tree
        XCTAssertGreaterThan(old.entries.mappedRecordRows, 0)
        var next = old
        next.entries.removeValue(forKey: "/fixture/folder/file-00001.txt")
        next.entries["/fixture/folder/file-00002.txt"] = entry(4, size: 123)
        try next.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/moved")
        next.entries["/fixture/new.txt"] = entry(99999)
        let touched = Set(old.entries.keys).union(next.entries.keys)
        let reference = DeltaSegment.reconciliationChanges(from: old, to: next, touching: touched)
        let batch = try CoordinateDeltaBatch(from: old.entries, to: next.entries)
        assertSame(batch, reference)
        let expectedIDs = try previous.identities!.applying(reference, root: next.root, entries: next.entries)
        let expectedPages = try previous.applying(reference, root: next.root, entries: next.entries)
        enum Injected: Error { case failure }
        XCTAssertThrowsError(try writer.commitPaged(previous: previous, replacement: next, changes: batch,
            token: writer.nextToken()) { if $0 == .beforeCommit { throw Injected.failure } })
        XCTAssertEqual(try PersistentIndexStore(directory: directory).status().token, previous.manifest.token)
        let committed = try writer.commitPaged(previous: previous, replacement: next, changes: batch,
            token: writer.nextToken())
        let restored = try XCTUnwrap(PersistentIndexStore(directory: directory).loadTree().mappedSnapshot)
        XCTAssertEqual(committed.count, next.entries.count); XCTAssertEqual(restored.count, committed.count)
        XCTAssertEqual(committed.pages.count, expectedPages.pages.count)
        for (actual, expected) in zip(committed.pages, expectedPages.pages) {
            XCTAssertEqual(Array(actual.paths).map { Data($0.utf8) }, Array(expected.paths).map { Data($0.utf8) })
            XCTAssertEqual(Array(actual.entries), Array(expected.entries))
        }
        for (path, record) in next.entries {
            XCTAssertTrue(observedEqual(committed.entry(atPath: path), record))
            XCTAssertTrue(observedEqual(restored.entry(atPath: path), record))
            XCTAssertEqual(committed.identities?.identity(at: path), expectedIDs.identity(at: path))
            XCTAssertEqual(restored.identities?.identity(at: path), expectedIDs.identity(at: path))
        }
        XCTAssertNotNil(previous.entry(atPath: "/fixture/folder/file-00001.txt"))
        XCTAssertNil(previous.entry(atPath: "/fixture/new.txt"))
        // The original unchanged rows remain backed by the old mapping even
        // after failed and successful writes and an independent replay.
        XCTAssertEqual(previous.entry(atPath: "/fixture/folder/file-00002.txt")?.metadata.size, 10)
    }
}
