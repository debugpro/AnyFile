import XCTest
import Darwin
import CryptoKit
import SearchCore
@testable import FileIndex

final class RecoveryTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EM_RECOVERY_CRASH_BASE"] ?? "/private/tmp/em-recovery-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["EM_RECOVERY_CRASH_BASE"] == nil { try? FileManager.default.removeItem(at: base) }
    }
    func put(_ path: String, _ text: String = "data") throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func seed(_ writer: IndexWriter) throws -> PagedFileIndexSnapshot {
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000, strict: true, token: writer.nextToken())
        let canonical = try CanonicalScan(scan), pages = try canonical.pages(), ids = try EntryIdentities(pages: pages)
        let binding = try RootBinding.capture(root.path)
        let position = RecoveryPosition(binding: binding, eventID: max(1, binding.boundary()), lastFullScan: Date())
        let saved = try writer.commit(canonical.scanned, recovery: .full(token: scan.search.token, pages: pages, identities: ids, position: position))
        return PagedFileIndexSnapshot(manifest: saved.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: scan.search.count, rebuiltSearchRows: scan.search.count), identities: ids)
    }
    func restored(_ writer: IndexWriter) throws -> (RecoveryState, IncrementalTree, PagedFileIndexSnapshot) {
        let state = try XCTUnwrap(writer.recoveryHeader())
        var loaded = try store.loadTree()
        let ids = try writer.restoreIdentities(state: state, tree: &loaded.tree)
        let pages = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns).pages
        return (state, loaded.tree, PagedFileIndexSnapshot(manifest: loaded.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: loaded.tree.entries.count,
                rebuiltSearchRows: loaded.tree.entries.count), identities: ids))
    }
    func testPreparedCompactionKeepsNewerDeltasRecoveryAndReaderLease() throws {
        for name in ["foo/中文.txt", "foo.txt", "foo/child/cafe\u{301}.txt", "stable.txt"] { try put(name) }
        let writer = try IndexWriter(directory: store.directory)
        var current = try seed(writer), tree = try store.loadTree().tree
        let binding = try RootBinding.capture(root.path), fullScan = Date()
        let oldID = try XCTUnwrap(current.identities?.identity(at: root.path + "/foo/中文.txt"))
        func update(_ i: Int) throws {
            try put("new-\(i).txt", String(repeating: "a", count: i))
            _ = try tree.refresh(paths: [root.path + "/new-\(i).txt"], limit: 1000)
            current = try writer.commitPaged(previous: current, replacement: tree,
                changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken(),
                position: RecoveryPosition(binding: binding, eventID: UInt64(100 + i), lastFullScan: fullScan))
        }
        for i in 1...8 { try update(i) }
        let prepared = try PreparedCompaction(current, directory: writer.canonical), captured = current
        for i in 9...10 { try update(i) }
        let before = try XCTUnwrap(writer.recoveryHeader()), originalFiles = current.manifest.storageFiles
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer.installCompaction(prepared) { if $0 == .beforeCommit { throw Failure.injected } })
        XCTAssertEqual(try store.status().storageFiles, originalFiles)
        XCTAssertEqual(try store.load().metadata, try current.materialized().metadata)
        var lease: ReaderLease? = try ReaderLease(directory: store.directory)
        let manifest = try XCTUnwrap(writer.installCompaction(prepared))
        withExtendedLifetime(lease) {
            XCTAssertEqual(writer.lastWrite?.reclamation.deferred, true)
            for name in originalFiles { XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name).path)) }
        }
        XCTAssertEqual(manifest.token, current.manifest.token)
        XCTAssertEqual(manifest.base?.token, captured.manifest.token)
        XCTAssertEqual(manifest.deltas?.count, 2)
        XCTAssertEqual(manifest.completedAt, current.manifest.completedAt)
        let (after, _, restored) = try self.restored(writer)
        XCTAssertEqual(after.token, before.token); XCTAssertEqual(after.session, before.session)
        XCTAssertEqual(after.nextID, before.nextID); XCTAssertEqual(after.eventID, before.eventID)
        XCTAssertEqual(after.lastFullScan, before.lastFullScan)
        XCTAssertEqual(restored.path(for: oldID), root.path + "/foo/中文.txt")
        let flat = try current.materialized(), loaded = try store.load()
        XCTAssertEqual(loaded.search.archiveColumns(), flat.search.archiveColumns())
        XCTAssertEqual(loaded.parents, flat.parents); XCTAssertEqual(loaded.metadata, flat.metadata)
        XCTAssertNil(try writer.installCompaction(prepared), "a superseded prefix must not overwrite newer storage")
        lease = nil
        XCTAssertGreaterThan(writer.collectGarbage().removedFiles, 0)
        let complete = try XCTUnwrap(writer.installCompaction(PreparedCompaction(restored, directory: writer.canonical)))
        XCTAssertEqual(complete.formatVersion, 1); XCTAssertNil(complete.deltas); XCTAssertNil(complete.base)
        XCTAssertEqual(try self.restored(writer).0.eventID, before.eventID)
        XCTAssertEqual(try store.load().metadata, flat.metadata)
    }
    func testParentBindingMatchesLegacyAndPreservesCapturedTree() throws {
        let deep = (0..<20).map { "层-\($0)" }.joined(separator: "/")
        for name in [deep + "/cafe\u{301}.txt", "parent/child.txt", "sibling/child.txt", "top"] { try put(name) }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: "parent/child.txt")
        let writer = try IndexWriter(directory: store.directory), seeded = try seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        XCTAssertTrue(records.allSatisfy { $0.binding != nil })
        let encoded = try JSONEncoder().encode(records)
        let legacy = try JSONDecoder().decode([IdentityRecord].self, from: encoded)
        XCTAssertTrue(legacy.allSatisfy { $0.binding == nil }, "Temporary row coordinates must never enter the disk protocol")
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        XCTAssertTrue(fields.allSatisfy { Set($0.keys).isSubset(of: ["path", "id", "observation"]) })
        let original = try store.loadTree().tree
        let iterator = original.entries.makeIterator()
        var fast = original, slow = original, mixed = records
        var fastCounts: IdentityBindingReport?, legacyCounts: IdentityBindingReport?
        let pageRestore = try PagedFileIndexSnapshot.restoring(fast, columns: try store.loadTree().columns)
        let fastIDs = try EntryIdentities(state: state, records: records, tree: &fast,
            sharedPaths: pageRestore.paths, report: { fastCounts = $0 })
        let slowIDs = try EntryIdentities(state: state, records: legacy.reversed(), tree: &slow, report: { legacyCounts = $0 })
        XCTAssertEqual(fastCounts?.parentRows, records.count); XCTAssertEqual(fastCounts?.pathRows, 0)
        XCTAssertEqual(legacyCounts?.parentRows, 0); XCTAssertEqual(legacyCounts?.pathRows, records.count)
        // Legacy parents may precede new compact children in a mixed in-memory sequence.
        for index in mixed.indices where index % 2 == 0 { mixed[index].binding = nil }
        var mixedTree = original
        let mixedIDs = try EntryIdentities(state: state, records: mixed, tree: &mixedTree)
        for record in records {
            let identity = StableEntryID(session: state.session, value: record.id)
            XCTAssertEqual(fastIDs.path(for: identity), record.path)
            XCTAssertEqual(fastIDs.identity(at: record.path), slowIDs.identity(at: record.path))
            XCTAssertEqual(mixedIDs.identity(at: record.path), fastIDs.identity(at: record.path))
            XCTAssertEqual(seeded.path(for: identity), record.path)
            XCTAssertEqual(fast.entries[record.path]?.observation, record.observation)
            XCTAssertEqual(fast.entries[record.path]?.observation, slow.entries[record.path]?.observation)
            XCTAssertNil(original.entries[record.path]?.observation)
        }
        var wrongPaths = pageRestore.paths
        original.entries.forEachNode { id, _, _, _ in wrongPaths[id] = "/wrong" }
        var invalid = original
        XCTAssertThrowsError(try EntryIdentities(state: state, records: records, tree: &invalid, sharedPaths: wrongPaths))
        var captured = 0
        while let entry = iterator.next() { XCTAssertNil(entry.value.observation); captured += 1 }
        XCTAssertEqual(captured, records.count)
    }
    func testParentBindingRejectsForgedCoordinatesAndObservations() throws {
        try put("folder/child"); try put("other/child")
        let writer = try IndexWriter(directory: store.directory); _ = try seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        let row = try XCTUnwrap(records.firstIndex { $0.path == root.path + "/folder/child" })
        let parent = try XCTUnwrap(records[row].binding)
        let original = try store.loadTree().tree
        func reject(_ changed: [IdentityRecord]) {
            var tree = original
            XCTAssertThrowsError(try EntryIdentities(state: state, records: changed, tree: &tree))
            XCTAssertNil(original.entries[records[row].path]?.observation)
        }
        for hint in [IdentityRecord.Binding(parentRow: -2, name: parent.name),
                     .init(parentRow: row, name: parent.name), .init(parentRow: Int.max, name: parent.name),
                     .init(parentRow: -1, name: parent.name), .init(parentRow: parent.parentRow, name: "../child"),
                     .init(parentRow: parent.parentRow, name: "other-name")] {
            var changed = records; changed[row].binding = hint; reject(changed)
        }
        var changed = records
        changed[row] = .init(path: root.path + "/folder/missing", id: records[row].id, observation: records[row].observation,
                            binding: .init(parentRow: parent.parentRow, name: "missing"))
        reject(changed)
        changed[row] = .init(path: records[row].path, id: records[parent.parentRow].id,
                            observation: records[row].observation, binding: parent)
        reject(changed)
        let o = try XCTUnwrap(records[row].observation).object
        let wrong = EntryObservation(object: .init(device: o.device, inode: o.inode ^ 1,
            birthSeconds: o.birthSeconds, birthNanoseconds: o.birthNanoseconds, generation: o.generation, type: o.type), links: 1)
        changed[row] = .init(path: records[row].path, id: records[row].id, observation: wrong, binding: parent)
        reject(changed)
        // Even a corrupt tree with an existing child edge must reject a non-directory parent.
        var invalidTree = original
        let filePath = records[row].path
        let leaf = try XCTUnwrap(original.entries[filePath])
        invalidTree.entries[filePath + "/phantom"] = leaf
        let file = try invalidTree.entries.restoreIdentity(nil, at: filePath)
        XCTAssertThrowsError(try invalidTree.entries.restoreIdentity(nil, name: "phantom", parent: file.nodeID))
    }

    func testBindingRejectsCanonicalEquivalentButDifferentNameBytesWithoutPathCache() throws {
        try put("folder/café.txt")
        let writer = try IndexWriter(directory: store.directory); _ = try seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        let row = try XCTUnwrap(records.firstIndex { $0.path.hasSuffix(".txt") })
        let binding = try XCTUnwrap(records[row].binding)
        let alternate = recoveryPathEqual(binding.name, binding.name.precomposedStringWithCanonicalMapping)
            ? binding.name.decomposedStringWithCanonicalMapping : binding.name.precomposedStringWithCanonicalMapping
        XCTAssertFalse(recoveryPathEqual(binding.name, alternate))
        let parent = records[binding.parentRow].path
        let original = try store.loadTree()
        let pages = try PagedFileIndexSnapshot.restoring(original.tree, columns: original.columns, capturePaths: false)
        XCTAssertEqual(pages.paths.allocatedPages, 0)
        for compact in [true, false] {
            var altered = records, tree = original.tree
            altered[row] = IdentityRecord(path: parent + "/" + alternate, id: records[row].id,
                observation: records[row].observation,
                binding: compact ? .init(parentRow: binding.parentRow, name: alternate) : nil)
            XCTAssertThrowsError(try EntryIdentities(state: state, records: altered, tree: &tree))
        }
        var tree = original.tree
        let ids = try EntryIdentities(state: state, records: records, tree: &tree)
        for record in records {
            XCTAssertEqual(ids.path(for: StableEntryID(session: state.session, value: record.id)), record.path)
        }
    }
    func testAtomicIdentityCursorRollbackAndOfflineCompaction() throws {
        try put("folder/old.txt")
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        let original = try seed(writer!)
        let oldID = try XCTUnwrap(original.identities?.identity(at: root.path + "/folder/old.txt"))
        var (state, tree, snapshot) = try restored(writer!)
        XCTAssertEqual(snapshot.path(for: oldID), root.path + "/folder/old.txt")
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder/old.txt"), to: root.appendingPathComponent("folder/moved.txt"))
        _ = try tree.refresh(paths: [root.path + "/folder/old.txt", root.path + "/folder/moved.txt"], limit: 1000)
        let changes = DeltaSegment.changes(in: tree, paths: tree.changedPaths)
        let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer!.commitPaged(previous: snapshot, replacement: tree, changes: changes,
            token: writer!.nextToken(), position: position) { if $0 == .beforeCommit { throw Failure.injected } })
        let rolledBack = try restored(writer!)
        XCTAssertEqual(rolledBack.0.eventID, state.eventID)
        XCTAssertEqual(rolledBack.2.path(for: oldID), root.path + "/folder/old.txt")
        snapshot = try writer!.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer!.nextToken(), position: position)
        XCTAssertEqual(try restored(writer!).2.path(for: oldID), root.path + "/folder/moved.txt")
        state = try XCTUnwrap(writer!.recovery()?.0)
        let cursor = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
            .state(token: state.token, identities: snapshot.identities!)
        XCTAssertThrowsError(try writer!.savePosition(cursor) { if $0 == .beforeCommit { throw Failure.injected } })
        XCTAssertEqual(try writer!.recovery()?.0.eventID, state.eventID)
        writer = nil
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("offline"))
        _ = try store.compact()
        writer = try IndexWriter(directory: store.directory)
        let compacted = try restored(writer!)
        XCTAssertEqual(compacted.0.session, state.session)
        XCTAssertEqual(compacted.0.eventID, state.eventID)
        XCTAssertEqual(compacted.2.path(for: oldID), root.path + "/folder/moved.txt")
    }
    func testCheckpointEligibilityAndCorruptIdentityRejection() throws {
        try put("file.txt")
        let writer = try IndexWriter(directory: store.directory), snapshot = try seed(writer)
        let (state, records) = try XCTUnwrap(writer.recovery())
        XCTAssertTrue(state.canResume(binding: state.binding, manifest: snapshot.manifest, limit: 1000, interval: 300))
        XCTAssertFalse(state.canResume(binding: state.binding, manifest: snapshot.manifest, limit: 0, interval: 300))
        let expired = RecoveryState(token: state.token, session: state.session, nextID: state.nextID, binding: state.binding,
            eventID: state.eventID, lastFullScan: Date(timeIntervalSinceNow: -301))
        XCTAssertFalse(expired.canResume(binding: state.binding, manifest: snapshot.manifest, limit: 1000, interval: 300))
        let b = state.binding
        let changed = RootBinding(root: b.root, device: b.device, volumeUUID: b.volumeUUID, journalUUID: UUID().uuidString,
            mount: b.mount, relativeRoot: b.relativeRoot, object: b.object)
        XCTAssertTrue(b.preservesIdentity(changed))
        XCTAssertFalse(state.canResume(binding: changed, manifest: snapshot.manifest, limit: 1000, interval: 300))
        var tree = IncrementalTree(ScannedIndex(snapshot: try store.load()), storage: writer.storage)
        XCTAssertThrowsError(try EntryIdentities(state: state, records: records + records, tree: &tree))
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        // A corrupt declared count must not drive an enormous eager allocation.
        let validManifest = try store.status()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(validManifest)) as? [String: Any])
        fields["entryCount"] = 1_000_000_000
        let corruptManifest = try JSONSerialization.data(withJSONObject: fields).map { String(format: "%02x", $0) }.joined()
        try database.execute("UPDATE current_index SET manifest=X'\(corruptManifest)'")
        XCTAssertThrowsError(try writer.recovery())
        try database.replace(validManifest)
        try database.execute("UPDATE identity_nodes SET payload=zeroblob(length(payload))")
        XCTAssertThrowsError(try writer.recovery())
    }
    func testExpiredCheckpointStillPreservesIDsAndCorruptionRebuilds() throws {
        try put("folder/file.txt")
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        let seeded = try seed(writer!), (state, _) = try XCTUnwrap(writer!.recovery())
        let expired = RecoveryState(token: state.token, session: state.session, nextID: state.nextID, binding: state.binding,
            eventID: state.eventID, lastFullScan: Date(timeIntervalSinceNow: -400))
        try writer!.savePosition(expired); writer = nil
        let resident = try ResidentIndex(store: store, root: root.path)
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertEqual(try resident.view().0.identitySession, seeded.identitySession)
        resident.stop()
        do {
            let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
            try database.execute("UPDATE recovery_state SET payload=zeroblob(length(payload))")
        }
        let rebuilt = try ResidentIndex(store: store, root: root.path)
        defer { rebuilt.stop() }
        XCTAssertEqual(rebuilt.status().fullScans, 1)
        XCTAssertNotEqual(rebuilt.status().identitySession, seeded.identitySession)
        XCTAssertTrue(rebuilt.status().recovery.contains("invalid saved recovery"))
    }
    func testRecoveryTransactionProcessCrash() throws {
        if let process = dlopen(nil, RTLD_NOW) {
            let sanitized = dlsym(process, "__asan_init") != nil; dlclose(process)
            if sanitized { throw XCTSkip("SIGKILL XCTest subprocesses run in Release; macOS sanitizer launch restriction") }
        }
        if let stage = ProcessInfo.processInfo.environment["EM_RECOVERY_CRASH_STAGE"] {
            let writer = try IndexWriter(directory: store.directory)
            var (state, tree, snapshot) = try restored(writer)
            let checkpoint: (CommitPoint) throws -> Void = { if String(describing: $0) == stage { kill(getpid(), SIGKILL) } }
            let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
            if ["cursor", "migration"].contains(ProcessInfo.processInfo.environment["EM_RECOVERY_CRASH_MODE"] ?? "") {
                try writer.savePosition(position.state(token: state.token, identities: snapshot.identities!), checkpoint: checkpoint)
            } else {
                _ = try tree.refresh(paths: ProcessInfo.processInfo.environment["EM_RECOVERY_CRASH_MODE"] == "move" ? [root.path + "/folder", root.path + "/moved"] : [root.path + "/new.txt"], limit: 1000)
                _ = try writer.commitPaged(previous: snapshot, replacement: tree, changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths),
                    token: writer.nextToken(), position: position, checkpoint: checkpoint)
            }
            XCTFail("Child must be killed"); return
        }
        try put("old.txt")
        for mode in ["delta", "cursor", "migration", "move"] {
            let stages = (mode == "delta" || mode == "move") ? ["segmentDurable", "beforeCommit", "afterCommit", "beforeReclaim", "afterReclaim"] : ["beforeCommit", "afterCommit"]
            for stage in stages {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("new.txt"))
                for directory in ["folder", "moved"] { try? FileManager.default.removeItem(at: root.appendingPathComponent(directory)) }
                if mode == "move" { try put("folder/child.txt") }
                var writer: IndexWriter? = try IndexWriter(directory: store.directory)
                let original = try seed(writer!), state = try XCTUnwrap(writer!.recovery()?.0)
                if mode == "migration" { try makeLegacy(writer!) }
                writer = nil
                if mode == "delta" { try put("new.txt") }
                if mode == "move" { try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("moved")) }
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["-XCTest", "FileIndexTests.RecoveryTests/testRecoveryTransactionProcessCrash", Bundle(for: RecoveryTests.self).bundleURL.path]
                var environment = ProcessInfo.processInfo.environment
                environment["EM_RECOVERY_CRASH_BASE"] = base.path
                environment["EM_RECOVERY_CRASH_STAGE"] = stage
                environment["EM_RECOVERY_CRASH_MODE"] = mode
                child.environment = environment; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
                let exited = DispatchSemaphore(value: 0)
                child.terminationHandler = { _ in exited.signal() }; try child.run()
                if exited.wait(timeout: .now() + 15) == .timedOut { kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("Crash harness timed out"); return }
                XCTAssertEqual(child.terminationReason, .uncaughtSignal); XCTAssertEqual(child.terminationStatus, SIGKILL)
                writer = try IndexWriter(directory: store.directory)
                let recovered = try restored(writer!)
                let committed = stage != "segmentDurable" && stage != "beforeCommit"
                XCTAssertEqual(recovered.0.eventID, state.eventID + (committed ? 1 : 0))
                XCTAssertEqual(recovered.0.token, try store.status().token)
                XCTAssertEqual(recovered.0.session, original.identitySession)
                XCTAssertEqual(recovered.2.count, original.count + (mode == "delta" && committed ? 1 : 0))
                if mode == "move" {
                    let childID = try XCTUnwrap(original.identities?.identity(at: root.path + "/folder/child.txt"))
                    XCTAssertEqual(recovered.2.path(for: childID), root.path + (committed ? "/moved/child.txt" : "/folder/child.txt"))
                }
            }
        }
    }
    /// Build the previous release's actual JSON schema, not the new encoder's output.
    func makeLegacy(_ writer: IndexWriter) throws {
        let (_, records) = try XCTUnwrap(writer.recovery())
        let db = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute("CREATE TABLE entry_identity(path TEXT PRIMARY KEY, entry_id TEXT NOT NULL UNIQUE, payload BLOB NOT NULL)")
            for record in records {
                let json = try JSONEncoder().encode(record), payload = Data(SHA256.hash(data: json)) + json
                func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
                try db.execute("INSERT INTO entry_identity VALUES(CAST(X'\(hex(Data(record.path.utf8)))' AS TEXT),'\(record.id)',X'\(hex(payload))')")
            }
            try db.execute("DROP TABLE identity_nodes")
            try db.execute("PRAGMA user_version=3")
            try db.execute("COMMIT")
        } catch { try? db.execute("ROLLBACK"); throw error }
    }
    func testCompactIdentityCodecAndGraphValidation() throws {
        let binding = try RootBinding.capture(root.path)
        let state = RecoveryState(token: .init(generation: 1), session: UUID(), nextID: UInt64.max,
                                  binding: binding, eventID: 1, lastFullScan: Date())
        let object = ObjectObservation(device: UInt64.max, inode: UInt64.max, birthSeconds: -12,
            birthNanoseconds: 999_999_999, generation: UInt32.max, type: 0o100000)
        let node = IdentityNode(id: UInt64(Int64.max) + 1, parent: 0, name: "中文\n'file", observation: EntryObservation(object: object, links: 2))
        let bytes = try node.encoded()
        XCTAssertEqual(bytes.count, 76)
        XCTAssertEqual(try IdentityNode.decode(id: node.id, parent: 0, name: node.name, payload: bytes), node)
        XCTAssertThrowsError(try IdentityNode.decode(id: node.id + 1, parent: 0, name: node.name, payload: bytes))
        XCTAssertThrowsError(try IdentityNode.decode(id: node.id, parent: 3, name: node.name, payload: bytes))
        XCTAssertThrowsError(try IdentityNode.decode(id: node.id, parent: 0, name: "changed", payload: bytes))
        var corrupt = bytes; corrupt[corrupt.count - 1] ^= 1
        XCTAssertThrowsError(try IdentityNode.decode(id: node.id, parent: 0, name: node.name, payload: corrupt))
        XCTAssertThrowsError(try IdentityNode.decode(id: node.id, parent: 0, name: node.name, payload: Data(bytes.dropLast())))
        let empty = IdentityNode(id: 1, parent: 0, name: "folder", observation: nil)
        XCTAssertEqual(try empty.encoded().count, 34)
        func item(_ id: UInt64, _ parent: UInt64, _ name: String) -> IdentityNode {
            IdentityNode(id: id, parent: parent, name: name, observation: nil)
        }
        for bad in [[item(1, 2, "orphan")], [item(1, 2, "a"), item(2, 1, "b")],
                    [item(1, 0, "same"), item(2, 0, "same")], [empty, empty],
                    [node, item(2, node.id, "child-of-file")]] {
            XCTAssertThrowsError(try IdentityNode.records(bad, state: state))
        }
        let chain = (1...1000).map { item(UInt64($0), UInt64($0 - 1), "a") }
        XCTAssertEqual(try IdentityNode.records(chain.reversed(), state: state).count, 1000)
    }
    func testBorrowedIdentityCodecAgainstIndependentBytesAndMalformedBodies() throws {
        let id = UInt64.max - 1, parent = UInt64.max - 2, name = "文é\u{301}🗂"
        let observation = EntryObservation(object: ObjectObservation(device: 123, inode: UInt64.max,
            birthSeconds: -123, birthNanoseconds: 456, generation: 789, type: 0o100000), links: UInt16.max)
        let node = IdentityNode(id: id, parent: parent, name: name, observation: observation)
        var body = BinaryWriter()
        body.integer(UInt8(1)); body.integer(UInt8(1))
        body.integer(UInt64(123)); body.integer(UInt64.max); body.integer(Int64(-123)); body.integer(Int64(456))
        body.integer(UInt32(789)); body.integer(UInt32(0o100000)); body.integer(UInt16.max)
        func signed(_ bytes: Data) -> Data {
            var header = BinaryWriter(); header.integer(id); header.integer(parent); header.bytes(Data(name.utf8))
            return Data(SHA256.hash(data: header.data + bytes)) + bytes
        }
        let expected = signed(body.data)
        XCTAssertEqual(try node.encoded(), expected)
        for offset in 0..<8 {
            let buffer = Data(repeating: 0xff, count: offset) + expected + Data([0xff])
            try buffer.withUnsafeBytes { bytes in
                let borrowed = UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + expected.count)])
                XCTAssertEqual(try IdentityNode.decode(id: id, parent: parent, name: name, payload: borrowed), node)
            }
        }
        for length in 0...80 where length != expected.count {
            let malformed = Data(expected.prefix(length)) + Data(repeating: 0, count: max(0, length - expected.count))
            XCTAssertThrowsError(try IdentityNode.decode(id: id, parent: parent, name: name, payload: malformed))
        }
        // Valid checksums must not hide invalid versions, flag/length pairs or nanoseconds.
        var version = body.data; version[0] = 2
        var flag = body.data; flag[1] = 0
        var unknownFlag = body.data; unknownFlag[1] = 2
        var nanos = body.data
        withUnsafeBytes(of: Int64(1_000_000_000).littleEndian) { nanos.replaceSubrange(26..<34, with: $0) }
        for malformed in [version, flag, unknownFlag, nanos, Data([1, 1])] {
            XCTAssertThrowsError(try IdentityNode.decode(id: id, parent: parent, name: name, payload: signed(malformed)))
        }
        XCTAssertEqual(try IdentityNode.decode(id: id, parent: parent, name: name, payload: signed(Data([1, 0]))).observation, nil)
    }
    func testIdentityGraphSparseIDsSharedAncestorsAndInvalidPaths() throws {
        let binding = try RootBinding.capture(root.path)
        let state = RecoveryState(token: .init(generation: 1), session: UUID(), nextID: UInt64.max,
                                  binding: binding, eventID: 1, lastFullScan: Date())
        func item(_ id: UInt64, _ parent: UInt64, _ name: String) -> IdentityNode {
            IdentityNode(id: id, parent: parent, name: name, observation: nil)
        }
        let high = UInt64.max - 1
        let graph = [item(7, 99, "child"), item(99, high, "nested"), item(3, high, "sibling"),
                     item(high, 0, "parent"), item(15, 0, "other")]
        let expected = [UInt64(7): "/parent/nested/child", 99: "/parent/nested", 3: "/parent/sibling", high: "/parent", 15: "/other"]
        for ordered in [graph, Array(graph.reversed()), Array(graph.dropFirst()) + [graph[0]]] {
            let records = try IdentityNode.records(ordered, state: state)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.path) }), expected.mapValues { root.path + $0 })
        }
        for bad in [[item(1, 0, "ok"), item(2, 3, "a"), item(3, 2, "b")],
                    [item(1, 0, "é"), item(2, 0, "e\u{301}")],
                    [item(1, 0, String(repeating: "x", count: 4096))],
                    [item(high, 0, "ok"), item(2, high - 1, "orphan")],
                    [item(UInt64.max, 0, "out-of-range")]] {
            XCTAssertThrowsError(try IdentityNode.records(bad, state: state))
        }
        XCTAssertTrue(try IdentityNode.records([], state: state).isEmpty)
    }
    func testIdentitySQLiteBorrowedColumnsRejectInvalidStorageTypesAndLengths() throws {
        try put("file.txt")
        let writer = try IndexWriter(directory: store.directory)
        _ = try seed(writer)
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        try database.execute("PRAGMA ignore_check_constraints=ON")
        for update in ["parent_id='12345678'", "entry_id=X'01'", "parent_id=X'01'", "payload='invalid'",
                       "name=CAST(X'FF' AS TEXT)", "name=X'616263'", "payload=zeroblob(77)"] {
            try database.execute("BEGIN")
            do {
                try database.execute("UPDATE identity_nodes SET \(update)")
                XCTAssertThrowsError(try database.recovery(), update)
                var tree = try store.loadTree().tree
                let state = try XCTUnwrap(database.recoveryHeader())
                XCTAssertThrowsError(try database.restoreIdentities(state: state, tree: &tree), update)
                try database.execute("ROLLBACK")
            } catch { try? database.execute("ROLLBACK"); throw error }
        }
        XCTAssertEqual(try writer.recovery()?.1.count, 1)
    }
    func testLegacyIdentityMigrationRollbackAndDeltaCommit() throws {
        try put("folder/中文'file.txt")
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        let snapshot = try seed(writer!), (state, records) = try XCTUnwrap(writer!.recovery())
        try makeLegacy(writer!); writer = nil
        writer = try IndexWriter(directory: store.directory)
        XCTAssertEqual(try writer!.recovery()?.1.count, records.count)
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer!.savePosition(state) { if $0 == .beforeCommit { throw Failure.injected } })
        let db = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        XCTAssertNoThrow(try db.execute("SELECT path FROM entry_identity"))
        XCTAssertThrowsError(try db.execute("SELECT name FROM identity_nodes"))
        var (_, tree, _) = try restored(writer!)
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        _ = try tree.refresh(paths: [root.path + "/folder", root.path + "/renamed"], limit: 1000)
        let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
        _ = try writer!.commitPaged(previous: snapshot, replacement: tree, changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths),
                                    token: writer!.nextToken(), position: position)
        let migrated = try restored(writer!)
        XCTAssertNoThrow(try db.execute("SELECT name FROM identity_nodes"))
        XCTAssertThrowsError(try db.execute("SELECT path FROM entry_identity"))
        XCTAssertEqual(migrated.0.session, state.session)
        XCTAssertEqual(migrated.0.eventID, state.eventID + 1)
        for record in records {
            let identity = StableEntryID(session: state.session, value: record.id)
            XCTAssertEqual(migrated.2.path(for: identity), record.path.replacingOccurrences(of: "/folder", with: "/renamed"))
        }
    }
    func testDirectoryRenameReusesDescendantIdentityRows() throws {
        for i in 0..<20 { try put("folder/file-\(i)") }
        let writer = try IndexWriter(directory: store.directory), snapshot = try seed(writer)
        var (state, tree, _) = try restored(writer)
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        _ = try tree.refresh(paths: [root.path + "/folder", root.path + "/renamed"], limit: 1000)
        let changes = DeltaSegment.changes(in: tree, paths: tree.changedPaths), old = snapshot.identities!
        let identities = try old.applying(changes, root: root.path)
        let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
        let update = try RecoveryUpdate.delta(token: writer.nextToken(), changes: changes, previous: old, identities: identities, entries: tree.entries, position: position)
        var written: [IdentityNode] = [], removed: [UInt64] = []
        try update.forEachMutation { mutation in
            switch mutation {
            case .upsert(let record): written.append(record)
            case .remove(let id): removed.append(id)
            }
        }
        XCTAssertEqual(written.count, 1)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(written.first?.name, "renamed")
        _ = try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer.nextToken(), position: position)
        let loaded = try restored(writer)
        XCTAssertEqual(loaded.1.entries.count, 21)
        for i in 0..<20 {
            let identity = try XCTUnwrap(old.identity(at: root.path + "/folder/file-\(i)"))
            XCTAssertEqual(loaded.2.path(for: identity), root.path + "/renamed/file-\(i)")
        }
    }

    func testReplacedDirectoryRebindsUnchangedChildren() throws {
        try put("folder/child/file.txt")
        try put("folder/direct.txt")
        let writer = try IndexWriter(directory: store.directory), snapshot = try seed(writer)
        var (state, tree, _) = try restored(writer)
        let oldParent = snapshot.identities!.identity(at: root.path + "/folder")!
        let child = snapshot.identities!.identity(at: root.path + "/folder/child")!
        let leaf = snapshot.identities!.identity(at: root.path + "/folder/child/file.txt")!
        let old = base.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: old)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        for name in ["child", "direct.txt"] {
            try FileManager.default.moveItem(at: old.appendingPathComponent(name), to: root.appendingPathComponent("folder/" + name))
        }
        _ = try tree.refresh(paths: [root.path + "/folder"], limit: 1000)
        let changes = DeltaSegment.changes(in: tree, paths: tree.changedPaths)
        XCTAssertFalse(changes.contains { $0.relativePath == "folder/child/file.txt" })
        let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
        // Recovery updates may receive an independently rebuilt search tree.
        // Its local coordinates must never be resolved in the identity tree.
        let ids = try snapshot.identities!.applying(changes, root: root.path)
        var unrelated = EntryTable(root: root.path)
        unrelated[root.path + "/coordinate-padding"] = try XCTUnwrap(tree.entries[root.path + "/folder/direct.txt"])
        for (path, entry) in tree.entries { unrelated[path] = entry }
        func mutations(_ entries: EntryTable) throws -> [UInt64: IdentityNode] {
            let update = try RecoveryUpdate.delta(token: snapshot.manifest.token, changes: changes,
                previous: snapshot.identities!, identities: ids, entries: entries, position: position)
            var nodes: [UInt64: IdentityNode] = [:]
            try update.forEachMutation { if case .upsert(let node) = $0 { nodes[node.id] = node } }
            return nodes
        }
        let rebound = try mutations(unrelated)
        XCTAssertEqual(rebound, try mutations(tree.entries))
        XCTAssertEqual(rebound[child.value]?.parent, ids.identity(at: root.path + "/folder")?.value)
        let updated = try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer.nextToken(), position: position)
        XCTAssertNotEqual(updated.identities!.identity(at: root.path + "/folder"), oldParent)
        let restored = try restored(writer)
        XCTAssertEqual(restored.2.path(for: child), root.path + "/folder/child")
        XCTAssertEqual(restored.2.path(for: leaf), root.path + "/folder/child/file.txt")
        XCTAssertNil(restored.2.path(for: oldParent))
    }

}
