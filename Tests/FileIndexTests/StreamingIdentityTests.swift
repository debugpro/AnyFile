import XCTest
import SearchCore
@testable import FileIndex

final class StreamingIdentityTests: XCTestCase {
    private func fixture() throws -> RecoveryTests {
        let fixture = RecoveryTests(); try fixture.setUpWithError()
        addTeardownBlock { try fixture.tearDownWithError() }
        return fixture
    }
    func testStreamedBindingsMatchLegacyWithMappedObservationsAndOldReaders() throws {
        let f = try fixture()
        for name in ["folder/café.txt", "folder/nested/中文", "top"] { try f.put(name) }
        try FileManager.default.linkItem(at: f.root.appendingPathComponent("top"), to: f.root.appendingPathComponent("hard-link"))
        let writer = try IndexWriter(directory: f.store.directory), seeded = try f.seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        let original = try f.store.loadTree().tree
        var tree = original, report: IdentityBindingReport?
        let ids = try writer.restoreIdentities(state: state, tree: &tree, report: { report = $0 })
        XCTAssertEqual(report?.parentRows, records.count); XCTAssertEqual(report?.pathRows, 0)
        XCTAssertEqual(tree.entries.mappedRecordRows, records.count)
        for record in records {
            XCTAssertEqual(ids.identity(at: record.path), seeded.identities?.identity(at: record.path))
            XCTAssertEqual(ids.path(for: StableEntryID(session: state.session, value: record.id)), record.path)
            XCTAssertEqual(tree.entries[record.path]?.observation, record.observation)
            XCTAssertNil(original.entries[record.path]?.observation)
        }
        // Previous JSON schema still uses its fully validated compatibility path.
        try f.makeLegacy(writer)
        var legacyTree = original
        let legacy = try writer.restoreIdentities(state: state, tree: &legacyTree, report: { report = $0 })
        XCTAssertEqual(report?.pathRows, records.count)
        for record in records { XCTAssertEqual(legacy.identity(at: record.path), ids.identity(at: record.path)) }
    }
    func testBothPassesUseOneSQLiteSnapshotAndRejectLaterCorruption() throws {
        let f = try fixture(); try f.put("folder/child")
        let writer = try IndexWriter(directory: f.store.directory); _ = try f.seed(writer)
        let state = try XCTUnwrap(writer.recoveryHeader()), original = try f.store.loadTree().tree
        let path = f.store.directory.appendingPathComponent("manifest.sqlite").path
        let reader = try ManifestDatabase(path: path, writable: false)
        let editor = try ManifestDatabase(path: path, writable: true)
        var tree = original
        let ids = try reader.restoreIdentities(state: state, tree: &tree, afterBinding: {
            try editor.execute("UPDATE identity_nodes SET payload=zeroblob(length(payload))")
        })
        XCTAssertNotNil(ids.identity(at: f.root.path + "/folder/child"))
        tree = original
        XCTAssertThrowsError(try reader.restoreIdentities(state: state, tree: &tree))
        XCTAssertNil(original.entries[f.root.path + "/folder/child"]?.observation)
        // A failed restore must release its savepoint so the connection is reusable.
        XCTAssertEqual(try reader.recoveryHeader()?.token, state.token)
    }
    func testCompactEdgesValidateSparseIDsCyclesDuplicatesNamesAndPathBounds() throws {
        let f = try fixture(), binding = try RootBinding.capture(f.root.path)
        let state = RecoveryState(token: SnapshotToken(), session: UUID(), nextID: .max,
            binding: binding, eventID: 1, lastFullScan: Date())
        let directory = TreeEntry(kind: 1, metadata: EntryMetadata(device: 1, inode: 2, size: 0,
            modificationSeconds: -1, modificationNanoseconds: 0, mode: 0o040755))
        var table = EntryTable(root: f.root.path)
        table[f.root.path + "/parent"] = directory
        table[f.root.path + "/parent/café"] = directory
        let high = UInt64.max - 1
        func resolve(_ nodes: [(UInt64, UInt64, String)], in entries: EntryTable? = nil) throws -> (PagedIdentityMap, PagedIdentityMap) {
            var graph = RecoveryIdentityEdges()
            for (id, parent, name) in nodes { try graph.append(id: id, parent: parent, name: name, state: state) }
            let maps = try graph.bindings(in: entries ?? table)
            return (maps.local, maps.stable)
        }
        let maps = try resolve([(7, high, "café"), (high, 0, "parent")])
        XCTAssertEqual(maps.1[7], table.localNode(at: f.root.path + "/parent/café"))
        XCTAssertLessThanOrEqual(maps.1.allocatedPages, 2)
        for invalid: [(UInt64, UInt64, String)] in [
            [(high, 0, "parent"), (high, 0, "parent")],
            [(high, 7, "parent"), (7, high, "café")],
            [(high, 0, "parent"), (7, 9, "café")],
            [(high, 0, "parent"), (7, 0, "parent")],
            [(high, 0, "parent"), (7, high, "cafe\u{301}")],
            [(high, 0, "parent"), (7, high, "../escape")],
            [(UInt64.max, 0, "parent"), (7, high, "café")]
        ] { XCTAssertThrowsError(try resolve(invalid)) }
        var deep = EntryTable(root: f.root.path), edges: [(UInt64, UInt64, String)] = [], parent: UInt64 = 0
        for row in 1...1000 {
            parent = deep.insert(name: "a", entry: directory, parent: parent)
            edges.append((UInt64(row), UInt64(row - 1), "a"))
        }
        XCTAssertEqual(try resolve(edges.reversed(), in: deep).0.count, 1000)
        let longName = String(repeating: "x", count: 4096)
        var long = EntryTable(root: f.root.path); long[f.root.path + "/" + longName] = directory
        XCTAssertThrowsError(try resolve([(1, 0, longName)], in: long))
        XCTAssertEqual(try resolve([], in: EntryTable(root: f.root.path)).0.count, 0)
    }
    func testChecksummedObservationMismatchAndChangedCheckpointAreRejected() throws {
        let f = try fixture(); try f.put("file")
        let writer = try IndexWriter(directory: f.store.directory); _ = try f.seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        let record = try XCTUnwrap(records.first), observation = try XCTUnwrap(record.observation)
        let o = observation.object
        let wrong = EntryObservation(object: ObjectObservation(device: o.device, inode: o.inode ^ 1,
            birthSeconds: o.birthSeconds, birthNanoseconds: o.birthNanoseconds,
            generation: o.generation, type: o.type), links: observation.links)
        let node = IdentityNode(id: record.id, parent: 0, name: "file", observation: wrong)
        let db = try ManifestDatabase(path: f.store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        try db.execute("BEGIN IMMEDIATE")
        try db.replaceRecovery(RecoveryUpdate(state: state, replaceAll: true, records: [node]))
        try db.execute("COMMIT")
        var tree = try f.store.loadTree().tree
        XCTAssertThrowsError(try writer.restoreIdentities(state: state, tree: &tree))
        let changed = RecoveryState(token: state.token, session: UUID(), nextID: state.nextID,
            binding: state.binding, eventID: state.eventID, lastFullScan: state.lastFullScan)
        XCTAssertThrowsError(try writer.restoreIdentities(state: changed, tree: &tree))
    }
    func testStreamingFailureRollsBackRowsManifestAndEventCheckpoint() throws {
        enum Failure: Error { case injected }
        let f = try fixture()
        try f.put("folder/child"); try f.put("unchanged")
        let writer = try IndexWriter(directory: f.store.directory), seeded = try f.seed(writer)
        let (state, original) = try XCTUnwrap(writer.recovery())
        let removed = try XCTUnwrap(original.first)
        try f.put("new-file")
        for replaceAll in [false, true] {
            let scan = try DirectoryIndexer.scan(root: f.root.path, excluding: writer.storage,
                limit: 1000, strict: true, token: writer.nextToken())
            let proposed = RecoveryState(token: scan.search.token, session: state.session,
                nextID: state.nextID + 1, binding: state.binding, eventID: state.eventID + 1,
                lastFullScan: state.lastFullScan)
            let update = RecoveryUpdate(state: proposed, replaceAll: replaceAll, stream: { visit in
                try visit(.remove(removed.id))
                try visit(.upsert(IdentityNode(id: state.nextID, parent: 0, name: "new-file", observation: nil)))
                throw Failure.injected
            })
            XCTAssertThrowsError(try writer.commit(scan, recovery: update)) { error in
                guard case Failure.injected = error else { return XCTFail("unexpected failure: \(error)") }
            }
            let restored = try f.restored(writer)
            XCTAssertEqual(restored.0.token, state.token)
            XCTAssertEqual(restored.0.eventID, state.eventID)
            XCTAssertEqual(restored.0.nextID, state.nextID)
            XCTAssertEqual(restored.0.session, state.session)
            XCTAssertEqual(restored.2.manifest.token, seeded.manifest.token)
            XCTAssertEqual(restored.1.entries.count, original.count)
            XCTAssertNil(restored.2.identities?.identity(at: f.root.path + "/new-file"))
            for record in original {
                XCTAssertEqual(restored.2.identities?.identity(at: record.path)?.value, record.id)
                XCTAssertEqual(restored.1.entries[record.path]?.observation, record.observation)
            }
        }
    }
}
