import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

final class IncrementalTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("em-live-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try canonical(root.path))
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    func canonical(_ path: String) throws -> String {
        guard let p = realpath(path, nil) else { throw posixError("resolve fixture") }; defer { free(p) }; return String(cString: p)
    }
    func put(_ name: String, _ text: String = "data") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func scan() throws -> ScannedIndex {
        try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 10_000, strict: true, token: SnapshotToken())
    }
    private func seedLegacyRecovery() throws -> PagedFileIndexSnapshot {
        let writer = try IndexWriter(directory: store.directory)
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000,
            strict: true, token: writer.nextToken())
        let canonical = try CanonicalScan(scan), tree = IncrementalTree(canonical.scanned, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(tree), identities = try EntryIdentities(pages: pages, entries: tree.entries)
        let binding = try RootBinding.capture(root.path)
        let position = RecoveryPosition(binding: binding, eventID: max(1, binding.boundary()), lastFullScan: Date())
        let stored = try writer.commit(canonical.scanned,
            recovery: .full(token: scan.search.token, pages: pages, identities: identities, position: position))
        XCTAssertEqual(stored.manifest.formatVersion, 1)
        return PagedFileIndexSnapshot(manifest: stored.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: tree.entries.count,
                rebuiltSearchRows: tree.entries.count), identities: identities)
    }
    func assertMatchesSource(_ tree: IncrementalTree, file: StaticString = #filePath, line: UInt = #line) throws {
        let expected = IncrementalTree(try scan(), storage: store.directory.path)
        XCTAssertEqual(tree.entries, expected.entries, file: file, line: line)
        let packed = try tree.pack(token: SnapshotToken(), startedAt: Date())
        XCTAssertEqual(IncrementalTree(packed, storage: store.directory.path).entries, expected.entries, file: file, line: line)
    }
    func testIncrementalFilesAndParentMetadataWithoutSiblingScan() throws {
        for i in 0..<100 { try put("stable/\(i).txt") }
        try put("changes/old.docx")
        var tree = IncrementalTree(try scan(), storage: store.directory.path)
        try put("changes/new.docx", "new bytes")
        let inspected = try tree.refresh(paths: [root.path + "/changes/new.docx"], limit: 1000)
        XCTAssertEqual(inspected, 2)
        try assertMatchesSource(tree)
        try FileManager.default.removeItem(at: root.appendingPathComponent("changes/old.docx"))
        _ = try tree.refresh(paths: [root.path + "/changes/old.docx"], limit: 1000)
        try assertMatchesSource(tree)
    }
    func testReferencedSubtreeUsesItsOwnParentAndKeepsMappedRowsAndOldReaders() throws {
        for i in 0..<1200 { try put("branch/file-\(i).txt") }
        try put("outside/file-0.txt")
        let scanned = try scan(), original = IncrementalTree(scanned, storage: store.directory.path)
        let writer = try IndexWriter(directory: store.directory)
        _ = try writer.commit(scanned)
        var tree = try store.loadTree().tree
        for (path, entry) in original.entries { _ = try tree.entries.restoreIdentity(entry.observation, at: path) }
        let held = tree, branch = root.path + "/branch"
        let referenced = try DirectoryIndexer.referencedScan(root: branch, excluding: store.directory.path,
            limit: 2000, strict: true, reference: tree.entries)
        XCTAssertEqual(referenced.summary.count, 1200)
        XCTAssertTrue(referenced.changes.isEmpty)
        let branchNode = try XCTUnwrap(tree.entries.localNode(at: branch))
        for node in referenced.references { XCTAssertEqual(tree.entries.edge(atNode: UInt64(node))?.parent, branchNode) }
        _ = try tree.refresh(paths: [branch], limit: 2000)
        XCTAssertTrue(tree.changedPaths.isEmpty)
        XCTAssertEqual(tree.entries.lineage, held.entries.lineage)
        XCTAssertEqual(tree.entries.mappedRecordRows, held.entries.count)
        for n in 0..<((tree.entries.coordinateLimit + 255) / 256) {
            XCTAssertTrue(tree.entries.recordPage(UInt32(n)) === held.entries.recordPage(UInt32(n)))
        }
        try put("branch/file-0.txt", "modified bytes")
        try FileManager.default.removeItem(at: root.appendingPathComponent("branch/file-1.txt"))
        try put("branch/new/\u{301}字.txt")
        _ = try tree.refresh(paths: [branch], limit: 2000)
        try assertMatchesSource(tree)
        try tree.entries.validateHierarchy()
        XCTAssertEqual(held.entries[branch + "/file-0.txt"]?.metadata.size, 4)
        XCTAssertNotNil(held.entries[branch + "/file-1.txt"])
        XCTAssertNil(tree.entries[branch + "/file-1.txt"])
        XCTAssertNotNil(tree.entries[branch + "/new/\u{301}字.txt"])
        XCTAssertEqual(tree.entries[root.path + "/outside/file-0.txt"], held.entries[root.path + "/outside/file-0.txt"])
    }
    func testDirectoryMovesNestedCreatesDeletesAndSymlinkReplacement() throws {
        try put("old/nested/a.docx"); try put("stable/keep.txt")
        var tree = IncrementalTree(try scan(), storage: store.directory.path)
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("new"))
        try put("created/deeper/中文.docx")
        _ = try tree.refresh(paths: [root.path + "/old", root.path + "/new", root.path + "/new/nested/a.docx", root.path + "/created/deeper/中文.docx"], limit: 1000)
        try assertMatchesSource(tree)
        try FileManager.default.removeItem(at: root.appendingPathComponent("new"))
        try FileManager.default.createSymbolicLink(atPath: root.path + "/new", withDestinationPath: root.path + "/stable")
        // A stale descendant event must not follow the replacement symlink.
        _ = try tree.refresh(paths: [root.path + "/new/keep.txt"], limit: 1000)
        XCTAssertNil(tree.entries[root.path + "/new/keep.txt"])
        try assertMatchesSource(tree)
    }
    func testEventNormalizationAndStorageExclusion() throws {
        let tree = IncrementalTree(try scan(), storage: root.path + "/db")
        XCTAssertNil(tree.normalizedEventPath(root.path + "/db/manifest.sqlite-wal"))
        XCTAssertNil(tree.normalizedEventPath(root.path + "-other/a"))
        XCTAssertEqual(tree.normalizedEventPath("/System/Volumes/Data" + root.path + "/test"), root.path + "/test")
    }
    func testBackgroundStartupPublishesStatusThenSearchableSnapshot() throws {
        for i in 0..<100 { try put("folder/\(i).txt") }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, backgroundStartup: true)
        defer { resident.stop() }
        XCTAssertEqual(resident.status().entryLimit, 1000)
        try waitFor(resident) { $0.state == "watching" }
        XCTAssertEqual(resident.status().manifest?.entryCount, 101)
        XCTAssertNil(resident.status().scannedEntries)
        let result = try resident.view().0.query(SearchRequest(literal: ".txt"))
        XCTAssertEqual(result.totalCount, 100)
    }
    func testBackgroundStartupFailureIsVisibleAndDoesNotLoseWriterOwnership() throws {
        try put("not-a-directory")
        let resident = try ResidentIndex(store: store, root: root.appendingPathComponent("not-a-directory").path, backgroundStartup: true)
        defer { resident.stop() }
        try waitFor(resident) { $0.state == "failed" }
        XCTAssertNotNil(resident.status().lastError)
        XCTAssertThrowsError(try resident.view())
        XCTAssertThrowsError(try store.rebuild(root: root.path))
        resident.stop()
        XCTAssertNoThrow(try store.rebuild(root: root.path))
    }
    func testBestEffortSubtreeKeepsUnreadableRowsAndStillUpdatesReadableSiblings() throws {
        if geteuid() == 0 { throw XCTSkip("requires ordinary file permissions") }
        try put("parent/blocked/keep.txt", "old")
        try put("parent/visible.txt", "old")
        try put("parent/delete.txt")
        var tree = IncrementalTree(try scan(), storage: store.directory.path)
        let blocked = root.appendingPathComponent("parent/blocked")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        try put("parent/visible.txt", "updated visible bytes")
        try FileManager.default.removeItem(at: root.appendingPathComponent("parent/delete.txt"))
        _ = try tree.refresh(paths: [root.appendingPathComponent("parent").path], limit: 100, bestEffort: true)
        XCTAssertNotNil(tree.entries[blocked.appendingPathComponent("keep.txt").path], "unreadable is not evidence of deletion")
        XCTAssertEqual(tree.entries[root.appendingPathComponent("parent/visible.txt").path]?.metadata.size, 21)
        XCTAssertNil(tree.entries[root.appendingPathComponent("parent/delete.txt").path])
        XCTAssertEqual(tree.coverage.errors, 1)
        try tree.entries.validateHierarchy()
        // Repeated root-of-subscan permission failures stay partial without throwing/recounting.
        _ = try tree.refresh(paths: [blocked.path], limit: 100, bestEffort: true)
        XCTAssertEqual(tree.coverage.errors, 1)
        XCTAssertNotNil(tree.entries[blocked.appendingPathComponent("keep.txt").path])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        try FileManager.default.removeItem(at: blocked.appendingPathComponent("keep.txt"))
        _ = try tree.refresh(paths: [blocked.path], limit: 100, bestEffort: true)
        XCTAssertEqual(tree.coverage.errors, 0)
        XCTAssertNil(tree.entries[blocked.appendingPathComponent("keep.txt").path])
        try assertMatchesSource(tree)
    }
    func testBestEffortAtCapacityPreservesHierarchyAndReportsPartial() throws {
        try put("old.txt")
        var tree = IncrementalTree(try scan(), storage: store.directory.path)
        try put("new-folder/new.txt")
        XCTAssertNoThrow(try tree.refresh(paths: [root.appendingPathComponent("new-folder").path], limit: 1, bestEffort: true))
        XCTAssertEqual(tree.entries.count, 1)
        XCTAssertTrue(tree.coverage.reachedLimit)
        try tree.entries.validateHierarchy()
    }
    func testCommittedWorkingTreeDropsBatchPathsAndKeepsLaterUpdatesAndOldQueries() throws {
        for index in 0..<1000 { try put("batch/file-\(index).txt") }
        let lock = NSLock(); var retained: [Int] = []
        var hooks = ResidentTestHooks()
        hooks.committedTreeRetained = { count in lock.lock(); retained.append(count); lock.unlock() }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 5000,
            strict: true, reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { resident.stop() }
        let old = try resident.view().0
        let query = try BrowseResult(snapshot: old, status: resident.status(), query: "*.txt", sort: .name,
            ascending: true, selection: nil, cancellation: CancellationToken())
        let survivor = root.path + "/batch/file-999.txt"
        let identity = try XCTUnwrap(old.identities?.identity(at: survivor))
        let firstText = "first batch changed contents"
        for index in 0..<1000 { try put("batch/file-\(index).txt", firstText) }
        resident.receive([FileEvent(path: root.path + "/batch", flags: 0)])
        try waitFor(resident) { _ in
            (try? resident.view().0.entry(atPath: survivor)?.metadata.size) == UInt64(firstText.utf8.count)
        }
        for index in 0..<50 { try FileManager.default.removeItem(at: root.appendingPathComponent("batch/file-\(index).txt")) }
        try put("batch/new.txt", "new")
        try put("batch/file-999.txt", "second")
        resident.receive([FileEvent(path: root.path + "/batch", flags: 0)])
        try waitFor(resident) { state in
            state.manifest?.entryCount == 952 &&
                (try? resident.view().0.entry(atPath: survivor)?.metadata.size) == 6
        }
        let scans = resident.status().fullScans
        try put("batch/file-999.txt", "after full reconciliation")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))])
        try waitFor(resident) { $0.fullScans > scans }
        let latest = try resident.view().0
        XCTAssertEqual(latest.identities?.identity(at: survivor), identity)
        XCTAssertEqual(latest.entry(atPath: survivor)?.metadata.size, UInt64("after full reconciliation".utf8.count))
        XCTAssertNil(latest.entry(atPath: root.path + "/batch/file-0.txt"))
        XCTAssertEqual(old.entry(atPath: survivor)?.metadata.size, 4)
        XCTAssertNotNil(old.entry(atPath: root.path + "/batch/file-0.txt"))
        XCTAssertEqual(query.rows.count, 1000)
        XCTAssertEqual(try query.hits(offset: 0, count: 512).count, 512)
        resident.stop()
        lock.lock(); let counts = retained; lock.unlock()
        XCTAssertGreaterThanOrEqual(counts.count, 3)
        XCTAssertTrue(counts.allSatisfy { $0 == 0 }, "Published trees must not keep old batch path sets")
        let restarted = try ResidentIndex(store: store, root: root.path, limit: 5000,
            strict: true, reconcileSeconds: 300, backgroundStartup: false)
        defer { restarted.stop() }
        let restored = try restarted.view().0
        XCTAssertEqual(restored.count, 952)
        XCTAssertEqual(restored.identities?.identity(at: survivor), identity)
        XCTAssertEqual(restored.entry(atPath: survivor)?.metadata.size, latest.entry(atPath: survivor)?.metadata.size)
    }

    func testResidentPartialCoverageDoesNotRescanForEveryReadableChange() throws {
        if geteuid() == 0 { throw XCTSkip("requires ordinary file permissions") }
        try put("blocked/hidden.txt")
        let blocked = root.appendingPathComponent("blocked")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        // This test isolates readable updates after a partial scan. Ensure the
        // newly created fixture root and chmod have reached the event daemon
        // before starting its live stream; a late root-create/coalesced event
        // legitimately requires a full repair and is not a partial-coverage bug.
        let canonicalBase = try canonical(base.path)
        let marker = URL(fileURLWithPath: canonicalBase).appendingPathComponent("event-barrier")
        let barrierLock = NSLock(); var sawMarker = false
        let barrier = try FileEvents(binding: RootBinding.capture(canonicalBase), since: 0) { events in
            barrierLock.lock(); defer { barrierLock.unlock() }
            sawMarker = sawMarker || events.contains { $0.path == marker.path && !$0.historyDone && !$0.requiresFullScan }
        }
        defer { barrier.stop(); try? FileManager.default.removeItem(at: marker) }
        try Data("barrier".utf8).write(to: marker)
        let barrierDeadline = Date().addingTimeInterval(5)
        var established = false
        repeat {
            barrier.flushPendingEvents()
            barrierLock.lock(); established = sawMarker; barrierLock.unlock()
            if !established { Thread.sleep(forTimeInterval: 0.03) }
        } while !established && Date() < barrierDeadline
        guard established else { throw invalidIndex("partial-coverage fixture did not reach its event barrier") }
        barrier.stop()
        let eventLock = NSLock(); var observed: [FileEvent] = []
        var hooks = ResidentTestHooks()
        hooks.eventsObserved = { events in eventLock.lock(); observed.append(contentsOf: events); eventLock.unlock() }
        defer {
            eventLock.lock(); let events = observed; eventLock.unlock()
            if events.contains(where: { $0.path == root.path || $0.requiresFullScan }) {
                let trace = events.map { "\($0.path.replacingOccurrences(of: root.path, with: "<root>")): flags=\($0.flags), id=\($0.id)" }
                print("partial-coverage unexpected repair event trace: \(trace)")
            }
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1_000_000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { resident.stop() }
        let scans = resident.status().fullScans
        XCTAssertEqual(resident.status().manifest?.coverage.errors, 1)
        try put("visible.txt")
        resident.receive([FileEvent(path: root.appendingPathComponent("visible.txt").path, flags: 0)])
        try waitFor(resident) { $0.manifest?.entryCount == 2 && $0.incrementalBatches > 0 }
        XCTAssertEqual(resident.status().fullScans, scans)
        XCTAssertNil(resident.status().lastError)
        XCTAssertEqual(resident.status().state, "partial")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        resident.receive([FileEvent(path: blocked.path, flags: 0)])
        try waitFor(resident) { $0.manifest?.coverage.isPartial == false && $0.manifest?.entryCount == 3 }
        XCTAssertEqual(resident.status().fullScans, scans)
        XCTAssertEqual(try store.status().coverage.errors, 0)
    }
    func testRecoveredRowsAreSearchableBeforeIdentityBindingAndCaptureNewFolders() throws {
        try recoveryVisibility(mapped: false)
    }
    func testMappedRecoveryHasVerifiedIdentitiesBeforeEventReplayAndCapturesNewFolders() throws {
        try recoveryVisibility(mapped: true)
    }
    private func recoveryVisibility(mapped: Bool) throws {
        try put("stable.txt")
        let original: StableEntryID?
        if mapped {
            let seed = try ResidentIndex(store: store, root: root.path, limit: 1000)
            original = try seed.view().0.identity(at: 0)
            seed.stop()
            XCTAssertEqual(try store.status().formatVersion, 4)
        } else { original = try seedLegacyRecovery().identity(at: 0) }
        XCTAssertNotNil(original)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(snapshotRestored: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let early = try resident.view()
        XCTAssertEqual(early.1.restoringIdentities, !mapped)
        XCTAssertEqual(early.0.count, 1)
        XCTAssertEqual(early.0.identity(at: 0), mapped ? original : nil)
        XCTAssertEqual(try early.0.query(SearchRequest(literal: "stable")).totalCount, 1)
        let browsing = BrowseSessions()
        var request = LiveRequest(operation: "browse")
        request.client = UUID(); request.query = "stable"; request.strict = true
        let job = try browsing.begin(request, resident: resident)
        request.operation = "page"; request.resultID = job.resultID; request.offset = 0; request.pageSize = 1
        var result = try browsing.page(request)
        let deadline = Date().addingTimeInterval(2)
        while result.resultState == "building" && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01); result = try browsing.page(request)
        }
        XCTAssertEqual(result.resultState, mapped ? "ready" : "failed",
            "Strict queries require fully validated identities, available immediately only in mapped recovery")
        let folder = root.appendingPathComponent("samplefolder123")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        resident.receive([FileEvent(path: folder.path, flags: 0)])
        release.signal()
        try waitFor(resident) { $0.manifest?.entryCount == 2 && $0.restoringIdentities == false }
        let ready = try resident.view().0
        XCTAssertEqual(ready.path(for: try XCTUnwrap(original)), root.path + "/stable.txt")
        let hits = try BrowseResult(snapshot: ready, status: resident.status(), query: "*samplefolder*", sort: .name,
                                    ascending: true, selection: nil, cancellation: CancellationToken())
        XCTAssertEqual(try hits.hits(offset: 0, count: 10).map(\.path), [folder.path])
        XCTAssertEqual(early.0.identity(at: 0), mapped ? original : nil, "the earlier snapshot remains immutable")
    }
    func testCompactionPreparationDoesNotBlockNewFolderAndPreservesItsIdentity() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(compactionPreparing: {
            entered.signal(); _ = release.wait(timeout: .now() + 20)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        for i in 1...8 {
            try put("update-\(i).txt")
            resident.receive([FileEvent(path: root.path + "/update-\(i).txt", flags: 0)])
            try waitFor(resident) { $0.manifest?.entryCount == i + 1 }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(resident.status().compacting, true)
        let folder = root.appendingPathComponent("samplefolder123")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        resident.receive([FileEvent(path: folder.path, flags: 0)])
        try waitFor(resident) { $0.manifest?.entryCount == 10 }
        let (live, liveStatus) = try resident.view()
        let identity = try XCTUnwrap(live.identities?.identity(at: folder.path))
        let pinned = try BrowseResult(snapshot: live, status: liveStatus, query: "", sort: .size,
            ascending: true, selection: identity, cancellation: CancellationToken())
        XCTAssertEqual(try live.query(SearchRequest(literal: "samplefolder123")).totalCount, 1)
        XCTAssertEqual(resident.status().compacting, true, "folder publication must not wait for compaction")
        release.signal()
        try waitFor(resident) { $0.compacting == false && ($0.manifest?.deltas?.count ?? 0) < 8 }
        XCTAssertNil(resident.status().maintenanceError)
        let (repacked, repackedStatus) = try resident.view()
        XCTAssertEqual(repacked.manifest.token, live.manifest.token)
        XCTAssertNotNil(liveStatus.storageRevision)
        XCTAssertNotEqual(repackedStatus.storageRevision, liveStatus.storageRevision)
        XCTAssertTrue(repacked.sharesLogicalRows(with: live))
        let refreshed = try BrowseResult(snapshot: repacked, status: repackedStatus, query: "", sort: .size,
            ascending: true, selection: identity, cancellation: CancellationToken(), previous: pinned)
        XCTAssertEqual(refreshed.reuse, .repacked)
        XCTAssertEqual(try refreshed.hits(offset: 0, count: 100).map(\.identity),
            try pinned.hits(offset: 0, count: 100).map(\.identity))
        XCTAssertEqual(try resident.view().0.path(for: identity), folder.path)
        let disk = try store.load()
        XCTAssertTrue((0..<disk.search.count).contains { disk.path(at: $0) == folder.path })
        resident.stop()
        let restored = try ResidentIndex(store: store, root: root.path, limit: 1000)
        defer { restored.stop() }
        XCTAssertEqual(try restored.view().0.path(for: identity), folder.path)
    }
    func testStopDuringCompactionReleasesWriterAndDropsLateResult() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(compactionPreparing: {
            entered.signal(); _ = release.wait(timeout: .now() + 20)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        for i in 1...8 {
            try put("update-\(i).txt")
            resident.receive([FileEvent(path: root.path + "/update-\(i).txt", flags: 0)])
            try waitFor(resident) { $0.manifest?.entryCount == i + 1 }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        resident.stop()
        let replacement = try store.rebuild(root: root.path)
        release.signal()
        XCTAssertEqual(resident.status().state, "stopped")
        XCTAssertEqual(resident.status().compacting, false)
        XCTAssertEqual(try store.status().token, replacement.token)
    }
    func testBackgroundSweepAllowsLiveUpdatesAndCannotOverwriteThem() throws {
        try put("old/nested.txt"); try put("deleted.txt"); try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        let before = try resident.view().0
        let movedID = (0..<before.count).first { before.path(at: $0) == root.path + "/old/nested.txt" }.flatMap { before.identity(at: $0) }
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(resident.status().reconciling == true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("samplefolder123"), withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("deleted.txt"))
        let changes = ["samplefolder123", "old", "renamed", "deleted.txt"]
        resident.receive(changes.map { FileEvent(path: root.path + "/" + $0, flags: 0) })
        try waitFor(resident) { $0.incrementalBatches > 0 }
        XCTAssertTrue(resident.status().reconciling == true, "updates complete while the sweep is blocked")
        let live = try resident.view().0
        let paths = Set((0..<live.count).map { live.path(at: $0) })
        XCTAssertTrue(paths.contains(root.path + "/samplefolder123"))
        XCTAssertFalse(paths.contains(root.path + "/deleted.txt"))
        XCTAssertEqual(live.path(for: try XCTUnwrap(movedID)), root.path + "/renamed/nested.txt")
        XCTAssertEqual(resident.status().durableEventID, 0, "in-flight repair cannot advance a resumable cursor")
        let generation = live.manifest.token.generation
        release.signal()
        try waitFor(resident) { $0.fullScans == 2 && $0.reconciling == false }
        let after = try resident.view().0
        XCTAssertGreaterThanOrEqual(after.manifest.token.generation, generation)
        XCTAssertEqual(Set((0..<after.count).map { after.path(at: $0) }), paths)
        XCTAssertEqual(after.path(for: try XCTUnwrap(movedID)), root.path + "/renamed/nested.txt")
        let expected = IncrementalTree(try scan(), storage: store.directory.path)
        for row in 0..<after.count { XCTAssertEqual(after.metadata(at: row), expected.entries[after.path(at: row)]?.metadata) }
        resident.stop()
        let restarted = try ResidentIndex(store: store, root: root.path, limit: 1000)
        defer { restarted.stop() }
        XCTAssertEqual(try restarted.view().0.path(for: XCTUnwrap(movedID)), root.path + "/renamed/nested.txt")
    }
    func testPendingPreciseChangesDoNotPreventRootRebinding() throws {
        try put("old.txt")
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: ResidentTestHooks(suppressNativeEvents: true))
        defer { resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("previous-root"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try put("new.txt")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagRootChanged)),
            FileEvent(path: root.path + "/new.txt", flags: 0)])
        try waitFor(resident) { $0.fullScans == 2 }
        let snapshot = try resident.view().0
        XCTAssertEqual(Set((0..<snapshot.count).map { snapshot.path(at: $0) }), [root.path + "/new.txt"])
        XCTAssertNil(resident.status().lastError)
    }

    func testShallowRootEventsReplayWithoutRestartingBackgroundSweep() throws {
        try put("removed.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        try FileManager.default.removeItem(at: root.appendingPathComponent("removed.txt"))
        try put("created/nested.txt")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagItemIsDir))])
        try waitFor(resident) { $0.incrementalBatches > 0 }
        let live = try resident.view().0
        let expected = Set(["created", "created/nested.txt"].map { root.path + "/" + $0 })
        XCTAssertEqual(Set((0..<live.count).map { live.path(at: $0) }), expected)
        release.signal()
        try waitFor(resident) { $0.fullScans == 2 && $0.reconciling == false }
        let final = try resident.view().0
        XCTAssertEqual(Set((0..<final.count).map { final.path(at: $0) }), expected)
        XCTAssertEqual(entered.wait(timeout: .now() + 0.1), .timedOut, "a shallow event must not restart the sweep")
    }

    func testPreciseChangesPublishBeforeRequiredSweepStarts() throws {
        try put("removed.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        try FileManager.default.removeItem(at: root.appendingPathComponent("removed.txt"))
        for name in ["abc321a", "abc321b", "abc321c"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))] +
            ["removed.txt", "abc321a", "abc321b", "abc321c"].map { FileEvent(path: root.path + "/" + $0, flags: 0) })
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let snapshot = try resident.view().0
        XCTAssertEqual(Set((0..<snapshot.count).map { snapshot.path(at: $0) }),
            Set(["abc321a", "abc321b", "abc321c"].map { root.path + "/" + $0 }))
        XCTAssertGreaterThan(resident.status().incrementalBatches, 0)
        XCTAssertEqual(resident.status().durableEventID, 0)
        release.signal()
        try waitFor(resident) { $0.fullScans == 2 && $0.reconciling == false }
    }

    func testInvalidatedSweepDoesNotBlockLaterPreciseCreateAndDeleteEvents() throws {
        try put("stable.txt"); try put("removed.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        let held = try resident.view().0
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        // Invalidate the paused candidate, then send a normal later callback.
        try FileManager.default.removeItem(at: root.appendingPathComponent("removed.txt"))
        try put("created.txt")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped)),
                          FileEvent(path: root.path + "/removed.txt", flags: 0),
                          FileEvent(path: root.path + "/created.txt", flags: 0)])
        try waitFor(resident) { $0.incrementalBatches > 0 }
        let precise = try resident.view().0
        let expected: Set<String> = [root.path + "/stable.txt", root.path + "/created.txt"]
        XCTAssertEqual(Set((0..<precise.count).map { precise.path(at: $0) }), expected)
        XCTAssertEqual(resident.status().fullScans, 1, "the paused scan has not completed")
        XCTAssertEqual(resident.status().durableEventID, 0, "precise updates cannot acknowledge unknown history")
        XCTAssertEqual(resident.status().reconciling, true)
        XCTAssertTrue((0..<held.count).contains { held.path(at: $0) == root.path + "/removed.txt" })
        do {
            let db = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
            XCTAssertEqual(try db.recoveryHeader()?.eventID, 0)
        }
        // A separate later callback must also remain live while full repair is pending.
        try FileManager.default.removeItem(at: root.appendingPathComponent("created.txt"))
        try put("later.txt")
        resident.receive([FileEvent(path: root.path + "/created.txt", flags: 0),
                          FileEvent(path: root.path + "/later.txt", flags: 0)])
        try waitFor(resident) { $0.incrementalBatches >= 2 }
        let later = try resident.view().0
        let finalExpected: Set<String> = [root.path + "/stable.txt", root.path + "/later.txt"]
        XCTAssertEqual(Set((0..<later.count).map { later.path(at: $0) }), finalExpected)
        XCTAssertEqual(resident.status().durableEventID, 0)
        release.signal()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "invalidated candidate still requires a new repair")
        release.signal()
        try waitFor(resident) { $0.fullScans == 2 && $0.reconciling == false }
        let final = try resident.view().0
        XCTAssertEqual(Set((0..<final.count).map { final.path(at: $0) }), finalExpected)
    }

    func testDroppedEventsDuringBackgroundSweepDiscardStaleCandidate() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        try put("missed-during-sweep.txt")
        resident.receive((0..<5000).map { FileEvent(path: root.path + "/event-\($0)", flags: 0) })
        release.signal()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(resident.status().fullScans, 1, "the invalidated candidate was not published")
        release.signal()
        try waitFor(resident) { $0.fullScans == 2 && $0.reconciling == false }
        XCTAssertEqual(resident.status().manifest?.entryCount, 2)
    }
    func testStopDuringBackgroundSweepDoesNotPublishOrRetainWriter() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        try waitFor(resident) { $0.fullScans == 1 }
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        resident.stop()
        try put("after-stop.txt")
        try store.rebuild(root: root.path)
        let committed = try store.status().token
        release.signal()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(resident.status().state, "stopped")
        XCTAssertEqual(try store.status().token, committed)
        XCTAssertEqual(try store.status().entryCount, 2)
    }
    func testInvalidIdentityRowsWithdrawProvisionalRecoveryAndRebuild() throws {
        try put("stable.txt")
        let session = try seedLegacyRecovery().identitySession
        do {
            let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
            XCTAssertEqual(try database.scalarInt("SELECT count(*) FROM identity_nodes"), 1)
            try database.execute("UPDATE identity_nodes SET payload=zeroblob(length(payload))")
        }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(snapshotRestored: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                                         reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); resident.stop() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try resident.view().0.count, 1)
        try put("created-during-recovery.txt")
        release.signal()
        try waitFor(resident) { $0.fullScans == 1 }
        XCTAssertEqual(resident.status().manifest?.entryCount, 2)
        XCTAssertNotEqual(resident.status().identitySession, session)
        XCTAssertTrue(resident.status().recovery.contains("invalid saved recovery"))
        XCTAssertEqual(resident.status().restoringIdentities, false)
    }
    func testCorruptMappedBaseRebuildsWithoutPublishingInvalidRows() throws {
        try put("stable.txt")
        let seed = try ResidentIndex(store: store, root: root.path, limit: 1000)
        let session = seed.status().identitySession
        seed.stop()
        let manifest = try store.status()
        XCTAssertEqual(manifest.formatVersion, 4)
        let segment = store.directory.appendingPathComponent(manifest.segment)
        do {
            let file = try FileHandle(forUpdating: segment)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(manifest.segmentBytes - 1))
            var byte = try XCTUnwrap(file.read(upToCount: 1)); byte[0] ^= 1
            try file.seek(toOffset: UInt64(manifest.segmentBytes - 1)); try file.write(contentsOf: byte)
            try file.synchronize()
        }
        XCTAssertThrowsError(try store.loadTree())
        try put("created-while-stopped.txt")
        var exposedInvalidSnapshot = false
        let hooks = ResidentTestHooks(snapshotRestored: { exposedInvalidSnapshot = true })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000,
            strict: false, reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { resident.stop() }
        XCTAssertFalse(exposedInvalidSnapshot)
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertEqual(resident.status().manifest?.entryCount, 2)
        XCTAssertNotEqual(resident.status().identitySession, session)
        XCTAssertTrue(resident.status().recovery.contains("invalid saved recovery"))
        XCTAssertEqual(try resident.view().0.count, 2)
        XCTAssertEqual(try store.loadTree().mappedSnapshot?.count, 2)
    }
    func waitFor(_ resident: ResidentIndex, _ predicate: (ResidentStatus) -> Bool) throws {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if predicate(resident.status()) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("Timed out; status=\(resident.status())")
    }
    func testDroppedEventsForceReconciliationAndOldReadersSurvive() throws {
        try put("old.docx")
        let resident = try ResidentIndex(store: store, root: root.path, reconcileSeconds: 300)
        defer { resident.stop() }
        let original = try resident.snapshot()
        XCTAssertThrowsError(try store.rebuild(root: root.path))
        try put("added.docx")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        try waitFor(resident) { $0.fullScans >= 2 && $0.manifest?.entryCount == 2 }
        XCTAssertEqual(original.search.count, 1)
        XCTAssertEqual(original.path(at: 0), root.path + "/old.docx")
        XCTAssertEqual(try store.load().manifest.token, try resident.snapshot().manifest.token)
        resident.stop()
        XCTAssertNoThrow(try store.rebuild(root: root.path))
    }
    func testMissingRootKeepsOldSnapshotAndRecovers() throws {
        try put("old.docx")
        let resident = try ResidentIndex(store: store, root: root.path, reconcileSeconds: 300)
        defer { resident.stop() }
        let token = try resident.snapshot().manifest.token
        let moved = base.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: root, to: moved)
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagRootChanged))])
        try waitFor(resident) { $0.lastError != nil }
        XCTAssertEqual(try resident.snapshot().manifest.token, token)
        try FileManager.default.moveItem(at: moved, to: root)
        try put("after.docx")
        try waitFor(resident) { $0.lastError == nil && $0.manifest?.entryCount == 2 }
    }
    func testStopAfterFirstDeletionBatchReplaysRemainingWorkOnRestart() throws {
        for mode in 0..<3 {
            for i in 0..<300 { try put("batch/item-\(i).txt") }
            try put("stable.txt")
            let first = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            var once = true
            var hooks = ResidentTestHooks(suppressNativeEvents: true)
            hooks.forceHostEvents = mode == 1
            hooks.forceVolumeEvents = mode == 2
            hooks.incrementalBatchFinished = { _ in
                if once { once = false; first.signal(); _ = release.wait(timeout: .now() + 10) }
            }
            let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
            defer { release.signal(); resident.stop() }
            let held = try resident.view().0
            let stableRow = try XCTUnwrap((0..<held.count).first { held.path(at: $0) == root.path + "/stable.txt" })
            let stableID = try XCTUnwrap(held.identity(at: stableRow))
            let cursor = resident.status().durableEventID
            let prior: RecoveryState
            do {
                let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
                prior = try XCTUnwrap(database.recoveryHeader())
            }
            for i in 0..<300 { try FileManager.default.removeItem(at: root.appendingPathComponent("batch/item-\(i).txt")) }
            resident.receive((0..<300).map { FileEvent(path: root.path + "/batch/item-\($0).txt", flags: 0) })
            XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(resident.status().manifest?.entryCount, 174)
            do {
                let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
                let partial = try XCTUnwrap(database.recoveryHeader())
                XCTAssertEqual(partial.eventID, cursor)
                XCTAssertEqual(partial.hostScope, prior.hostScope)
                XCTAssertEqual(partial.volumeCheckpoint, prior.volumeCheckpoint)
                XCTAssertEqual(partial.lastFullScan, prior.lastFullScan)
                XCTAssertEqual(try database.current()?.entryCount, 174)
            }
            // stop() queues behind the paused first batch, ahead of its next timer.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { release.signal() }
            resident.stop()
            var restartHooks = ResidentTestHooks()
            restartHooks.forceHostEvents = mode == 1
            restartHooks.forceVolumeEvents = mode == 2
            let restarted = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
                reconcileSeconds: 300, backgroundStartup: false, hooks: restartHooks)
            defer { restarted.stop() }
            try waitFor(restarted) { $0.manifest?.entryCount == 2 }
            XCTAssertEqual(try restarted.view().0.path(for: stableID), root.path + "/stable.txt")
            XCTAssertEqual(held.count, 302)
            XCTAssertEqual(try store.load().manifest.entryCount, 2)
        }
    }

    func testNewCreateDuringDeletionBatchesInvalidatesDeletionOnlyPlan() throws {
        for i in 0..<300 { try put("batch/item-\(i).txt") }
        try put("stable.txt")
        let first = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var counts: [Int] = []
        var hooks = ResidentTestHooks(suppressNativeEvents: true)
        hooks.incrementalBatchFinished = { status in
            lock.lock(); counts.append(status.manifest!.entryCount); let pause = counts.count == 1; lock.unlock()
            if pause { first.signal(); _ = release.wait(timeout: .now() + 10) }
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { release.signal(); resident.stop() }
        let scans = resident.status().fullScans
        for i in 0..<300 { try FileManager.default.removeItem(at: root.appendingPathComponent("batch/item-\(i).txt")) }
        resident.receive((0..<300).map { FileEvent(path: root.path + "/batch/item-\($0).txt", flags: 0) })
        XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
        try put("late-created.txt")
        resident.receive([FileEvent(path: root.path + "/late-created.txt", flags: 0)])
        release.signal()
        try waitFor(resident) { status in
            lock.lock(); defer { lock.unlock() }
            return status.manifest?.entryCount == 3 && counts.count == 2
        }
        lock.lock(); let actual = counts; lock.unlock()
        XCTAssertEqual(actual, [174, 3], "mixed work must leave the deletion-only plan")
        XCTAssertEqual(resident.status().fullScans, scans)
    }

    func testDeletionBatchesPublishPartialCountsWithoutAdvancingCheckpoint() throws {
        for i in 0..<300 { try put("batch/item-\(i).txt") }
        try put("stable.txt")
        let lock = NSLock()
        var samples: [(Int, UInt64)] = []
        var hooks = ResidentTestHooks(suppressNativeEvents: true)
        hooks.incrementalBatchFinished = { status in
            lock.lock(); samples.append((status.manifest!.entryCount, status.durableEventID)); lock.unlock()
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { resident.stop() }
        let cursor = resident.status().durableEventID
        let scans = resident.status().fullScans
        let held = try resident.view().0
        for i in 0..<300 { try FileManager.default.removeItem(at: root.appendingPathComponent("batch/item-\(i).txt")) }
        resident.receive((0..<300).map { FileEvent(path: root.path + "/batch/item-\($0).txt", flags: 0) })
        try waitFor(resident) { status in
            lock.lock(); defer { lock.unlock() }
            return status.manifest?.entryCount == 2 && status.pendingPaths == 0 && samples.count == 3
        }
        lock.lock(); let observed = samples; lock.unlock()
        XCTAssertEqual(observed.map { $0.0 }, [174, 46, 2])
        XCTAssertEqual(observed.dropLast().map { $0.1 }, [cursor, cursor])
        XCTAssertEqual(resident.status().fullScans, scans)
        XCTAssertEqual(held.count, 302)
        XCTAssertEqual(try store.load().manifest.entryCount, 2)
    }

    func testNestedDeletionBurstUpdatesCountWithoutFullSweep() throws {
        for i in 0..<64 { try put("batch/item-\(i).txt") }
        try put("stable/keep.txt")
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: ResidentTestHooks(suppressNativeEvents: true))
        defer { resident.stop() }
        let scans = resident.status().fullScans
        let held = try resident.view().0
        try FileManager.default.removeItem(at: root.appendingPathComponent("batch"))
        // Callback cardinality, rather than physical fixture size, triggered the bug.
        resident.receive((0..<5000).map { FileEvent(path: root.path + "/batch/item-\($0).txt", flags: 0) })
        try waitFor(resident) { $0.manifest?.entryCount == 2 && $0.incrementalBatches > 0 }
        XCTAssertEqual(resident.status().fullScans, scans)
        XCTAssertEqual(held.count, 67, "existing readers retain their original generation")
        let live = try resident.view().0
        XCTAssertEqual(Set((0..<live.count).map { live.path(at: $0) }),
            [root.path + "/stable", root.path + "/stable/keep.txt"])
        XCTAssertEqual(try store.load().manifest.entryCount, 2)
    }
    func testEventOverflowReconcilesAndUnchangedSweepDoesNotCommit() throws {
        try put("old.docx")
        let resident = try ResidentIndex(store: store, root: root.path, reconcileSeconds: 300)
        defer { resident.stop() }
        let token = try resident.snapshot().manifest.token
        let held = try resident.view().0
        let identity = try XCTUnwrap(held.identity(at: 0))
        resident.receive((0..<5000).map { FileEvent(path: root.path + "/event-\($0)", flags: 0) })
        try waitFor(resident) { $0.fullScans >= 2 }
        XCTAssertEqual(try resident.snapshot().manifest.token, token)
        XCTAssertEqual(try store.load().manifest.token, token)
        try put("new.txt")
        resident.receive([FileEvent(path: root.path + "/new.txt", flags: 0)])
        try waitFor(resident) { $0.manifest?.entryCount == 2 }
        XCTAssertEqual(try resident.view().0.path(for: identity), root.path + "/old.docx")
        XCTAssertEqual(held.path(for: identity), root.path + "/old.docx")
    }
    func testStrictLimitFailureKeepsPublishedGeneration() throws {
        try put("old.docx")
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1, strict: true, reconcileSeconds: 300)
        defer { resident.stop() }
        let token = try resident.snapshot().manifest.token
        try put("extra.docx")
        resident.receive([FileEvent(path: root.path + "/extra.docx", flags: 0)])
        try waitFor(resident) { $0.lastError != nil }
        XCTAssertEqual(try resident.snapshot().manifest.token, token)
        XCTAssertEqual(try store.load().manifest.token, token)
        try FileManager.default.removeItem(at: root.appendingPathComponent("extra.docx"))
        try waitFor(resident) { $0.lastError == nil }
        XCTAssertEqual(try resident.snapshot().search.count, 1)
    }
    func testOwnStorageInsideRootIsExcludedFromUpdates() throws {
        try put("old.docx")
        let nested = PersistentIndexStore(directory: root.appendingPathComponent(".index"))
        let resident = try ResidentIndex(store: nested, root: root.path, reconcileSeconds: 300)
        defer { resident.stop() }
        let token = try resident.snapshot().manifest.token
        resident.receive([FileEvent(path: nested.directory.path + "/manifest.sqlite-wal", flags: 0)])
        // Force one full sweep as well; unchanged self-writes must not create generations.
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))])
        try waitFor(resident) { $0.fullScans >= 2 }
        XCTAssertEqual(try resident.snapshot().manifest.token, token)
        XCTAssertEqual(try resident.snapshot().search.count, 1)
    }
}
