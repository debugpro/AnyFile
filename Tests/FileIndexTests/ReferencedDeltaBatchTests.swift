import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class ReferencedDeltaBatchTests: XCTestCase {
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
    func testSharedPathsKeepByteSpellingAndRootRelativeCompatibility() throws {
        for root in ["/", "/路径/é", "/路径/e\u{301}"] {
            let builder = SnapshotBuilder()
            let scanned = ScannedIndex(root: root, startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
                search: builder.finish(), parents: [], metadata: [])
            var tree = IncrementalTree(scanned, storage: "/storage")
            let prefix = root == "/" ? "/" : root + "/"
            let names = ["\u{301}leading.txt", "中文😀.txt", "...", "missing"]
            for (index, name) in names.dropLast().enumerated() { tree.entries[prefix + name] = entry(UInt64(index + 1)) }
            let batch = ReferencedDeltaBatch(sortedFullPaths: names.map { prefix + $0 }, entries: tree.entries)
            for index in names.indices {
                XCTAssertEqual(Data(batch[index].relativePath.utf8), Data(names[index].utf8))
                XCTAssertEqual(Data(batch.fullPath(at: index, root: root).utf8), Data((prefix + names[index]).utf8))
                XCTAssertEqual(Data(batch.fullPath(at: index, root: "/other").utf8), Data(("/other/" + names[index]).utf8))
                XCTAssertEqual(batch.relativePathByteCount(at: index), names[index].utf8.count)
                XCTAssertTrue(batch.validPath(at: index))
                XCTAssertTrue(observedEqual(batch.entry(at: index), tree.entries[prefix + names[index]]))
            }
            XCTAssertNil(batch.entry(at: names.count - 1))
        }
    }
    func testRelativeByteValidationHandlesSlashBeforeCombiningScalars() throws {
        let valid = ["a", "a/b", "...", ".hidden", "a/\u{301}child", "\u{301}name/child", "\u{301}x"]
        let invalid = ["", "/a", "a/", "a//b", ".", "..", "a/./b", "a/../b", "a\0b",
            "a/\u{301}x/..", "a/\u{301}x//b"]
        let tree = IncrementalTree(try scan(), storage: "/storage")
        for (names, expected) in [(valid, true), (invalid, false)] {
            let batch = ReferencedDeltaBatch(sortedFullPaths: names.map { "/fixture/" + $0 }, entries: tree.entries)
            for index in names.indices {
                XCTAssertEqual(DeltaSegment.validPath(names[index]), expected, names[index])
                XCTAssertEqual(batch.validPath(at: index), expected, names[index])
                XCTAssertEqual(batch.relativePathByteCount(at: index), names[index].utf8.count)
            }
        }
    }
    func testBorrowedBatchPinsRecordsAcrossLaterMutationAndCoordinateReuse() throws {
        var tree = IncrementalTree(try scan(), storage: "/storage")
        let paths = tree.entries.keys.sorted(by: recoveryPathPrecedes)
        let batch = ReferencedDeltaBatch(sortedFullPaths: paths, entries: tree.entries)
        let expected = paths.map {
            DeltaChange(relativePath: String(decoding: $0.utf8.dropFirst(9), as: UTF8.self), entry: tree.entries[$0])
        }
        XCTAssertEqual(batch.coordinateBytes, paths.count * 4)
        let path = "/fixture/folder/file-00000.txt"
        tree.entries[path] = entry(2, size: 999)
        tree.entries.removeValue(forKey: "/fixture/folder/file-00001.txt")
        tree.entries["/fixture/new.txt"] = entry(90000)
        try tree.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/moved")
        assertSame(batch, expected)
        // The tree has canonical component lookup semantics. Put NFC/NFD names
        // under different parents and verify each stored spelling is preserved.
        XCTAssertEqual(batch.filter { $0.relativePath.hasSuffix(".txt") }.count, 8304)
        let spellings = batch.map { Data($0.relativePath.utf8) }
        XCTAssertTrue(spellings.contains(Data("é.txt".utf8)))
        XCTAssertTrue(spellings.contains(Data("folder/e\u{301}.txt".utf8)))
        XCTAssertTrue(DeltaSegment.batch(in: tree, paths: []).isEmpty)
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
        let batch = DeltaSegment.reconciliationBatch(from: old, to: next, touching: touched)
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
