import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

final class HostRecoveryTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-host-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    func put(_ name: String, _ text: String = "data") throws {
        let path = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path)
    }
    func start(force: Bool = false) throws -> ResidentIndex {
        // Exercise the very same host-stream route used by / on a disposable scope.
        var hooks = ResidentTestHooks(); hooks.forceHostEvents = true
        return try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, forceReconcile: force)
    }
    func waitFor(_ resident: ResidentIndex, _ predicate: () throws -> Bool) throws {
        let until = Date().addingTimeInterval(10)
        while Date() < until {
            if try predicate() { return }
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTFail("host history did not converge: \(resident.status())")
    }
    func testHostHistoryRestoresOfflineCreatesDeletesMovesAndIdentityWithoutFullScan() throws {
        try put("folder/keep.txt"); try put("remove.txt"); try put("stable.txt")
        let first = try start()
        let before = try first.view().0
        let childID = try XCTUnwrap(before.identities?.identity(at: root.path + "/folder/keep.txt"))
        let stableID = try XCTUnwrap(before.identities?.identity(at: root.path + "/stable.txt"))
        XCTAssertEqual(first.status().fullScans, 1)
        XCTAssertGreaterThan(first.status().durableEventID, 0)
        first.stop()
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("remove.txt"))
        try put("new/中文🗂.txt", "offline bytes")
        let second = try start(); defer { second.stop() }
        try waitFor(second) {
            let view = try second.view().0
            let added = try view.query(SearchRequest(literal: "中文")).totalCount
            let removed = try view.query(SearchRequest(literal: "remove.txt")).totalCount
            return view.path(for: childID) == self.root.path + "/renamed/keep.txt" && added == 1 && removed == 0
        }
        XCTAssertEqual(second.status().fullScans, 0)
        XCTAssertEqual(second.status().resumedFromHistory, true)
        XCTAssertTrue(second.status().recovery.contains("same-boot host"))
        XCTAssertEqual(try second.view().0.path(for: stableID), root.path + "/stable.txt")
        XCTAssertNil(second.status().lastError)
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 1000,
                                             strict: true, token: SnapshotToken())
        let expected = IncrementalTree(scan, storage: store.directory.path).entries
        let actual = IncrementalTree(ScannedIndex(snapshot: try second.snapshot()), storage: store.directory.path).entries
        XCTAssertEqual(actual, expected)
    }
    func testReplayBoundaryIncludesBufferedRenameBeforePublishingDeletion() throws {
        try put("folder/keep.txt")
        let first = try start()
        let before = try first.view().0
        let child = try XCTUnwrap(before.identities?.identity(at: root.path + "/folder/keep.txt"))
        first.stop()
        let historical = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks(); hooks.forceHostEvents = true
        hooks.historyReplayed = { historical.signal(); _ = proceed.wait(timeout: .now() + 10) }
        let second = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { proceed.signal(); second.stop() }
        XCTAssertEqual(historical.wait(timeout: .now() + 5), .success)
        // A stale historical source event can be delivered before the live rename
        // destination. Make that boundary explicit; the destination must come from
        // the real OS stream, with no test-side flush or sleep to hide the race.
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"),
                                        to: root.appendingPathComponent("renamed"))
        second.receive([FileEvent(path: root.path + "/folder", flags: UInt32(kFSEventStreamEventFlagItemRenamed))])
        proceed.signal()
        try waitFor(second) { second.status().replayingHistory == false }
        let restored = try second.view().0
        XCTAssertEqual(restored.path(for: child), root.path + "/renamed/keep.txt")
        XCTAssertEqual(restored.count, before.count)
        XCTAssertEqual(before.path(for: child), root.path + "/folder/keep.txt")
        XCTAssertEqual(second.status().fullScans, 0)
        XCTAssertNil(second.status().lastError)
    }
    func testHostCheckpointEligibilityBootMountJournalPolicyPartialCapacityAndLegacy() throws {
        try put("file.txt")
        let resident = try start(); resident.stop()
        let writer = try IndexWriter(directory: store.directory)
        let saved = try XCTUnwrap(writer.recoveryHeader()), scope = try XCTUnwrap(saved.hostScope)
        let manifest = try store.status()
        func eligible(_ state: RecoveryState, _ current: HostEventScope? = nil, manifest m: IndexManifest? = nil,
                      event: UInt64? = nil) -> Bool {
            state.canResumeHost(binding: saved.binding, scope: current ?? scope, manifest: m ?? manifest,
                limit: 1000, interval: 300, currentEventID: event ?? FSEventsGetCurrentEventId())
        }
        XCTAssertTrue(eligible(saved))
        XCTAssertFalse(saved.canResume(binding: saved.binding, manifest: manifest, limit: 1000, interval: 300),
                       "host IDs must never enter the per-device route")
        var altered = scope; altered.bootSession = UUID().uuidString; XCTAssertFalse(eligible(saved, altered))
        altered = scope; altered.volumes.removeLast(); XCTAssertFalse(eligible(saved, altered))
        altered = scope; altered.volumes[0].journal = UUID().uuidString; XCTAssertFalse(eligible(saved, altered))
        altered = scope; altered.volumes[0].source += "-other"; XCTAssertFalse(eligible(saved, altered))
        altered = scope; altered.exclusions.append(root.path + "/other"); XCTAssertFalse(eligible(saved, altered))
        altered = scope; altered.rescanPaths = [root.path]
        var state = saved; state.hostScope = altered; XCTAssertFalse(eligible(state, altered))
        XCTAssertFalse(eligible(saved, event: saved.eventID - 1))
        state = saved; state.hostScope = nil; XCTAssertFalse(eligible(state))
        let legacyData = try JSONEncoder().encode(state)
        XCTAssertNil(try JSONDecoder().decode(RecoveryState.self, from: legacyData).hostScope)
        let expired = RecoveryState(token: saved.token, session: saved.session, nextID: saved.nextID,
            binding: saved.binding, eventID: saved.eventID, lastFullScan: Date(timeIntervalSinceNow: -301), hostScope: scope)
        XCTAssertFalse(eligible(expired))
        func withCoverage(_ coverage: ScanCoverage) -> IndexManifest {
            IndexManifest(formatVersion: manifest.formatVersion, token: manifest.token, root: manifest.root,
                startedAt: manifest.startedAt, completedAt: manifest.completedAt, entryCount: manifest.entryCount,
                coverage: coverage, segment: manifest.segment, segmentBytes: manifest.segmentBytes, normalization: manifest.normalization)
        }
        var partial = manifest.coverage; partial.record(root.path + "/protected", NSError(domain: NSPOSIXErrorDomain, code: 13))
        XCTAssertTrue(eligible(saved, manifest: withCoverage(partial)), "unreadable directories do not erase readable history")
        partial.reachedLimit = true; XCTAssertFalse(eligible(saved, manifest: withCoverage(partial)))
        XCTAssertEqual(try JSONDecoder().decode(RecoveryState.self, from: JSONEncoder().encode(saved)).hostScope, scope)
    }
    func testHostCheckpointAtomicRollbackAndCompaction() throws {
        try put("folder/file.txt")
        let resident = try start(); resident.stop()
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        let saved = try XCTUnwrap(writer!.recoveryHeader())
        var changed = saved; changed.hostScope!.bootSession = UUID().uuidString
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer!.savePosition(changed) { if $0 == .beforeCommit { throw Failure.injected } })
        XCTAssertEqual(try writer!.recoveryHeader()?.hostScope, saved.hostScope)
        writer = nil
        _ = try store.compact()
        writer = try IndexWriter(directory: store.directory)
        XCTAssertEqual(try writer!.recoveryHeader()?.hostScope, saved.hostScope)
        XCTAssertEqual(try writer!.recoveryHeader()?.eventID, saved.eventID)
    }
    func testExplicitReconcileAndDroppedHostHistoryStillScan() throws {
        try put("file.txt")
        let first = try start(); first.stop()
        let forced = try start(force: true)
        XCTAssertEqual(forced.status().fullScans, 1)
        XCTAssertTrue(forced.status().recovery.contains("explicitly requested"))
        forced.stop()
        let resumed = try start(); defer { resumed.stop() }
        XCTAssertEqual(resumed.status().fullScans, 0)
        resumed.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))])
        try waitFor(resumed) { resumed.status().fullScans == 1 }
        XCTAssertNil(resumed.status().lastError)
    }
    func testIgnoredStorageBurstDoesNotOverflowInboxButDroppedFlagIsNotIgnored() throws {
        // Place the database inside the watched scope so these really are self events.
        store = PersistentIndexStore(directory: root.appendingPathComponent("index"))
        try put("file.txt")
        // This test isolates inbox exclusion/overflow, not native coalescing.
        // A real root event is allowed to request a full repair independently
        // of the injected ignored burst. Other tests exercise the OS stream.
        var hooks = ResidentTestHooks(); hooks.forceHostEvents = true; hooks.suppressNativeEvents = true
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { resident.stop() }
        resident.receive((0..<5000).map { FileEvent(path: store.directory.path + "/segment-\($0)", flags: 0) })
        try put("visible.txt")
        resident.receive([FileEvent(path: root.path + "/visible.txt", flags: 0)])
        try waitFor(resident) { resident.status().manifest?.entryCount == 2 }
        XCTAssertEqual(resident.status().fullScans, 1)
        resident.receive([FileEvent(path: store.directory.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        try waitFor(resident) { resident.status().fullScans == 2 }
    }

    func testStartupUpdatesCannotCheckpointPastUnfinishedRepair() throws {
        try put("initial.txt")
        let first = try start(); first.stop()
        do {
            let writer = try IndexWriter(directory: store.directory)
            var state = try XCTUnwrap(writer.recoveryHeader())
            state.hostScope = nil // Legacy whole-disk state: identities are valid, history is not.
            try writer.savePosition(state)
        }
        let restored = DispatchSemaphore(value: 0), continueRestore = DispatchSemaphore(value: 0)
        let scanned = DispatchSemaphore(value: 0), continueScan = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks()
        hooks.forceHostEvents = true
        hooks.snapshotRestored = { restored.signal(); _ = continueRestore.wait(timeout: .now() + 10) }
        hooks.backgroundScanned = { scanned.signal(); _ = continueScan.wait(timeout: .now() + 10) }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { continueRestore.signal(); continueScan.signal(); resident.stop() }
        XCTAssertEqual(restored.wait(timeout: .now() + 5), .success)
        try put("during-restore.txt")
        resident.receive([FileEvent(path: root.path + "/during-restore.txt", flags: 0, id: FSEventsGetCurrentEventId())])
        continueRestore.signal()
        XCTAssertEqual(scanned.wait(timeout: .now() + 5), .success)
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
        XCTAssertEqual(try database.recoveryHeader()?.eventID, 0,
                       "a crash here must replay/repair the gap before startup, not skip to the new watcher")
        XCTAssertEqual(resident.status().manifest?.entryCount, 2)
        continueScan.signal()
        try waitFor(resident) { resident.status().fullScans == 1 }
        XCTAssertGreaterThan(try XCTUnwrap(database.recoveryHeader()).eventID, 0)
    }

    func testPartialCoverageCanResumeAndExplicitReconnectRechecksPermissions() throws {
        if geteuid() == 0 { throw XCTSkip("requires ordinary file permissions") }
        try put("blocked/hidden.txt"); try put("visible.txt")
        let blocked = root.appendingPathComponent("blocked").path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked)
        let first = try start(); XCTAssertTrue(first.status().manifest?.coverage.isPartial == true); first.stop()
        try put("offline.txt")
        let second = try start()
        defer { second.stop() }
        // Publication makes the new rows readable before flush finishes garbage
        // collection and publishes its final coverage state. Observe both fields
        // from one status snapshot after that asynchronous update completes.
        try waitFor(second) {
            let status = second.status()
            return status.manifest?.entryCount == 3 && status.state == "partial"
        }
        XCTAssertEqual(second.status().fullScans, 0)
        XCTAssertEqual(second.status().state, "partial")
        second.stop()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked)
        let third = try start(force: true); defer { third.stop() }
        XCTAssertEqual(third.status().fullScans, 1)
        XCTAssertEqual(third.status().manifest?.entryCount, 4)
        XCTAssertFalse(third.status().manifest?.coverage.isPartial ?? true)
    }

    func testHistoricalRowsStayReadableButStrictBrowseWaitsForReplayCommit() throws {
        try put("old.txt")
        let first = try start(); first.stop()
        try put("offline.txt")
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks(); hooks.forceHostEvents = true
        hooks.historyReplayed = { entered.signal(); _ = proceed.wait(timeout: .now() + 10) }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { proceed.signal(); resident.stop() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(resident.status().replayingHistory, true)
        XCTAssertEqual(try resident.view().0.query(SearchRequest(literal: "old.txt")).totalCount, 1)
        let browsing = BrowseSessions()
        var request = LiveRequest(operation: "browse")
        request.client = UUID(); request.query = ""; request.strict = true
        let job = try browsing.begin(request, resident: resident)
        request.operation = "page"; request.resultID = job.resultID; request.offset = 0; request.pageSize = 10
        var page = try browsing.page(request)
        let deadline = Date().addingTimeInterval(3)
        while page.resultState == "building", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01); page = try browsing.page(request)
        }
        XCTAssertEqual(page.resultState, "failed")
        proceed.signal()
        try waitFor(resident) { resident.status().replayingHistory == false && resident.status().manifest?.entryCount == 2 }
        // The OS can coalesce another root event while this hook deliberately
        // blocks replay. A conservative repair is valid; strict reads must still
        // stay rejected until the originally captured history is applied/repaired.
        XCTAssertNil(resident.status().lastError)
        XCTAssertEqual(try resident.view().0.query(SearchRequest(literal: "offline.txt")).totalCount, 1)
    }
}
