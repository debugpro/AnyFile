import XCTest
import Darwin
@testable import SearchCore
@testable import FileIndex

/// Exercises the real manifest transaction and on-disk base/tail loader, rather
/// than only the independent column codecs.
final class MappedStoreIntegrationTests: XCTestCase {
    func testCompositeUpdatesPersistCompactAndContinueWithOldQueriesHeld() throws {
        for row in 0..<120 { try put(String(format: "dir/file-%03d.txt", row)) }
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true), oldQuery = try held.query(SearchRequest(literal: "file"))
        let expectedOld = oldQuery.allEntryIDs()
        var loaded = try store.loadTree(), current = try XCTUnwrap(loaded.mappedSnapshot)
        for generation in 0..<3 {
            try put("dir/file-005-new-\(generation).txt", "new contents")
            try put("dir/中文.txt", "updated-\(generation)")
            try FileManager.default.removeItem(at: root.appendingPathComponent(String(format: "dir/file-%03d.txt", generation + 30)))
            if generation == 1 {
                try FileManager.default.moveItem(at: root.appendingPathComponent("dir/file-020.txt"),
                    to: root.appendingPathComponent("dir/改名.txt"))
            }
            _ = try loaded.tree.refresh(paths: [root.path + "/dir"], limit: 1000)
            current = try writer.commitPaged(previous: current, replacement: loaded.tree,
                changes: DeltaSegment.changes(in: loaded.tree, paths: loaded.tree.changedPaths), token: writer.nextToken())
            loaded.tree.entries = current.identities!.entryTable
            XCTAssertTrue(current.pages.contains { $0.search.fragments != nil })
            try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), current)
            let reference = try PagedFileIndexSnapshot.initial(manifest: current.manifest, tree: loaded.tree)
            for sort in BrowseSort.allCases {
                for ascending in [true, false] {
                    func result(_ snapshot: PagedFileIndexSnapshot) throws -> BrowseResult {
                        try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "*.txt", sort: sort,
                            ascending: ascending, selection: nil, cancellation: CancellationToken())
                    }
                    XCTAssertEqual(try result(current).hits(offset: 0, count: 512).map(\.path),
                        try result(reference).hits(offset: 0, count: 512).map(\.path))
                }
            }
            XCTAssertEqual(oldQuery.allEntryIDs(), expectedOld)
            if generation == 1 {
                let before = current
                let prepared = try PreparedCompaction(current, directory: writer.canonical)
                let installed = try XCTUnwrap(writer.installCompactionState(prepared))
                loaded = try XCTUnwrap(installed.restored)
                current = try XCTUnwrap(loaded.mappedSnapshot)
                try assertEqual(current, before)
                XCTAssertTrue(current.pages.allSatisfy { $0.search.hasMappedNames })
            }
        }
        XCTAssertEqual(expectedOld.count, 120)
        XCTAssertNil(held.address(atPath: root.path + "/dir/file-005-new-0.txt"))
        XCTAssertEqual(oldQuery.allEntryIDs(), expectedOld)
    }

    func testPackedTransactionsPreserveMovesLinksUnicodeQueriesAndRecoveryCursor() throws {
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true), heldIDs = try held.query(SearchRequest(literal: "")).allEntryIDs()
        var current = held, tree = try store.loadTree().tree
        for step in 0..<12 {
            if step == 2 {
                try FileManager.default.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("archive"))
            }
            if step == 3 {
                try FileManager.default.linkItem(at: root.appendingPathComponent("a.txt"), to: root.appendingPathComponent("hardlink.txt"))
            }
            if step == 5 {
                try FileManager.default.moveItem(at: root.appendingPathComponent("archive"), to: root.appendingPathComponent("dir"))
                try FileManager.default.removeItem(at: root.appendingPathComponent("hardlink.txt"))
            }
            try put("created-\(step).txt", "generation \(step)")
            if step > 0 { try FileManager.default.removeItem(at: root.appendingPathComponent("created-\(step - 1).txt")) }
            try put("a.txt", String(repeating: "x", count: step + 1))
            _ = try tree.refresh(paths: [], limit: 1000, shallowDirectories: [root.path])
            let state = try XCTUnwrap(writer.recoveryHeader())
            let position = RecoveryPosition(binding: state.binding, eventID: state.eventID + 1, lastFullScan: state.lastFullScan)
            current = try writer.commitPaged(previous: current, replacement: tree,
                changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken(), position: position)
            tree.entries = current.identities!.entryTable; tree.discardCommittedChanges()
            if step % 4 == 3 {
                // Exercise packs independently of size policy, using real inode
                // observations and directory moves in a small filesystem fixture.
                let (bytes, reference) = try DeltaPack.encode(ArraySlice(XCTUnwrap(current.manifest.deltas)), directory: writer.canonical)
                try bytes.write(to: writer.canonical.appendingPathComponent(reference.file))
                let old = current.manifest
                let manifest = IndexManifest(formatVersion: 5, token: old.token, root: old.root,
                    startedAt: old.startedAt, completedAt: old.completedAt, entryCount: old.entryCount,
                    coverage: old.coverage, segment: old.segment, segmentBytes: old.segmentBytes,
                    normalization: old.normalization, base: old.base, deltas: [reference])
                try ManifestDatabase(path: writer.canonical.appendingPathComponent("manifest.sqlite").path, writable: true).replace(manifest)
                current = PagedFileIndexSnapshot(manifest: manifest, pages: current.pages,
                    memoryUpdate: current.memoryUpdate, identities: current.identities)
                _ = writer.collectGarbage()
            }
            let restored = try store.loadTree(), snapshot = try XCTUnwrap(restored.mappedSnapshot)
            try assertEqual(snapshot, current)
            try assertReplayAcrossBudgets(snapshot)
            XCTAssertEqual(try writer.recoveryHeader()?.eventID, position.eventID)
            XCTAssertEqual(try held.query(SearchRequest(literal: "")).allEntryIDs(), heldIDs)
        }
    }

    private var directory: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        if let path = ProcessInfo.processInfo.environment["EM_MAPPED_CRASH_BASE"],
           let index = ProcessInfo.processInfo.environment["EM_MAPPED_CRASH_INDEX"] {
            directory = URL(fileURLWithPath: path); root = directory.appendingPathComponent("source")
            store = PersistentIndexStore(directory: URL(fileURLWithPath: index)); return
        }
        directory = URL(fileURLWithPath: "/private/tmp/em-mapped-store-" + UUID().uuidString)
        root = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: directory.appendingPathComponent("index"))
        for name in ["a.txt", "dir/cafe\u{301}.txt", "dir/中文.txt", "z.dat"] { try put(name) }
    }
    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["EM_MAPPED_CRASH_BASE"] == nil {
            try? FileManager.default.removeItem(at: directory)
        }
    }
    private func put(_ name: String, _ contents: String = "data") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }
    private func seed(_ writer: IndexWriter, mapped: Bool, limit: Int = 1000) throws -> PagedFileIndexSnapshot {
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: limit,
            strict: true, token: writer.nextToken())
        let canonical = try CanonicalScan(scan)
        let tree = IncrementalTree(canonical.scanned, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(tree)
        let ids = try EntryIdentities(pages: pages, entries: tree.entries)
        let position = RecoveryPosition(binding: try RootBinding.capture(root.path), eventID: 100, lastFullScan: Date())
        if mapped {
            return try writer.commitMapped(pages: pages, identities: ids, root: root.path, coverage: scan.coverage,
                token: scan.search.token, startedAt: scan.startedAt,
                recovery: position.state(token: scan.search.token, identities: ids)).mappedSnapshot!
        }
        let saved = try writer.commit(canonical.scanned,
            recovery: .full(token: scan.search.token, pages: pages, identities: ids, position: position))
        return PagedFileIndexSnapshot(manifest: saved.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: tree.entries.count,
                rebuiltSearchRows: tree.entries.count), identities: ids)
    }
    private func assertEqual(_ actual: PagedFileIndexSnapshot, _ expected: PagedFileIndexSnapshot,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let a = try actual.materialized(), b = try expected.materialized()
        XCTAssertEqual(a.search.archiveColumns(), b.search.archiveColumns(), file: file, line: line)
        XCTAssertEqual(a.parents, b.parents, file: file, line: line)
        XCTAssertEqual(a.metadata, b.metadata, file: file, line: line)
        let ids = try XCTUnwrap(expected.identities)
        for row in 0..<actual.count {
            let path = expected.path(at: row)
            XCTAssertEqual(actual.identity(at: row), ids.identity(at: path), file: file, line: line)
            XCTAssertEqual(actual.parentIdentity(at: row),
                ids.identity(at: (path as NSString).deletingLastPathComponent), file: file, line: line)
        }
        ids.entryTable.forEachNode { _, path, _, entry in
            XCTAssertEqual(actual.identities?.identity(at: path), ids.identity(at: path), file: file, line: line)
            XCTAssertEqual(actual.identities?.record(at: path)?.observation, entry.observation, file: file, line: line)
        }
    }
    /// Force flushes on both sides of real persisted transactions, including an
    /// oversized transaction between small batches. All externally visible rows,
    /// metadata, observations and identities must match ordinary live commits.
    private func assertReplayAcrossBudgets(_ snapshot: PagedFileIndexSnapshot, expectedRebuilds: Double? = nil) throws {
        let deltas = try XCTUnwrap(snapshot.manifest.deltas)
        XCTAssertFalse(deltas.isEmpty)
        let sizes = deltas.map(\.bytes), total = sizes.reduce(0, +)
        let mapping = try ReadOnlyMapping(url: store.directory.appendingPathComponent(snapshot.manifest.segment),
            expectedBytes: snapshot.manifest.segmentBytes)
        let base = try MappedBaseFormat.decode(mapping.bytes)
        let secondSize = sizes.count > 1 ? sizes[1] : 1
        let boundaries: Set<Int> = [1, max(1, sizes[0] - 1), sizes[0],
            sizes[0] + secondSize - 1, (sizes.max() ?? 1) + 1, max(1, total / 2), total]
        for budget in boundaries.sorted() {
            var profile: [String: Double] = [:]
            let loaded = try store.restoreMapped(manifest: snapshot.manifest, base: base,
                queryBatchByteLimit: budget, profile: { profile = $0 })
            if let expectedRebuilds { XCTAssertEqual(profile["tailQueryRebuilds"], expectedRebuilds) }
            try assertEqual(XCTUnwrap(loaded.mappedSnapshot), snapshot)
        }
        XCTAssertThrowsError(try store.restoreMapped(manifest: snapshot.manifest, base: base, queryBatchByteLimit: 0))
    }
    private func identityRows() throws -> Int {
        try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
            .scalarInt("SELECT count(*) FROM identity_nodes")
    }
    private func crashView(_ writer: IndexWriter) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var loaded = try store.loadTree()
        if let snapshot = loaded.mappedSnapshot { return (loaded.tree, snapshot) }
        let state = try XCTUnwrap(writer.recoveryHeader())
        let ids = try writer.restoreIdentities(state: state, tree: &loaded.tree)
        let pages = try PagedFileIndexSnapshot.build(loaded.tree)
        return (loaded.tree, PagedFileIndexSnapshot(manifest: loaded.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                rebuiltRows: loaded.tree.entries.count, rebuiltSearchRows: loaded.tree.entries.count), identities: ids))
    }
    private func growing(_ entry: TreeEntry, by bytes: UInt64) -> TreeEntry {
        let m = entry.metadata
        return TreeEntry(kind: entry.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
            size: m.size + bytes, modificationSeconds: m.modificationSeconds,
            modificationNanoseconds: m.modificationNanoseconds, mode: m.mode), observation: entry.observation)
    }
    func testDotOnlyPrefixImageNamesSurviveMappedBuildAndReopen() throws {
        let names = ["..PNG", "...jpeg", ".hidden.HeIc", "image..PNG"]
        for name in names { try put(name) }
        let writer = try IndexWriter(directory: store.directory), saved = try seed(writer, mapped: true)
        let restored = try XCTUnwrap(store.loadTree().mappedSnapshot)
        try assertEqual(restored, saved)
        for name in names {
            let address = try XCTUnwrap(restored.address(atPath: root.path + "/" + name))
            let expected: UInt8 = ["png", "jpg", "jpeg", "heic"].contains((name as NSString).pathExtension.lowercased()) ? 4 : 3
            XCTAssertEqual(restored.pages[Int(address >> 32)].search.kind(at: Int(address & 0xffffffff)), expected)
        }
    }
    func testMappedPathLookupPinsGenerationsAcrossMovedAndRecycledCoordinates() throws {
        try put("é/deep/\u{301}file.txt")
        let writer = try IndexWriter(directory: store.directory), snapshot = try seed(writer, mapped: true)
        let original = try XCTUnwrap(snapshot.identities)
        let before = try store.loadTree().tree
        XCTAssertGreaterThan(before.entries.mappedRecordRows, 0)
        var lookup = before.entries.makePathLookup()
        let prefix = root.path + "/"
        let queries = ["dir/中文.txt", "dir/missing/x", "dir/café.txt", "dir/cafe\u{301}.txt",
                       "é/deep/\u{301}file.txt", "e\u{301}/deep/missing", "e\u{301}/deep/\u{301}file.txt", "a.txt", "z.dat"]
        for name in queries { XCTAssertEqual(lookup.localNode(at: prefix + name), before.entries.localNode(at: prefix + name)) }
        var next = before
        let removed = try XCTUnwrap(next.entries[prefix + "a.txt"])
        next.entries[prefix + "a.txt"] = nil
        next.entries[prefix + "b.txt"] = TreeEntry(kind: removed.kind, metadata: removed.metadata)
        try next.entries.moveSubtree(from: prefix + "dir", to: prefix + "renamed")
        next.entries[prefix + "z.dat"] = try growing(XCTUnwrap(next.entries[prefix + "z.dat"]), by: 9)
        var newLookup = next.entries.makePathLookup()
        for name in queries + ["b.txt", "renamed/中文.txt", "renamed/café.txt", "renamed/missing"] {
            XCTAssertEqual(lookup.localNode(at: prefix + name), before.entries.localNode(at: prefix + name))
            XCTAssertEqual(newLookup.localNode(at: prefix + name), next.entries.localNode(at: prefix + name))
        }
        // Reverse path order to ensure the cursor never requires sorted changes.
        let changes = Array(DeltaSegment.changes(from: before, to: next).reversed())
        let applied = try original.applying(changes, root: root.path, entries: next.entries)
        let independentlyApplied = try original.applying(changes, root: root.path)
        for (path, _) in next.entries {
            XCTAssertEqual(applied.identity(at: path), independentlyApplied.identity(at: path))
            XCTAssertEqual(applied.path(for: try XCTUnwrap(applied.identity(at: path))), path)
        }
        XCTAssertEqual(applied.identity(at: prefix + "renamed/中文.txt"), original.identity(at: prefix + "dir/中文.txt"))
        XCTAssertEqual(applied.identity(at: prefix + "z.dat"), original.identity(at: prefix + "z.dat"))
        XCTAssertNotEqual(applied.identity(at: prefix + "b.txt"), original.identity(at: prefix + "a.txt"))
        XCTAssertNil(applied.identity(at: prefix + "a.txt"))
        let published = try writer.commitPaged(previous: snapshot, replacement: next, changes: changes, token: writer.nextToken())
        try assertEqual(try XCTUnwrap(store.loadTree().mappedSnapshot), published)
        XCTAssertEqual(snapshot.path(for: try XCTUnwrap(original.identity(at: prefix + "dir/中文.txt"))), prefix + "dir/中文.txt")
    }
    func testMappedPublicationMigrationDeltaAndCompactionProcessCrash() throws {
        if let process = dlopen(nil, RTLD_NOW) {
            let sanitized = dlsym(process, "__asan_init") != nil; dlclose(process)
            if sanitized { throw XCTSkip("SIGKILL mapped publication subprocesses run in Release") }
        }
        let environment = ProcessInfo.processInfo.environment
        if let stage = environment["EM_MAPPED_CRASH_STAGE"], let mode = environment["EM_MAPPED_CRASH_MODE"] {
            let writer = try IndexWriter(directory: store.directory)
            var (tree, snapshot) = try crashView(writer)
            let checkpoint: (CommitPoint) throws -> Void = {
                if String(describing: $0) == stage { kill(getpid(), SIGKILL) }
            }
            if mode == "prepared" {
                let prepared = try PreparedCompaction(snapshot, directory: writer.canonical)
                _ = try XCTUnwrap(writer.installCompactionState(prepared, checkpoint: checkpoint))
            } else {
                let saved = try XCTUnwrap(writer.recoveryHeader()), token = try writer.nextToken()
                let position = RecoveryPosition(binding: saved.binding,
                    eventID: saved.eventID + (mode == "migration" ? 0 : 1), lastFullScan: saved.lastFullScan,
                    hostScope: saved.hostScope, volumeCheckpoint: saved.volumeCheckpoint)
                var ids = try XCTUnwrap(snapshot.identities), pages = snapshot.pages
                if mode != "migration" {
                    let entry = try growing(XCTUnwrap(tree.entries[root.path + "/a.txt"]), by: 7)
                    tree.entries[root.path + "/a.txt"] = entry
                    let changes = [DeltaChange(relativePath: "a.txt", entry: entry)]
                    if mode == "delta" {
                        _ = try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes,
                            token: token, position: position, checkpoint: checkpoint)
                        XCTFail("Child did not hit checkpoint"); return
                    }
                    ids = try ids.applying(changes, root: root.path, entries: tree.entries)
                    pages = try snapshot.applying(changes, root: root.path, entries: tree.entries).pages
                }
                _ = try writer.commitMapped(pages: pages, identities: ids, root: root.path,
                    coverage: snapshot.manifest.coverage, token: token, startedAt: Date(),
                    recovery: position.state(token: token, identities: ids), checkpoint: checkpoint)
            }
            XCTFail("Child did not hit checkpoint"); return
        }
        for mode in ["migration", "base", "delta", "prepared"] {
            for stage in ["segmentDurable", "beforeCommit", "afterCommit", "beforeReclaim", "afterReclaim"] {
                store = PersistentIndexStore(directory: directory.appendingPathComponent("\(mode)-\(stage)"))
                var writer: IndexWriter? = try IndexWriter(directory: store.directory)
                var original = try seed(writer!, mapped: mode != "migration")
                if mode == "prepared" {
                    var tree = try store.loadTree().tree
                    let entry = try growing(XCTUnwrap(tree.entries[root.path + "/a.txt"]), by: 1)
                    tree.entries[root.path + "/a.txt"] = entry
                    original = try writer!.commitPaged(previous: original, replacement: tree,
                        changes: [DeltaChange(relativePath: "a.txt", entry: entry)], token: writer!.nextToken())
                    XCTAssertEqual(original.manifest.deltas?.count, 1)
                }
                let saved = try XCTUnwrap(writer!.recoveryHeader()), oldSize = try XCTUnwrap(original.entry(atPath: root.path + "/a.txt")).metadata.size
                writer = nil
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["-XCTest", "FileIndexTests.MappedStoreIntegrationTests/testMappedPublicationMigrationDeltaAndCompactionProcessCrash",
                    Bundle(for: MappedStoreIntegrationTests.self).bundleURL.path]
                var childEnvironment = environment
                childEnvironment["EM_MAPPED_CRASH_BASE"] = directory.path
                childEnvironment["EM_MAPPED_CRASH_INDEX"] = store.directory.path
                childEnvironment["EM_MAPPED_CRASH_MODE"] = mode; childEnvironment["EM_MAPPED_CRASH_STAGE"] = stage
                child.environment = childEnvironment
                child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
                let exited = DispatchSemaphore(value: 0)
                child.terminationHandler = { _ in exited.signal() }
                try child.run()
                guard exited.wait(timeout: .now() + 15) == .success else {
                    kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("Mapped crash child timed out"); return
                }
                XCTAssertEqual(child.terminationReason, .uncaughtSignal, "\(mode)/\(stage)")
                XCTAssertEqual(child.terminationStatus, SIGKILL, "\(mode)/\(stage)")
                writer = try IndexWriter(directory: store.directory)
                let (_, recovered) = try crashView(writer!), state = try XCTUnwrap(writer!.recoveryHeader())
                let committed = !["segmentDurable", "beforeCommit"].contains(stage)
                let changed = committed && (mode == "base" || mode == "delta")
                XCTAssertEqual(recovered.manifest.token.generation, original.manifest.token.generation + (committed && mode != "prepared" ? 1 : 0))
                XCTAssertEqual(state.token, recovered.manifest.token)
                XCTAssertEqual(state.eventID, saved.eventID + (changed ? 1 : 0))
                XCTAssertEqual(state.session, saved.session); XCTAssertEqual(state.nextID, saved.nextID)
                XCTAssertEqual(recovered.manifest.formatVersion, mode == "migration" && !committed ? 1 : 4)
                XCTAssertEqual(recovered.entry(atPath: root.path + "/a.txt")?.metadata.size, oldSize + (changed ? 7 : 0))
                for row in 0..<original.count {
                    let id = try XCTUnwrap(original.identity(at: row)), path = original.path(at: row)
                    XCTAssertEqual(recovered.path(for: id), path)
                    XCTAssertEqual(recovered.identities?.record(at: path)?.observation,
                                   original.identities?.record(at: path)?.observation)
                }
                XCTAssertEqual(original.entry(atPath: root.path + "/a.txt")?.metadata.size, oldSize, "Held query survived child reclamation")
                if recovered.manifest.formatVersion == 4 { XCTAssertEqual(try identityRows(), 0) }
                if mode == "prepared" {
                    XCTAssertEqual(recovered.manifest.deltas?.count ?? 0, committed ? 0 : 1)
                }
                writer = nil
            }
        }
    }
    func testInitialMappedPublicationReopensWithoutSQLiteIdentityRows() throws {
        let writer = try IndexWriter(directory: store.directory), initial = try seed(writer, mapped: true)
        let loaded = try store.loadTree(), snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        XCTAssertEqual(loaded.manifest.formatVersion, 4)
        XCTAssertEqual(try identityRows(), 0)
        XCTAssertEqual(snapshot.identities?.mappedIdentityRows, snapshot.count)
        XCTAssertEqual(snapshot.identities?.identityLocalPages, 0)
        XCTAssertTrue(snapshot.pages.allSatisfy { $0.entries.lineage == loaded.tree.entries.lineage })
        try assertEqual(snapshot, initial)
        let state = try XCTUnwrap(writer.recoveryHeader())
        try writer.savePosition(state)
        XCTAssertEqual(try identityRows(), 0)
        let exported = try XCTUnwrap(writer.recovery())
        XCTAssertEqual(Set(exported.1.map(\.path)), Set(initial.pages.flatMap { Array($0.paths) }))
        var compatibilityTree = loaded.tree
        let ids = try writer.restoreIdentities(state: state, tree: &compatibilityTree)
        XCTAssertEqual(ids.mappedIdentityRows, initial.count)
        XCTAssertEqual(ids.identityLocalPages, 0)
        var stale = state; stale.token = SnapshotToken(generation: state.token.generation)
        XCTAssertThrowsError(try writer.restoreIdentities(state: stale, tree: &compatibilityTree))
        var changed = compatibilityTree, entry = try XCTUnwrap(changed.entries[root.path + "/a.txt"])
        entry.observation = nil; changed.entries[root.path + "/a.txt"] = entry
        XCTAssertThrowsError(try writer.restoreIdentities(state: state, tree: &changed))
    }
    func testLegacyMigrationRollsBackIdentityRowsAndKeepsHeldReaders() throws {
        let writer = try IndexWriter(directory: store.directory), old = try seed(writer, mapped: false)
        let saved = try XCTUnwrap(writer.recoveryHeader()), token = try writer.nextToken()
        var position = saved; position.token = token
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer.commitMapped(pages: old.pages, identities: XCTUnwrap(old.identities),
            root: root.path, coverage: old.manifest.coverage, token: token, startedAt: Date(), recovery: position) {
                if $0 == .beforeCommit { throw Failure.injected }
            })
        XCTAssertEqual(try store.status().token, old.manifest.token)
        XCTAssertEqual(try identityRows(), old.count)
        XCTAssertEqual(try writer.recoveryHeader()?.eventID, saved.eventID)
        XCTAssertEqual(try writer.recovery()?.1.count, old.count)
        let migrated = try writer.commitMapped(pages: old.pages, identities: XCTUnwrap(old.identities),
            root: root.path, coverage: old.manifest.coverage, token: token, startedAt: Date(), recovery: position)
        XCTAssertEqual(try identityRows(), 0)
        XCTAssertEqual(migrated.manifest.token, token)
        XCTAssertNotEqual(migrated.manifest.segment, old.manifest.segment)
        try writer.reclaimMappedDatabase()
        try assertEqual(XCTUnwrap(migrated.mappedSnapshot), old)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), old)
    }
    func testCompactionRebasesWorkingTreeAndReplaysNewerAuthoritativeTails() throws {
        let writer = try IndexWriter(directory: store.directory), old = try seed(writer, mapped: true)
        var loaded = try store.loadTree(), current = try XCTUnwrap(loaded.mappedSnapshot)
        let heldID = try XCTUnwrap(old.identities?.identity(at: root.path + "/dir/中文.txt"))
        func update(_ name: String, _ contents: String) throws {
            try put(name, contents)
            _ = try loaded.tree.refresh(paths: [root.path + "/" + name], limit: 1000)
            current = try writer.commitPaged(previous: current, replacement: loaded.tree,
                changes: DeltaSegment.changes(in: loaded.tree, paths: loaded.tree.changedPaths), token: writer.nextToken())
            loaded.tree.entries = current.identities!.entryTable
        }
        try update("a.txt", "changed metadata")
        let prepared = try PreparedCompaction(current, directory: writer.canonical), captured = current
        try update("new.txt", "added after preparation")
        let before = try XCTUnwrap(writer.recoveryHeader())
        let installation = try XCTUnwrap(writer.installCompactionState(prepared))
        loaded = try XCTUnwrap(installation.restored); current = try XCTUnwrap(loaded.mappedSnapshot)
        XCTAssertEqual(current.manifest.base?.token, captured.manifest.token)
        XCTAssertEqual(current.manifest.deltas?.count, 1)
        XCTAssertNotEqual(loaded.tree.entries.lineage, old.identities?.entryTable.lineage)
        XCTAssertTrue(current.pages.allSatisfy { $0.entries.lineage == loaded.tree.entries.lineage })
        XCTAssertEqual(try writer.recoveryHeader()?.eventID, before.eventID)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), current)
        try update("z.dat", "edit using the newly installed coordinate space")
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), current)
        XCTAssertEqual(current.path(for: heldID), root.path + "/dir/中文.txt")
        XCTAssertEqual(old.identities?.record(at: root.path + "/a.txt")?.observation,
                       old.identities?.entryTable[root.path + "/a.txt"]?.observation)
        XCTAssertEqual(try old.materialized().metadata.first?.size, 4)
        XCTAssertEqual(try identityRows(), 0)
    }
    func testCompatibilityIncrementalAndManualCompactionKeepMappedFormatAndIDs() throws {
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        let old = try seed(writer!, mapped: true), loaded = try store.loadTree()
        var changed = loaded.tree
        try put("added.txt")
        _ = try changed.refresh(paths: [root.path + "/added.txt"], limit: 1000)
        let updated = try writer!.commitIncremental(previous: loaded.tree, replacement: changed,
            parent: old.manifest.token, token: writer!.nextToken())
        XCTAssertEqual(updated.manifest.formatVersion, 4)
        let before = try XCTUnwrap(store.loadTree().mappedSnapshot)
        let state = try XCTUnwrap(writer!.recoveryHeader())
        writer = nil
        let compacted = try store.compact()
        XCTAssertEqual(compacted.manifest.formatVersion, 4)
        XCTAssertNil(compacted.manifest.deltas)
        XCTAssertEqual(compacted.manifest.token.generation, before.manifest.token.generation + 1)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), before)
        writer = try IndexWriter(directory: store.directory)
        XCTAssertEqual(try writer!.recoveryHeader()?.session, state.session)
        XCTAssertEqual(try writer!.recoveryHeader()?.eventID, state.eventID)
        XCTAssertEqual(try identityRows(), 0)
    }
    func testAuthoritativeMoveDeleteAndObservationClearSurviveReopen() throws {
        let writer = try IndexWriter(directory: store.directory), old = try seed(writer, mapped: true)
        var tree = try store.loadTree().tree
        let previous = tree
        let stable = try XCTUnwrap(old.identities?.identity(at: root.path + "/dir/中文.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("moved"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("z.dat"))
        _ = try tree.refresh(paths: [root.path + "/dir", root.path + "/moved", root.path + "/z.dat"], limit: 1000)
        let changes = DeltaSegment.changes(from: previous, to: tree)
        let moved = try writer.commitPaged(previous: old, replacement: tree, changes: changes, token: writer.nextToken())
        XCTAssertEqual(moved.path(for: stable), root.path + "/moved/中文.txt")
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), moved)
        tree.entries = moved.identities!.entryTable
        let path = root.path + "/a.txt"
        var entry = try XCTUnwrap(tree.entries[path]); entry.observation = nil; tree.entries[path] = entry
        let cleared = try writer.commitPaged(previous: moved, replacement: tree,
            changes: [DeltaChange(relativePath: "a.txt", entry: entry)], token: writer.nextToken())
        let reopened = try XCTUnwrap(store.loadTree().mappedSnapshot)
        try assertEqual(reopened, cleared)
        XCTAssertNil(reopened.identities?.record(at: path)?.observation)
        XCTAssertNotNil(old.identities?.record(at: path)?.observation)
        XCTAssertEqual(old.path(for: stable), root.path + "/dir/中文.txt")
        XCTAssertEqual(try identityRows(), 0)
    }
    func testHardCompactionReturnsRebasedPagesAndIdentitiesForNextUpdate() throws {
        let writer = try IndexWriter(directory: store.directory), old = try seed(writer, mapped: true)
        var current = old, tree = try store.loadTree().tree
        let path = root.path + "/a.txt", oldID = try XCTUnwrap(old.identities?.identity(at: path))
        var compactions = 0
        for round in 1...34 {
            let entry = try XCTUnwrap(tree.entries[path]), m = entry.metadata
            let changed = TreeEntry(kind: entry.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: UInt64(100 + round), modificationSeconds: m.modificationSeconds,
                modificationNanoseconds: m.modificationNanoseconds, mode: m.mode), observation: entry.observation)
            tree.entries[path] = changed
            current = try writer.commitPaged(previous: current, replacement: tree,
                changes: [DeltaChange(relativePath: "a.txt", entry: changed)], token: writer.nextToken())
            if writer.lastWrite?.mode == "compaction" {
                compactions += 1
                XCTAssertEqual(current.identities?.mappedIdentityRows, current.count)
                XCTAssertEqual(current.identities?.identityLocalPages, 0)
            }
            tree.entries = current.identities!.entryTable
            XCTAssertTrue(current.pages.allSatisfy { $0.entries.lineage == tree.entries.lineage })
            XCTAssertEqual(current.identities?.identity(at: path), oldID)
        }
        XCTAssertEqual(compactions, 1)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), current)
        XCTAssertEqual(old.identities?.entryTable[path]?.metadata.size, 4)
        XCTAssertEqual(current.identities?.entryTable[path]?.metadata.size, 134)
        XCTAssertEqual(try identityRows(), 0)
    }
    func testSmallTailReplayCombinesRepeatedEditsAndTransientPathsWithoutLosingIdentity() throws {
        for i in 0..<800 { try put("padding-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true)
        var snapshot = held, tree = try store.loadTree().tree
        let retired = try XCTUnwrap(held.identities?.identity(at: root.path + "/z.dat"))
        func commit(_ paths: Set<String>) throws {
            _ = try tree.refresh(paths: Set(paths.map { root.path + "/" + $0 }), limit: 2000)
            snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
                changes: DeltaSegment.batch(in: tree, paths: tree.changedPaths), token: writer.nextToken())
            tree.entries = try XCTUnwrap(snapshot.identities).entryTable
        }
        try put("temporary/child"); try commit(["temporary"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("temporary"))
        try commit(["temporary"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("z.dat")); try commit(["z.dat"])
        try put("z.dat", "new identity"); try commit(["z.dat"])
        for i in 0..<8 {
            try put("a.txt", "metadata iteration \(i)")
            try commit(["a.txt"])
        }
        try put("dir/café.txt", "canonical equivalent spelling")
        try commit(["dir/café.txt"])
        XCTAssertGreaterThanOrEqual(snapshot.manifest.deltas?.count ?? 0, 10)
        try assertReplayAcrossBudgets(snapshot)
        XCTAssertLessThan((snapshot.manifest.deltas ?? []).reduce(0) { $0 + $1.bytes }, 1_048_576)
        let restored = try XCTUnwrap(store.loadTree().mappedSnapshot)
        try assertEqual(restored, snapshot)
        XCTAssertNil(restored.path(for: retired))
        XCTAssertNil(restored.address(atPath: root.path + "/temporary/child"))
        XCTAssertEqual(held.path(for: retired), root.path + "/z.dat")
        XCTAssertEqual(held.entry(atPath: root.path + "/a.txt")?.metadata.size, 4)
        // Reject an invalid INTERMEDIATE count even though the final head and
        // every tail checksum are intact. Coalescing only affects query pages.
        var broken = snapshot.manifest
        let first = try XCTUnwrap(broken.deltas?.first)
        broken.deltas![0] = DeltaReference(file: first.file, bytes: first.bytes, parent: first.parent,
            token: first.token, changeCount: first.changeCount, entryCount: first.entryCount + 1)
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        try database.replace(broken)
        XCTAssertThrowsError(try store.loadTree())
        try database.replace(snapshot.manifest)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), snapshot)
    }
    func testSmallTailReplayTraversesFinalMovedTreeAndKeepsHeldSnapshot() throws {
        for i in 0..<800 { try put("padding-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true)
        var snapshot = held, tree = try store.loadTree().tree
        let child = try XCTUnwrap(held.identities?.identity(at: root.path + "/dir/中文.txt"))
        func commit(_ paths: Set<String>) throws {
            _ = try tree.refresh(paths: Set(paths.map { root.path + "/" + $0 }), limit: 2000)
            snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
                changes: DeltaSegment.batch(in: tree, paths: tree.changedPaths), token: writer.nextToken())
            tree.entries = try XCTUnwrap(snapshot.identities).entryTable
        }
        try FileManager.default.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("moved"))
        try commit(["dir", "moved"])
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        try put("moved/added"); try commit(["moved/added"])
        try FileManager.default.moveItem(at: root.appendingPathComponent("moved"), to: root.appendingPathComponent("final"))
        try commit(["moved", "final"])
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        try FileManager.default.removeItem(at: root.appendingPathComponent("final/added")); try commit(["final/added"])
        try put("final/中文.txt", "changed after move"); try commit(["final/中文.txt"])
        try put("dir/recreated.txt"); try commit(["dir"])
        try FileManager.default.moveItem(at: root.appendingPathComponent("final"), to: root.appendingPathComponent("transient"))
        try commit(["final", "transient"])
        try FileManager.default.moveItem(at: root.appendingPathComponent("transient"), to: root.appendingPathComponent("final"))
        try commit(["transient", "final"])
        XCTAssertGreaterThanOrEqual(snapshot.manifest.deltas?.count ?? 0, 8)
        try assertReplayAcrossBudgets(snapshot)
        var profile: [String: Double] = [:]
        let restored = try XCTUnwrap(store.loadTree(profile: { profile = $0 }).mappedSnapshot)
        XCTAssertEqual(profile["tailQueryRebuilds"], 0)
        XCTAssertEqual(profile["tailQueryLocalRepairs"], 1)
        XCTAssertLessThan(try XCTUnwrap(profile["tailQueryRepairRows"]), 50)
        try assertEqual(restored, snapshot)
        XCTAssertEqual(restored.path(for: child), root.path + "/final/中文.txt")
        XCTAssertEqual(held.path(for: child), root.path + "/dir/中文.txt")
        // Deferred query construction must not bypass validation of a corrupt
        // transaction AFTER a compressed move, even if the final head is valid.
        var broken = snapshot.manifest
        let middle = try XCTUnwrap(broken.deltas?[2])
        broken.deltas![2] = DeltaReference(file: middle.file, bytes: middle.bytes,
            parent: middle.parent, token: middle.token, changeCount: middle.changeCount,
            entryCount: middle.entryCount + 1)
        let mapping = try ReadOnlyMapping(url: store.directory.appendingPathComponent(snapshot.manifest.segment),
            expectedBytes: snapshot.manifest.segmentBytes)
        let base = try MappedBaseFormat.decode(mapping.bytes)
        for budget in [1, 1_048_576] {
            XCTAssertThrowsError(try store.restoreMapped(manifest: broken, base: base, queryBatchByteLimit: budget))
        }
    }
    func testSmallMoveKeepsUnchangedMappedQueryPages() throws {
        for i in 0..<4500 { try put("padding-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true, limit: 6000)
        var tree = try store.loadTree().tree
        try FileManager.default.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("dir-renamed"))
        _ = try tree.refresh(paths: [root.path + "/dir", root.path + "/dir-renamed"], limit: 6000)
        let snapshot = try writer.commitPaged(previous: held, replacement: tree,
            changes: DeltaSegment.batch(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        var profile: [String: Double] = [:]
        let restored = try XCTUnwrap(store.loadTree(profile: { profile = $0 }).mappedSnapshot)
        XCTAssertEqual(profile["tailQueryRebuilds"], 0)
        XCTAssertEqual(profile["tailQueryLocalRepairs"], 1)
        XCTAssertGreaterThanOrEqual(restored.pages.filter { $0.paths.usesBaseColumns }.reduce(0) { $0 + $1.paths.count }, 400)
        try assertEqual(restored, snapshot)
    }
    func testWideMoveRecoveryFallsBackWithoutLosingRowsOrHeldSnapshot() throws {
        for i in 0..<4300 { try put("dir/wide-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let held = try seed(writer, mapped: true, limit: 6000)
        var tree = try store.loadTree().tree
        let child = try XCTUnwrap(held.identities?.identity(at: root.path + "/dir/中文.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("moved"))
        _ = try tree.refresh(paths: [root.path + "/dir", root.path + "/moved"], limit: 6000)
        let snapshot = try writer.commitPaged(previous: held, replacement: tree,
            changes: DeltaSegment.batch(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        var profile: [String: Double] = [:]
        let restored = try XCTUnwrap(store.loadTree(profile: { profile = $0 }).mappedSnapshot)
        XCTAssertEqual(profile["tailQueryRebuilds"], 1)
        XCTAssertEqual(profile["tailQueryLocalRepairs"], 0)
        try assertEqual(restored, snapshot)
        XCTAssertEqual(restored.path(for: child), root.path + "/moved/中文.txt")
        XCTAssertEqual(held.path(for: child), root.path + "/dir/中文.txt")
    }
    func testDenseCreationCompactsDirectlyAndKeepsEveryNewAndHeldIdentity() throws {
        let writer = try IndexWriter(directory: store.directory), old = try seed(writer, mapped: true)
        var tree = try store.loadTree().tree, changes: [DeltaChange] = []
        for row in 0..<3000 {
            let name = "created-\(row)-中文.txt"
            let value = TreeEntry(kind: 3, metadata: EntryMetadata(device: 987, inode: UInt64(row + 1),
                size: UInt64(row), modificationSeconds: 100, modificationNanoseconds: 0, mode: 0o100644))
            tree.entries[root.path + "/" + name] = value
            changes.append(DeltaChange(relativePath: name, entry: value))
        }
        XCTAssertTrue(CompactionPolicy.requiresCompaction(old.manifest,
            adding: try XCTUnwrap(IdentityDelta.uncompressedByteLowerBound(changes))))
        var wrongIDs = try XCTUnwrap(old.identities)
        wrongIDs.setToken(SnapshotToken(generation: old.manifest.token.generation))
        let wrong = PagedFileIndexSnapshot(manifest: old.manifest, pages: old.pages,
            memoryUpdate: old.memoryUpdate, identities: wrongIDs)
        XCTAssertThrowsError(try writer.commitPaged(previous: wrong, replacement: tree, changes: changes,
            token: writer.nextToken()), "Early compaction must not bypass identity-generation validation")
        XCTAssertEqual(try store.status().token, old.manifest.token)
        let current = try writer.commitPaged(previous: old, replacement: tree, changes: changes, token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.mode, "compaction")
        XCTAssertNil(current.manifest.deltas)
        XCTAssertEqual(current.count, old.count + 3000)
        XCTAssertEqual(current.identities?.mappedIdentityRows, current.count)
        XCTAssertEqual(current.identities?.identityLocalPages, 0)
        try assertEqual(XCTUnwrap(store.loadTree().mappedSnapshot), current)
        for row in 0..<old.count {
            let path = old.path(at: row)
            XCTAssertEqual(current.identities?.identity(at: path), old.identity(at: row))
        }
        XCTAssertNil(old.identities?.identity(at: root.path + "/created-0-中文.txt"))
        XCTAssertEqual(try identityRows(), 0)
    }
}
