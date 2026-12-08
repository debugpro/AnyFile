import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class DirectTreeCompactionTests: XCTestCase {
    private let root = "/fixture"
    private func entry(_ inode: UInt64, size: UInt64 = 1, directory: Bool = false) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2000, modificationNanoseconds: 123, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 1000, birthNanoseconds: Int64(inode % 1000), generation: 0,
                type: mode & 0o170000), links: directory ? 2 : 1))
    }
    private func tree(_ count: Int, token: SnapshotToken) throws -> IncrementalTree {
        var builder = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = [], observations: [EntryObservation] = []
        for row in 0..<count {
            let e = entry(UInt64(row + 1), size: UInt64(row), directory: row == 0)
            let name = row == 0 ? "folder" : (row % 127 == 0 ? "e\u{301}-报告-\(row).txt" : "file-\(row).txt")
            try builder.append(name: name, kind: e.kind)
            parents.append(row == 0 ? .max : 0); metadata.append(e.metadata); observations.append(e.observation!)
        }
        let now = Date()
        return IncrementalTree(ScannedIndex(root: root, startedAt: now, completedAt: now, coverage: ScanCoverage(),
            search: builder.finish(token: token), parents: parents, metadata: metadata, observations: observations), storage: "/storage")
    }
    private func ownedDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("af-tree-source-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func position() -> RecoveryPosition {
        let b = RootBinding(root: root, device: 1, volumeUUID: "fixture", journalUUID: "fixture",
            mount: "/", relativeRoot: "fixture", object: ObjectObservation(device: 1, inode: 999999,
                birthSeconds: 1, birthNanoseconds: 2, generation: 0, type: 0o040000))
        return RecoveryPosition(binding: b, eventID: 123, lastFullScan: Date(timeIntervalSince1970: 1000))
    }
    private struct Forwarded: DeltaBatch {
        let base: CoordinateDeltaBatch
        var startIndex: Int { 0 }; var endIndex: Int { base.count }
        subscript(index: Int) -> DeltaChange { base[index] }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    func testCoordinateOnlyTraversalMatchesIndependentPathTraversal() throws {
        for root in ["/", self.root] {
            var t = EntryTable(root: root)
            let prefix = root == "/" ? "" : root
            for (i, path) in ["foo", "foo/a", "foo/\u{301}字", "foo.txt", "foo.sibling", "foo.sibling/é", "报告😀", "报告😀/b"].enumerated() {
                t[prefix + "/" + path] = entry(UInt64(i + 1), directory: ["foo", "foo.sibling", "报告😀"].contains(path))
            }
            var expected: [UInt32] = [], actual: [UInt32] = []
            t.forEachCanonicalNode { id, _, _ in expected.append(id) }
            t.forEachCanonicalID { actual.append($0) }
            XCTAssertEqual(actual, expected)
        }
    }
    func testTreeSourceWritesIdenticalBytesWithBoundedColumnBlocks() throws {
        let directory = try ownedDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        for count in [0, 4097] {
            let token = SnapshotToken(), tree = try tree(count, token: token)
            let pages = try PagedFileIndexSnapshot.build(tree)
            var ids = try EntryIdentities(pages: pages, entries: tree.entries); ids.setToken(token)
            let source = try CanonicalTreeMappedSource(entries: tree.entries, identities: ids, token: token)
            let reference = try MappedBaseSourceAdapter(pages: pages, identities: ids, root: root, token: token)
            var total = 0
            try source.forEachSearchColumn { column in
                XCTAssertLessThanOrEqual(column.kinds.count, CanonicalTreeMappedSource.blockRows)
                total += column.kinds.count
            }
            XCTAssertEqual(total, count)
            XCTAssertLessThan(source.translationBytes, (count + tree.entries.coordinateLimit) * 4)
            let a = try MappedBaseFormat.stage(source: source, directory: directory)
            let b = try MappedBaseFormat.stage(source: reference, directory: directory)
            XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: b.url))
            XCTAssertEqual(try MappedBaseFormat.decode(ReadOnlyMapping(url: a.url, expectedBytes: a.byteCount).bytes).count, count)
        }
    }
    func testDirectoryRankAndBlockedOrderWriteExactBytesAcrossInterleavedPathsAndMoves() throws {
        let directory = try ownedDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let token = SnapshotToken()
        var sourceTree = try tree(0, token: token)
        for i in 0..<1100 {
            let folder = root + String(format: "/folder-%04d", i)
            sourceTree.entries[folder] = entry(UInt64(1000000 + i), directory: true)
            sourceTree.entries[folder + ".sibling"] = entry(UInt64(2000000 + i))
            for j in 0..<3 {
                sourceTree.entries[folder + "/" + (j == 0 ? "e\u{301}-报告.txt" : "file-\(j).txt")] = entry(UInt64(3000000 + i * 3 + j))
            }
            if i % 5 == 0 {
                sourceTree.entries[folder + "/file-1.txt"] = nil
                sourceTree.entries[folder + "/reused-😀.txt"] = entry(UInt64(4000000 + i))
            }
        }
        try sourceTree.entries.moveSubtree(from: root + "/folder-0003", to: root + "/folder-1003/moved")
        let pages = try PagedFileIndexSnapshot.build(sourceTree)
        var identities = try EntryIdentities(pages: pages, entries: sourceTree.entries); identities.setToken(token)
        let source = try CanonicalTreeMappedSource(entries: sourceTree.entries, identities: identities, token: token)
        let reference = try MappedBaseSourceAdapter(pages: pages, identities: identities, root: root, token: token)
        let a = try MappedBaseFormat.stage(source: source, directory: directory)
        let b = try MappedBaseFormat.stage(source: reference, directory: directory)
        XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: b.url))
        XCTAssertLessThan(source.translationBytes, (source.count + sourceTree.entries.coordinateLimit) * 4)
        XCTAssertEqual(try MappedBaseFormat.decode(ReadOnlyMapping(url: a.url, expectedBytes: a.byteCount).bytes).count, source.count)
    }
    func testCompleteChangeProofRejectsForwardingWrongRootsAndStaleViews() throws {
        let old = try tree(10, token: SnapshotToken()).entries
        var new = old; new[root + "/folder/new.txt"] = entry(500)
        let changes = try CoordinateDeltaBatch(from: old, to: new)
        XCTAssertTrue(CanonicalTreeMappedSource.hasCompleteChanges(changes, before: old, after: new, root: root))
        XCTAssertTrue(CanonicalTreeMappedSource.hasCompleteChanges(ReconciliationDeltaBatch.coordinates(changes), before: old, after: new, root: root))
        XCTAssertFalse(CanonicalTreeMappedSource.hasCompleteChanges(Forwarded(base: changes), before: old, after: new, root: root))
        XCTAssertFalse(CanonicalTreeMappedSource.hasCompleteChanges(changes, before: old, after: new, root: "/other"))
        var later = new; later[root + "/folder/new.txt"] = entry(500, size: 99)
        XCTAssertFalse(CanonicalTreeMappedSource.hasCompleteChanges(changes, before: old, after: later, root: root))
        let paths = ReferencedDeltaBatch(sortedFullPaths: [root + "/folder/new.txt"], entries: new)
        XCTAssertFalse(CanonicalTreeMappedSource.hasCompleteChanges(paths, before: old, after: new, root: root))
    }
    func testSourceRejectsMismatchedIdentityViewTokenAndParentType() throws {
        let token = SnapshotToken(), old = try tree(10, token: token)
        var ids = try EntryIdentities(pages: PagedFileIndexSnapshot.build(old), entries: old.entries); ids.setToken(token)
        XCTAssertThrowsError(try CanonicalTreeMappedSource(entries: old.entries, identities: ids, token: SnapshotToken()))
        var changed = old.entries; changed[root + "/folder/file-1.txt"] = entry(2, size: 99)
        XCTAssertThrowsError(try CanonicalTreeMappedSource(entries: changed, identities: ids, token: token))
        changed = old.entries; changed[root + "/folder"] = entry(1)
        let rebound = try ids.rebindingRecords(to: changed)
        let invalid = try CanonicalTreeMappedSource(entries: changed, identities: rebound, token: token)
        XCTAssertThrowsError(try invalid.forEachRecord { _ in })
    }
    func testDenseCommitRollbackRetryRecoveryIDsAndWrapperFallback() throws {
        let directory = try ownedDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistentIndexStore(directory: directory), writer = try IndexWriter(directory: directory)
        let token = try writer.nextToken(), original = try tree(8192, token: token)
        let pages = try PagedFileIndexSnapshot.build(original)
        var ids = try EntryIdentities(pages: pages, entries: original.entries); ids.setToken(token)
        let pos = position()
        let seeded = try writer.commitMapped(pages: pages, identities: ids, root: root, coverage: original.coverage,
            token: token, startedAt: Date(), recovery: pos.state(token: token, identities: ids))
        let before = try XCTUnwrap(seeded.mappedSnapshot)
        var next = seeded.tree
        for i in 0..<4096 { next.entries[root + "/folder/new-\(i).txt"] = entry(UInt64(1_000_000 + i)) }
        let changes = try CoordinateDeltaBatch(from: seeded.tree.entries, to: next.entries)
        let referenceChanges = DeltaSegment.changes(from: seeded.tree, to: next)
        let expectedIDs = try before.identities!.applying(referenceChanges, root: root, entries: next.entries)
        let nextToken = try writer.nextToken()
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer.commitPaged(previous: before, replacement: next, changes: changes,
            token: nextToken, position: pos, checkpoint: { if $0 == .beforeCommit { throw Failure.injected } }))
        XCTAssertFalse(writer.lastUsedDirectTreeSource)
        XCTAssertEqual(try store.status().token, before.manifest.token)
        XCTAssertEqual(try writer.recoveryHeader()?.nextID, ids.nextID)
        let committed = try writer.commitPaged(previous: before, replacement: next, changes: changes, token: nextToken, position: pos)
        XCTAssertTrue(writer.lastUsedDirectTreeSource)
        XCTAssertEqual(writer.lastWrite?.mode, "compaction")
        let restored = try store.loadTree()
        let reopened = try XCTUnwrap(restored.mappedSnapshot)
        XCTAssertEqual(committed.count, next.entries.count)
        for (path, entry) in next.entries {
            XCTAssertTrue(observedEqual(committed.entry(atPath: path), entry))
            XCTAssertTrue(observedEqual(reopened.entry(atPath: path), entry))
            XCTAssertEqual(committed.identities?.identity(at: path), expectedIDs.identity(at: path))
            XCTAssertEqual(reopened.identities?.identity(at: path), expectedIDs.identity(at: path))
        }
        for (path, entry) in seeded.tree.entries { XCTAssertTrue(observedEqual(before.entry(atPath: path), entry)) }
        let state = try XCTUnwrap(writer.recoveryHeader())
        XCTAssertEqual(state.eventID, pos.eventID); XCTAssertEqual(state.binding, pos.binding)
        XCTAssertEqual(state.token, committed.manifest.token); XCTAssertEqual(state.nextID, expectedIDs.nextID)
        var final = restored.tree
        for i in 0..<4096 { final.entries[root + "/folder/extra-\(i).txt"] = entry(UInt64(2_000_000 + i)) }
        let wrapped = Forwarded(base: try CoordinateDeltaBatch(from: restored.tree.entries, to: final.entries))
        let fallback = try writer.commitPaged(previous: reopened, replacement: final, changes: wrapped,
            token: writer.nextToken(), position: pos)
        XCTAssertFalse(writer.lastUsedDirectTreeSource)
        XCTAssertEqual(fallback.count, final.entries.count)
        XCTAssertEqual(try store.loadTree().tree.entries.count, final.entries.count)
    }
    func testMappedNamesPreserveStoredKeysAcrossKindChangesAndRenamedSlots() throws {
        let directory = try ownedDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory), token = try writer.nextToken()
        var builder = SnapshotBuilder()
        try builder.append(name: "folder", kind: 1)
        try builder.append(name: "old.txt", kind: 3)
        try builder.append(name: "rename.txt", kind: 3)
        let columns = builder.finish(token: token).columns
        var keyBytes: [UInt8] = [], offsets: [UInt32] = [0]
        for i in 0..<3 { keyBytes.append(contentsOf: "legacy-\(i)".utf8); offsets.append(UInt32(keyBytes.count)) }
        let custom = try IndexSnapshot.validatedColumns(originalBytes: columns.originalBytes,
            originalOffsets: columns.originalOffsets, keys: ImmutableColumn(keyBytes), offsets: ImmutableColumn(offsets),
            kinds: columns.kinds, token: token)
        let records = [entry(1, directory: true), entry(2), entry(3)]
        let scanned = ScannedIndex(root: root, startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: custom, parents: [.max, 0, 0], metadata: records.map { $0.metadata }, observations: records.map { $0.observation! })
        let initial = try CanonicalMappedBaseSource(initial: scanned)
        let seeded = try writer.commitMapped(source: initial, root: root, coverage: ScanCoverage(),
            startedAt: Date(), recovery: nil)
        let before = try XCTUnwrap(seeded.mappedSnapshot)
        var changed = seeded.tree
        let symlink = TreeEntry(kind: 2, metadata: EntryMetadata(device: 1, inode: 2, size: 1,
            modificationSeconds: 2000, modificationNanoseconds: 123, mode: 0o120777),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: 2, birthSeconds: 1000,
                birthNanoseconds: 2, generation: 0, type: 0o120000), links: 1))
        changed.entries[root + "/folder/old.txt"] = symlink
        let moved = try XCTUnwrap(changed.entries.removeValue(forKey: root + "/folder/rename.txt"))
        changed.entries[root + "/folder/new.TXT"] = moved
        let changes = try CoordinateDeltaBatch(from: seeded.tree.entries, to: changed.entries)
        var ids = try before.identities!.applying(changes, root: root, entries: changed.entries)
        let next = try writer.nextToken(); ids.setToken(next)
        let direct = try CanonicalTreeMappedSource(entries: changed.entries, identities: ids, token: next)
        let pages = try before.applying(changes, root: root, entries: changed.entries).pages
        let reference = try MappedBaseSourceAdapter(pages: pages, identities: ids, root: root, token: next)
        let a = try MappedBaseFormat.stage(source: direct, directory: directory)
        let b = try MappedBaseFormat.stage(source: reference, directory: directory)
        XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: b.url))
        let decoded = try MappedBaseFormat.decode(ReadOnlyMapping(url: a.url, expectedBytes: a.byteCount).bytes)
        let c = decoded.paths.search.columns
        var keys: [String: String] = [:]
        for row in 0..<decoded.count {
            keys[decoded.paths.search.name(at: row)] = String(decoding: c.keys[Int(c.offsets[row])..<Int(c.offsets[row + 1])], as: UTF8.self)
        }
        XCTAssertEqual(keys["folder"], "legacy-0")
        XCTAssertEqual(keys["old.txt"], "legacy-1", "kind changes must not re-normalize unchanged names")
        XCTAssertEqual(keys["new.TXT"], normalizedSearchKey("new.TXT"), "renamed/reused local slots must not borrow stale keys")
    }

    func testDirectEligibilityKeepsRecordOnlyReuseAndAcceptsStructuralChanges() throws {
        let before = try tree(10, token: SnapshotToken()).entries
        var records = before
        records[root + "/folder/file-1.txt"] = entry(2, size: 999)
        let metadata = try CoordinateDeltaBatch(from: before, to: records)
        XCTAssertTrue(CanonicalTreeMappedSource.hasCompleteChanges(metadata, before: before, after: records, root: root))
        XCTAssertFalse(CanonicalTreeMappedSource.hasStructuralChanges(metadata, before: before, after: records, root: root))
        var added = before; added[root + "/folder/added.txt"] = entry(999)
        XCTAssertTrue(CanonicalTreeMappedSource.hasStructuralChanges(try CoordinateDeltaBatch(from: before, to: added), before: before, after: added, root: root))
        var removed = before; removed[root + "/folder/file-1.txt"] = nil
        XCTAssertTrue(CanonicalTreeMappedSource.hasStructuralChanges(try CoordinateDeltaBatch(from: before, to: removed), before: before, after: removed, root: root))
        var moved = before; try moved.moveSubtree(from: root + "/folder", to: root + "/moved")
        XCTAssertTrue(CanonicalTreeMappedSource.hasStructuralChanges(try CoordinateDeltaBatch(from: before, to: moved), before: before, after: moved, root: root))
    }

}
