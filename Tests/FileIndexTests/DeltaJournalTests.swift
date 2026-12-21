import XCTest
import Darwin
import SearchCore
@testable import FileIndex

final class DeltaJournalTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp/anyfile-delta-journal-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func seed(_ writer: IndexWriter) throws -> RestoredIndex {
        let root = writer.canonical.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (fixture, _) = try PagedSnapshotTests().fixture(60_000)
        let packed = try fixture.pack(token: writer.nextToken(), startedAt: Date())
        let scan = ScannedIndex(root: root.path, startedAt: Date(), completedAt: Date(), coverage: packed.coverage,
            search: packed.search, parents: packed.parents, metadata: packed.metadata.materialized)
        let tree = IncrementalTree(scan, storage: writer.canonical.path)
        let pages = try PagedFileIndexSnapshot.build(tree)
        let ids = try EntryIdentities(pages: pages, entries: tree.entries)
        let token = try writer.nextToken()
        let position = RecoveryPosition(binding: try RootBinding.capture(root.path), eventID: 100, lastFullScan: Date())
        return try writer.commitMapped(pages: pages, identities: ids, root: tree.root, coverage: tree.coverage,
            token: token, startedAt: Date(), recovery: position.state(token: token, identities: ids))
    }
    private func database(_ location: URL) throws -> ManifestDatabase {
        try ManifestDatabase(path: location.appendingPathComponent("manifest.sqlite").path, writable: true)
    }
    private func version(_ value: Int, of manifest: IndexManifest) throws -> IndexManifest {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any])
        object["formatVersion"] = value
        return try JSONDecoder().decode(IndexManifest.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func edit(_ writer: IndexWriter, _ current: PagedFileIndexSnapshot, tree: inout IncrementalTree,
                      size: UInt64, checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> PagedFileIndexSnapshot {
        let path = tree.root + "/file-000001.docx", old = try XCTUnwrap(tree.entries[path]), m = old.metadata
        let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
            size: size, modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
            mode: m.mode), observation: old.observation)
        tree.entries[path] = entry
        let saved = try XCTUnwrap(database(writer.canonical).recoveryHeader())
        let position = RecoveryPosition(binding: saved.binding, eventID: saved.eventID + 1, lastFullScan: saved.lastFullScan)
        let next = try writer.commitPaged(previous: current, replacement: tree,
            changes: [DeltaChange(relativePath: "file-000001.docx", entry: entry)], token: writer.nextToken(),
            position: position, checkpoint: checkpoint)
        tree.entries = next.identities!.entryTable
        return next
    }

    func testPayloadHeadAndCursorRemainAtomicAcrossRealProcessKills() throws {
        let environment = ProcessInfo.processInfo.environment
        if let location = environment["ANYFILE_JOURNAL_CRASH_DIRECTORY"], let stage = environment["ANYFILE_JOURNAL_CRASH_STAGE"] {
            let writer = try IndexWriter(directory: URL(fileURLWithPath: location))
            let loaded = try PersistentIndexStore(directory: writer.canonical).loadTree()
            var tree = loaded.tree
            _ = try edit(writer, XCTUnwrap(loaded.mappedSnapshot), tree: &tree, size: 99) {
                if String(describing: $0) == stage { kill(getpid(), SIGKILL) }
            }
            XCTFail("crash checkpoint was not reached"); return
        }
        for point in [CommitPoint.segmentDurable, .beforeCommit, .afterCommit, .beforeReclaim, .afterReclaim] {
            let location = directory.appendingPathComponent(String(describing: point))
            var writer: IndexWriter? = try IndexWriter(directory: location)
            let initial = try seed(writer!)
            XCTAssertGreaterThan(initial.manifest.segmentBytes, 4 * 1024 * 1024)
            writer = nil
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["-XCTest", "FileIndexTests.DeltaJournalTests/testPayloadHeadAndCursorRemainAtomicAcrossRealProcessKills",
                Bundle(for: DeltaJournalTests.self).bundleURL.path]
            var childEnvironment = environment
            childEnvironment["ANYFILE_JOURNAL_CRASH_DIRECTORY"] = location.path
            childEnvironment["ANYFILE_JOURNAL_CRASH_STAGE"] = String(describing: point)
            child.environment = childEnvironment
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            child.terminationHandler = { _ in exited.signal() }
            try child.run()
            guard exited.wait(timeout: .now() + 15) == .success else {
                kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("journal crash child timed out"); return
            }
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let store = PersistentIndexStore(directory: location), loaded = try store.loadTree()
            let snapshot = try XCTUnwrap(loaded.mappedSnapshot), db = try database(location)
            let committed = point == .afterCommit || point == .beforeReclaim || point == .afterReclaim
            XCTAssertEqual(snapshot.entry(atPath: loaded.tree.root + "/file-000001.docx")?.metadata.size, committed ? 99 : 10)
            XCTAssertEqual(snapshot.manifest.segment, initial.manifest.segment)
            let state = try XCTUnwrap(db.recoveryHeader())
            XCTAssertEqual(state.token, snapshot.manifest.token)
            XCTAssertEqual(state.eventID, committed ? 101 : 100)
            let hasTable = try db.scalarInt("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='delta_journal'") != 0
            XCTAssertEqual(hasTable, committed, "journal schema migration must roll back with its payload")
            if hasTable { XCTAssertEqual(try db.scalarInt("SELECT count(*) FROM delta_journal"), 1) }
            writer = try IndexWriter(directory: location)
            var tree = loaded.tree
            let next = try edit(writer!, snapshot, tree: &tree, size: 200)
            XCTAssertEqual(try store.loadTree().manifest.token, next.manifest.token)
            XCTAssertEqual(try db.recoveryHeader()?.eventID, committed ? 102 : 101)
        }
    }

    func testPausedReaderRetainsJournalRowsUntilLeaseIsReleased() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        for size in 1...31 { current = try edit(writer, current, tree: &tree, size: UInt64(size)) }
        let db = try database(directory)
        XCTAssertEqual(try db.scalarInt("SELECT count(*) FROM delta_journal"), 31)
        let held = try PersistentIndexStore(directory: directory).loadTree(afterManifest: { old in
            XCTAssertEqual(old.token, current.manifest.token)
            current = try edit(writer, current, tree: &tree, size: 32)
            XCTAssertTrue(try XCTUnwrap(writer.lastWrite?.reclamation).deferred)
            XCTAssertEqual(try db.scalarInt("SELECT count(*) FROM delta_journal"), 31)
        })
        let oldSnapshot = try XCTUnwrap(held.mappedSnapshot), path = tree.root + "/file-000001.docx"
        XCTAssertEqual(oldSnapshot.entry(atPath: path)?.metadata.size, 31)
        let reclaimed = writer.collectGarbage()
        XCTAssertFalse(reclaimed.deferred); XCTAssertNil(reclaimed.error)
        XCTAssertEqual(reclaimed.removedJournalRows, 31)
        XCTAssertEqual(try db.scalarInt("SELECT count(*) FROM delta_journal"), 0)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().mappedSnapshot?.entry(atPath: path)?.metadata.size, 32)
        XCTAssertEqual(oldSnapshot.entry(atPath: path)?.metadata.size, 31)
        XCTAssertEqual(try oldSnapshot.query(SearchRequest(literal: "docx", topK: 0)).totalCount, 60_000)
    }

    func testAppendingJournalRowsSkipsCollectionUntilReferencesAreRetired() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        let passes = writer.reclamationPasses
        for size in 1...31 { current = try edit(writer, current, tree: &tree, size: UInt64(size)) }
        XCTAssertEqual(writer.reclamationPasses, passes)
        XCTAssertEqual(try database(directory).scalarInt("SELECT count(*) FROM delta_journal"), 31)
        current = try edit(writer, current, tree: &tree, size: 32)
        XCTAssertGreaterThan(writer.reclamationPasses, passes)
        XCTAssertEqual(try database(directory).scalarInt("SELECT count(*) FROM delta_journal"), 0)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().manifest.token, current.manifest.token)
    }

    func testMissingAndCorruptJournalPayloadsAreRejected() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var tree = initial.tree
        let current = try edit(writer, XCTUnwrap(initial.mappedSnapshot), tree: &tree, size: 99)
        let reference = try XCTUnwrap(current.manifest.deltas?.first), db = try database(directory)
        XCTAssertTrue(reference.isJournaled)
        XCTAssertEqual(writer.lastWrite?.journalBytes, reference.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(reference.file).path))
        XCTAssertEqual(current.manifest.storageFiles, [current.manifest.segment])
        let valid = try db.delta(reference)
        try db.execute("UPDATE delta_journal SET payload=zeroblob(length(payload))")
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).loadTree())
        try db.execute("DELETE FROM delta_journal")
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).loadTree())
        try db.insertDelta(valid.withUnsafeBufferPointer { Data(buffer: $0) }, reference: reference)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().manifest.token, current.manifest.token)
        let broken = try version(5, of: current.manifest)
        try db.replace(broken)
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).status())
        try db.replace(current.manifest)
    }

    func testExternalFormatFourDeltasUpgradeWithoutRewritingBase() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var tree = initial.tree
        let first = try edit(writer, XCTUnwrap(initial.mappedSnapshot), tree: &tree, size: 50)
        let db = try database(directory), ref = try XCTUnwrap(first.manifest.deltas?.first)
        let bytes = try db.delta(ref).withUnsafeBufferPointer { Data(buffer: $0) }
        try bytes.write(to: directory.appendingPathComponent(ref.file))
        var old = try version(4, of: first.manifest)
        old.deltas![0].journal = nil
        try db.replace(old)
        let legacy = try PersistentIndexStore(directory: directory).loadTree()
        tree = legacy.tree
        let next = try edit(writer, XCTUnwrap(legacy.mappedSnapshot), tree: &tree, size: 100)
        XCTAssertEqual(next.manifest.formatVersion, 6)
        XCTAssertFalse(next.manifest.deltas![0].isJournaled)
        XCTAssertTrue(next.manifest.deltas![1].isJournaled)
        XCTAssertEqual(next.manifest.segment, initial.manifest.segment)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().mappedSnapshot?.entry(atPath: tree.root + "/file-000001.docx")?.metadata.size, 100)
    }

    func testLargeExternalTransactionAndJournalShareOneReplayChain() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var tree = initial.tree
        var changes: [DeltaChange] = []
        for row in 0..<2500 {
            let name = String(format: "file-%06d.docx", row), path = tree.root + "/" + name
            let old = try XCTUnwrap(tree.entries[path]), m = old.metadata
            let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: 77, modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
                mode: m.mode), observation: old.observation)
            tree.entries[path] = entry
            changes.append(DeltaChange(relativePath: name, entry: entry))
        }
        var current = try writer.commitPaged(previous: XCTUnwrap(initial.mappedSnapshot), replacement: tree,
            changes: changes, token: writer.nextToken())
        tree.entries = current.identities!.entryTable
        let large = try XCTUnwrap(current.manifest.deltas?.first)
        XCTAssertGreaterThan(large.bytes, 65_536); XCTAssertFalse(large.isJournaled)
        for size in 1...32 { current = try edit(writer, current, tree: &tree, size: UInt64(size)) }
        XCTAssertEqual(current.manifest.segment, initial.manifest.segment)
        XCTAssertTrue(current.manifest.deltas!.contains { $0.transactions == 32 })
        XCTAssertTrue(current.manifest.deltas!.contains( where: \.isJournaled))
        let loaded = try PersistentIndexStore(directory: directory).loadTree()
        XCTAssertEqual(loaded.manifest.token, current.manifest.token)
        for row in 0..<2500 {
            let path = tree.root + "/" + String(format: "file-%06d.docx", row)
            XCTAssertEqual(loaded.tree.entries[path]?.metadata.size, row == 1 ? 32 : 77)
        }
    }

    func testCompactManifestPreservesUnsignedGenerationAndLegacyJSON() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var tree = initial.tree
        _ = try edit(writer, XCTUnwrap(initial.mappedSnapshot), tree: &tree, size: 99)
        let db = try database(directory), original = initial.manifest
        let token = SnapshotToken(identity: original.token.identity, generation: UInt64.max)
        let limit = IndexManifest(formatVersion: 6, token: token, root: original.root,
            startedAt: original.startedAt, completedAt: original.completedAt, entryCount: original.entryCount,
            coverage: original.coverage, segment: original.segment, segmentBytes: original.segmentBytes,
            normalization: original.normalization)
        try db.replace(limit)
        XCTAssertEqual(try db.current()?.token, token)
        XCTAssertEqual(try db.scalarInt("SELECT substr(manifest,1,8)=CAST('bplist00' AS BLOB) FROM current_index"), 1)
        let json = try JSONEncoder().encode(original).map { String(format: "%02x", $0) }.joined()
        try db.execute("UPDATE current_index SET manifest=X'\(json)'")
        XCTAssertEqual(try db.current()?.token, original.token)
    }
    func testSixtySecondCommitsDoNotForceThirtyMinuteCollection() throws {
        var now: Double = 1000
        let writer = try IndexWriter(directory: directory, reclamationNow: { now }), initial = try seed(writer)
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        let passes = writer.reclamationPasses
        now += 60_001
        current = try edit(writer, current, tree: &tree, size: 1)
        XCTAssertEqual(writer.reclamationPasses, passes)
        // Must not collide right before the >=32-minute 32-commit deltaPack cycle.
        now += 1_800_001
        current = try edit(writer, current, tree: &tree, size: 2)
        XCTAssertEqual(writer.reclamationPasses, passes)
        // Still falls back to a periodic reclamation pass after 60 minutes.
        now += 1_800_001
        current = try edit(writer, current, tree: &tree, size: 3)
        XCTAssertGreaterThan(writer.reclamationPasses, passes)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().manifest.token, current.manifest.token)
    }

}
