import XCTest
import Foundation
import CryptoKit
import SearchCore
@testable import FileIndex

final class DeferredMixedCompactionTests: XCTestCase {
    private let root = "/fixture"
    private let keepFiles = 6144, movedFiles = 3072
    private func entry(_ inode: UInt64, size: UInt64 = 1, directory: Bool = false) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3,
            metadata: EntryMetadata(device: 1, inode: inode, size: size,
                modificationSeconds: 2000, modificationNanoseconds: UInt32(inode % 1000), mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 1000, birthNanoseconds: Int64(inode % 1000), generation: UInt32(inode % 7),
                type: mode & 0o170000), links: directory ? 2 : 1))
    }
    private func name(_ row: Int) -> String {
        String(format: "file-%05d", row) + (row % 127 == 0 ? "-e\u{301}-报告.txt" : ".txt")
    }
    private func position() -> RecoveryPosition {
        let binding = RootBinding(root: root, device: 1, volumeUUID: "fixture", journalUUID: "fixture",
            mount: "/", relativeRoot: "fixture", object: ObjectObservation(device: 1, inode: 999999,
                birthSeconds: 1, birthNanoseconds: 2, generation: 0, type: 0o040000))
        let volume = VolumeEventScope.Volume(mount: "/", filesystem: "apfs", device: 1, flags: 0,
            volumeUUID: "fixture", journalUUID: "fixture", object: binding.object, binding: binding)
        let scope = VolumeEventScope(root: root, storage: "/index", exclusions: [], volumes: [volume], rescanPaths: [])
        return RecoveryPosition(binding: binding, eventID: 123, lastFullScan: Date(timeIntervalSince1970: 1000),
            volumeCheckpoint: VolumeEventCheckpoint(scope: scope, cursors: [volume.key: 321]))
    }
    private struct Pair {
        let directory: URL, leftDirectory: URL, rightDirectory: URL
        let leftWriter: IndexWriter, rightWriter: IndexWriter
        let left: RestoredIndex, right: RestoredIndex
    }
    private func pair() throws -> Pair {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("af-deferred-mixed-" + UUID().uuidString)
        let left = directory.appendingPathComponent("left"), right = directory.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        do {
            let writer = try IndexWriter(directory: left), token = try writer.nextToken()
            var names = SnapshotBuilder(), parents: [UInt32] = [], entries: [TreeEntry] = []
            func append(_ name: String, parent: UInt32, directory: Bool = false) throws {
                let value = entry(UInt64(entries.count + 1), size: UInt64(entries.count % 97), directory: directory)
                try names.append(name: name, kind: value.kind); parents.append(parent); entries.append(value)
            }
            try append("keep", parent: .max, directory: true)
            for row in 0..<keepFiles { try append(name(row), parent: 0) }
            let moving = UInt32(entries.count)
            try append("move", parent: .max, directory: true)
            // Canonical complete-path order places move.sibling before move/children.
            try append("move.sibling", parent: .max)
            for row in 0..<movedFiles { try append(name(row), parent: moving) }
            let now = Date(timeIntervalSince1970: 1000)
            let scanned = ScannedIndex(root: root, startedAt: now, completedAt: now, coverage: ScanCoverage(),
                search: names.finish(token: token), parents: parents, metadata: entries.map(\.metadata),
                observations: entries.map { $0.observation! })
            let tree = IncrementalTree(scanned, storage: writer.storage)
            let pages = try PagedFileIndexSnapshot.build(tree)
            var ids = try EntryIdentities(pages: pages, entries: tree.entries); ids.setToken(token)
            _ = try writer.commitMapped(pages: pages, identities: ids, root: root, coverage: tree.coverage,
                token: token, startedAt: now, recovery: position().state(token: token, identities: ids))
        }
        // Both endpoints start with identical durable bytes/IDs. This is a small
        // test fixture, never the benchmark corpus; no writer is open while copied.
        for file in try FileManager.default.contentsOfDirectory(at: left, includingPropertiesForKeys: nil) {
            if file.lastPathComponent == "manifest.sqlite-shm" || file.lastPathComponent.hasSuffix(".lock") { continue }
            try FileManager.default.copyItem(at: file, to: right.appendingPathComponent(file.lastPathComponent))
        }
        let a = try IndexWriter(directory: left), b = try IndexWriter(directory: right)
        return Pair(directory: directory, leftDirectory: left, rightDirectory: right,
            leftWriter: a, rightWriter: b, left: try PersistentIndexStore(directory: left).loadTree(),
            right: try PersistentIndexStore(directory: right).loadTree())
    }
    private func changed(_ old: IncrementalTree, amount: Int) throws -> IncrementalTree {
        var next = old
        try next.entries.moveSubtree(from: root + "/move", to: root + "/renamed")
        for row in 0..<amount {
            next.entries[root + "/keep/" + name(row)] = nil
            let metadataPath = root + "/keep/" + name(2048 + row)
            let old = try XCTUnwrap(next.entries[metadataPath]), m = old.metadata
            next.entries[metadataPath] = TreeEntry(kind: old.kind,
                metadata: EntryMetadata(device: m.device, inode: m.inode, size: m.size + 100,
                    modificationSeconds: m.modificationSeconds + 1, modificationNanoseconds: m.modificationNanoseconds,
                    mode: m.mode), observation: old.observation)
            let created = root + "/keep/new-" + String(repeating: "x", count: 160) + String(format: "-%05d.txt", row)
            next.entries[created] = entry(UInt64(100000 + row), size: UInt64(row + 1))
        }
        return next
    }
    /// Deliberately forwards the coordinate witness but is NOT the concrete
    /// immutable batch type. It must retain the old page-first fallback route.
    private struct Forwarded: DeltaBatch {
        let base: CoordinateDeltaBatch
        var startIndex: Int { 0 }; var endIndex: Int { base.count }
        subscript(index: Int) -> DeltaChange { base[index] }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    private func browse(_ snapshot: PagedFileIndexSnapshot, sort: BrowseSort, ascending: Bool = true) throws -> BrowseResult {
        try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: sort,
            ascending: ascending, selection: nil, cancellation: CancellationToken())
    }
    private func pagedPaths(_ result: BrowseResult) throws -> [Data] {
        var paths: [Data] = []
        for first in stride(from: 0, to: result.rows.count, by: 512) {
            let hits = try result.hits(offset: first, count: 512)
            paths.append(contentsOf: hits.map { Data($0.path.utf8) })
        }
        return paths
    }
    private func pagedHitBytes(_ result: BrowseResult) throws -> [Data] {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try stride(from: 0, to: result.rows.count, by: 512).map {
            try encoder.encode(result.hits(offset: $0, count: 512))
        }
    }
    private func stateBytes(_ state: RecoveryState?) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(XCTUnwrap(state))
    }
    private func assertSnapshot(_ snapshot: PagedFileIndexSnapshot, matches tree: IncrementalTree,
                                identities: EntryIdentities) throws {
        XCTAssertEqual(snapshot.count, tree.entries.count)
        for (path, value) in tree.entries {
            XCTAssertTrue(observedEqual(snapshot.entry(atPath: path), value), path)
            let id = try XCTUnwrap(snapshot.identities?.identity(at: path))
            XCTAssertEqual(id, identities.identity(at: path), path)
            XCTAssertEqual(snapshot.path(for: id).map { Data($0.utf8) }, Data(path.utf8), path)
        }
    }
    private func assertEquivalentDelta(_ a: Data, _ b: Data) throws {
        XCTAssertEqual(a.prefix(8), IdentityDelta.magic); XCTAssertEqual(b.prefix(8), IdentityDelta.magic)
        for data in [a, b] { XCTAssertEqual(Data(data[8..<40]), Data(SHA256.hash(data: data.dropFirst(40)))) }
        var left = BinaryReader(Data(a.dropFirst(40))), right = BinaryReader(Data(b.dropFirst(40)))
        let x = try JSONDecoder().decode(IdentityDeltaHeader.self, from: left.bytes())
        let y = try JSONDecoder().decode(IdentityDeltaHeader.self, from: right.bytes())
        XCTAssertEqual(x.parent, y.parent); XCTAssertEqual(x.token, y.token); XCTAssertEqual(x.session, y.session)
        XCTAssertEqual(x.priorNextID, y.priorNextID); XCTAssertEqual(x.nextID, y.nextID)
        // JSON field ordering is unspecified; every remaining operation byte,
        // including operation count, must be exactly unchanged.
        XCTAssertEqual(Array(try left.takeBytes(left.remaining)), Array(try right.takeBytes(right.remaining)))
    }
    private func compare(amount: Int, expectsCompaction: Bool, useReconciliation: Bool) throws {
        let fixture = try pair(); defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = try XCTUnwrap(fixture.left.mappedSnapshot), referenceBefore = try XCTUnwrap(fixture.right.mappedSnapshot)
        let next = try changed(fixture.left.tree, amount: amount), referenceNext = try changed(fixture.right.tree, amount: amount)
        let changes = try CoordinateDeltaBatch(from: fixture.left.tree.entries, to: next.entries)
        let wrapped = Forwarded(base: try CoordinateDeltaBatch(from: fixture.right.tree.entries, to: referenceNext.entries))
        XCTAssertGreaterThanOrEqual(changes.count, 4096)
        XCTAssertTrue(try IdentityDeltaEdits(changes, root: root).streamsOriginalPaths)
        XCTAssertTrue(try IdentityDeltaEdits(ReconciliationDeltaBatch.coordinates(changes), root: root).streamsOriginalPaths)
        XCTAssertFalse(try IdentityDeltaEdits(wrapped, root: root).streamsOriginalPaths)
        XCTAssertEqual(changes.count, (movedFiles + 1) * 2 + amount * 3)
        XCTAssertNil(IdentityDelta.uncompressedByteLowerBound(changes), "mixed moves must retain the exact compression decision")
        XCTAssertFalse(CompactionPolicy.requiresCompaction(before.manifest, adding: 0), "exercise late rather than early compaction")
        XCTAssertTrue(CanonicalTreeMappedSource.hasStructuralChanges(changes, before: fixture.left.tree.entries,
            after: next.entries, root: root))
        XCTAssertFalse(CanonicalTreeMappedSource.hasStructuralChanges(wrapped, before: fixture.right.tree.entries,
            after: referenceNext.entries, root: root))
        let token = try fixture.leftWriter.nextToken()
        let arrayChanges = DeltaSegment.changes(from: fixture.left.tree, to: next)
        var expectedIDs = try before.identities!.applying(arrayChanges, root: root, entries: next.entries)
        expectedIDs.setToken(token)
        let exact = try IdentityDeltaArrayReference.encode(arrayChanges, previous: before, identities: expectedIDs, token: token)
        XCTAssertGreaterThan(exact.moves, 0)
        XCTAssertEqual(CompactionPolicy.requiresCompaction(before.manifest, adding: exact.data.count), expectsCompaction)
        var work: IdentityDelta.EncodingWork?
        let decision = try IdentityDelta.encodeOrCompact(ReconciliationDeltaBatch.coordinates(changes),
            previous: before, identities: expectedIDs, token: token,
            compactWhen: { CompactionPolicy.requiresCompaction(before.manifest, adding: $0) }, inspect: { work = $0 })
        XCTAssertEqual(work?.countedDecision, true)
        XCTAssertEqual(work?.plans, 1); XCTAssertEqual(work?.headerEncodings, 1)
        XCTAssertEqual(work?.ordinaryValidations, exact.operations - exact.moves)
        XCTAssertEqual(work?.payloads, expectsCompaction ? 0 : 1)
        XCTAssertEqual(work?.checksums, expectsCompaction ? 0 : 1)
        switch decision {
        case let .compaction(bytes, operations, moves):
            XCTAssertTrue(expectsCompaction); XCTAssertEqual(bytes, exact.data.count)
            XCTAssertEqual(operations, exact.operations); XCTAssertEqual(moves, exact.moves)
        case let .delta(encoded):
            XCTAssertFalse(expectsCompaction)
            try assertEquivalentDelta(encoded.data, exact.data)
        }
        let leases = [try browse(before, sort: .name), try browse(before, sort: .path)]
        let oldOrders = try leases.map(pagedPaths)
        let oldHits = try leases.map(pagedHitBytes)
        let saved = try stateBytes(fixture.leftWriter.recoveryHeader())
        let startedAt = Date(timeIntervalSince1970: 2000)
        // nil preserves the full durable checkpoint; the delta control exercises
        // an explicit new position through the same state-construction branch.
        let savedPosition = position()
        let suppliedPosition: RecoveryPosition? = expectsCompaction ? nil : RecoveryPosition(
            binding: savedPosition.binding, eventID: 456, lastFullScan: Date(timeIntervalSince1970: 2000),
            hostScope: savedPosition.hostScope, volumeCheckpoint: savedPosition.volumeCheckpoint)
        func commit(_ checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> PagedFileIndexSnapshot {
            if useReconciliation {
                return try fixture.leftWriter.commitPaged(previous: before, replacement: next,
                    changes: ReconciliationDeltaBatch.coordinates(changes), token: token,
                    startedAt: startedAt, position: suppliedPosition, checkpoint: checkpoint)
            }
            return try fixture.leftWriter.commitPaged(previous: before, replacement: next, changes: changes,
                token: token, startedAt: startedAt, position: suppliedPosition, checkpoint: checkpoint)
        }
        if expectsCompaction {
            enum Stop: Error { case beforeCommit }
            XCTAssertThrowsError(try commit { if $0 == .beforeCommit { throw Stop.beforeCommit } })
            XCTAssertFalse(fixture.leftWriter.lastUsedDirectTreeSource)
            XCTAssertEqual(try PersistentIndexStore(directory: fixture.leftDirectory).status().token, before.manifest.token)
            XCTAssertEqual(try stateBytes(fixture.leftWriter.recoveryHeader()), saved)
            try assertSnapshot(before, matches: fixture.left.tree, identities: before.identities!)
        }
        let actual = try commit()
        let reference = try fixture.rightWriter.commitPaged(previous: referenceBefore, replacement: referenceNext,
            changes: wrapped, token: token, startedAt: startedAt, position: suppliedPosition)
        XCTAssertEqual(fixture.leftWriter.lastUsedDirectTreeSource, expectsCompaction)
        XCTAssertFalse(fixture.rightWriter.lastUsedDirectTreeSource)
        XCTAssertEqual(fixture.leftWriter.lastWrite?.mode, expectsCompaction ? "compaction" : "delta")
        XCTAssertEqual(fixture.leftWriter.lastWrite?.mode, fixture.rightWriter.lastWrite?.mode)
        XCTAssertEqual(actual.manifest.formatVersion, reference.manifest.formatVersion)
        let reopened = try XCTUnwrap(PersistentIndexStore(directory: fixture.leftDirectory).loadTree().mappedSnapshot)
        let referenceReopened = try XCTUnwrap(PersistentIndexStore(directory: fixture.rightDirectory).loadTree().mappedSnapshot)
        for snapshot in [actual, reference, reopened, referenceReopened] {
            try assertSnapshot(snapshot, matches: next, identities: expectedIDs)
            XCTAssertNil(snapshot.entry(atPath: root + "/move"))
            XCTAssertNil(snapshot.entry(atPath: root + "/keep/" + name(0)))
            let deleted = try XCTUnwrap(before.identities?.identity(at: root + "/keep/" + name(0)))
            XCTAssertNil(snapshot.path(for: deleted))
        }
        XCTAssertEqual(try stateBytes(fixture.leftWriter.recoveryHeader()), try stateBytes(fixture.rightWriter.recoveryHeader()))
        XCTAssertEqual(try stateBytes(fixture.leftWriter.recoveryHeader()),
            try stateBytes((suppliedPosition ?? savedPosition).state(token: token, identities: expectedIDs)))
        try assertSnapshot(before, matches: fixture.left.tree, identities: before.identities!)
        for (index, lease) in leases.enumerated() { XCTAssertEqual(try pagedPaths(lease), oldOrders[index]) }
        for (index, lease) in leases.enumerated() { XCTAssertEqual(try pagedHitBytes(lease), oldHits[index]) }
        if expectsCompaction {
            XCTAssertEqual(try Data(contentsOf: fixture.leftDirectory.appendingPathComponent(actual.manifest.segment)),
                try Data(contentsOf: fixture.rightDirectory.appendingPathComponent(reference.manifest.segment)))
            XCTAssertTrue(actual.pages.allSatisfy { $0.paths.usesBaseColumns })
        } else {
            XCTAssertEqual(actual.manifest.segment, before.manifest.segment)
            XCTAssertEqual(actual.manifest.formatVersion, 4)
            XCTAssertGreaterThan(actual.memoryUpdate.rebuiltRows, 0, "small exact delta must still use ordinary query-page validation")
            let a = try XCTUnwrap(actual.manifest.deltas?.last), b = try XCTUnwrap(reference.manifest.deltas?.last)
            XCTAssertFalse(a.isJournaled); XCTAssertFalse(b.isJournaled)
            let bytes = try Data(contentsOf: fixture.leftDirectory.appendingPathComponent(a.file))
            try assertEquivalentDelta(bytes, Data(contentsOf: fixture.rightDirectory.appendingPathComponent(b.file)))
            try assertEquivalentDelta(bytes, exact.data)
        }
        for sort in BrowseSort.allCases {
            for ascending in [true, false] {
                let expected = try pagedPaths(browse(reference, sort: sort, ascending: ascending))
                XCTAssertEqual(try pagedPaths(browse(actual, sort: sort, ascending: ascending)), expected)
                XCTAssertEqual(try pagedPaths(browse(reopened, sort: sort, ascending: ascending)), expected)
            }
        }
    }
    func testLargeMixedExactEncodingTriggersDirectLateCompactionAndRollbackMatchesWrapper() throws {
        try compare(amount: 1536, expectsCompaction: true, useReconciliation: true)
    }
    func testLargeCompressedMoveBatchKeepsSmallExactDeltaAndOrdinaryPages() throws {
        try compare(amount: 1, expectsCompaction: false, useReconciliation: false)
    }
}
