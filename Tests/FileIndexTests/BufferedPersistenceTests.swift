import XCTest
import Foundation
import CoreServices
import Darwin
import SearchCore
@testable import FileIndex

final class BufferedPersistenceTests: XCTestCase {
    private var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("af-buffered-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resolved = try XCTUnwrap(realpath(root.path, nil))
        root = URL(fileURLWithPath: String(cString: resolved)); free(resolved)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func put(_ name: String, _ text: String = "data") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func start(seconds: Double = 60, interval: Double = 300, volumes: Bool = false) throws -> ResidentIndex {
        try ResidentIndex(store: store, root: root.path, limit: 10000, strict: false,
            reconcileSeconds: interval, backgroundStartup: false,
            hooks: ResidentTestHooks(forceVolumeEvents: volumes, suppressNativeEvents: true), persistenceSeconds: seconds)
    }
    private func event(_ resident: ResidentIndex, _ names: [String], flags: UInt32 = 0) {
        resident.receive(names.map { FileEvent(path: root.path + "/" + $0, flags: flags) })
    }
    private func wait(_ condition: () throws -> Bool) throws {
        let until = Date().addingTimeInterval(8)
        while Date() < until {
            if try condition() { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail("timed out waiting for buffered update")
    }
    private func paths(_ snapshot: PagedFileIndexSnapshot) -> Set<String> {
        Set((0..<snapshot.count).map { snapshot.path(at: $0) })
    }
    func testLiveChangesStayOffDiskUntilStopAndKeepPublishedIdentities() throws {
        try put("original.txt")
        let resident = try start(); defer { resident.stop() }
        let old = try resident.view().0, durable = try store.status().token
        try put("created.txt"); event(resident, ["created.txt"])
        try wait { try resident.view().0.count == 2 }
        let created = try resident.view().0
        let id = try XCTUnwrap(created.identities?.identity(at: root.path + "/created.txt"))
        XCTAssertEqual(try store.status().token, durable)
        try FileManager.default.moveItem(at: root.appendingPathComponent("created.txt"), to: root.appendingPathComponent("renamed.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("original.txt"))
        event(resident, ["created.txt", "renamed.txt", "original.txt"])
        try wait { try resident.view().0.count == 1 && resident.view().0.path(for: id) == root.path + "/renamed.txt" }
        XCTAssertEqual(try store.status().token, durable)
        XCTAssertEqual(old.count, 1)
        resident.stop()
        let saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(paths(saved), [root.path + "/renamed.txt"])
        XCTAssertEqual(saved.path(for: id), root.path + "/renamed.txt")
        XCTAssertEqual(saved.manifest.token.generation, durable.generation + 1)
    }
    func testPeriodicCommitCoalescesChangesAndEphemeralIdentityGapsRemainReadable() throws {
        try put("stable.txt")
        let resident = try start(seconds: 2); defer { resident.stop() }
        let durable = try store.status().token
        try put("temporary.txt"); event(resident, ["temporary.txt"])
        try wait { try resident.view().0.count == 2 }
        let temporaryID = try XCTUnwrap(resident.view().0.identities?.identity(at: root.path + "/temporary.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("temporary.txt"))
        try put("final.txt"); event(resident, ["temporary.txt", "final.txt"])
        try wait { try resident.view().0.identities?.identity(at: root.path + "/final.txt") != nil }
        let finalID = try XCTUnwrap(resident.view().0.identities?.identity(at: root.path + "/final.txt"))
        XCTAssertNotEqual(temporaryID, finalID)
        XCTAssertEqual(try store.status().token, durable)
        try wait { try store.status().token != durable }
        let saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(saved.path(for: finalID), root.path + "/final.txt")
        XCTAssertNil(saved.path(for: temporaryID))
        XCTAssertEqual(saved.manifest.token.generation, durable.generation + 1)
        XCTAssertNil(resident.status().lastError)
    }
    func testCreateThenDeleteCanCommitAnEmptyNetDelta() throws {
        try put("stable.txt")
        let resident = try start(); defer { resident.stop() }
        try put("temporary.txt"); event(resident, ["temporary.txt"])
        try wait { try resident.view().0.count == 2 }
        let id = try XCTUnwrap(resident.view().0.identities?.identity(at: root.path + "/temporary.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("temporary.txt"))
        event(resident, ["temporary.txt"])
        try wait { try resident.view().0.count == 1 }
        resident.stop()
        let saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(saved.count, 1)
        XCTAssertNil(saved.path(for: id))
        XCTAssertGreaterThan(try XCTUnwrap(saved.identities).nextID, id.value)
    }
    func testBackgroundRepairFlushesPendingChangesAndReplaysLaterMemoryUpdates() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(backgroundScanned: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks, persistenceSeconds: 60)
        defer { release.signal(); resident.stop() }
        try wait { resident.status().fullScans == 1 }
        try put("created.txt"); event(resident, ["created.txt"])
        try wait { try resident.view().0.count == 2 }
        let id = try XCTUnwrap(resident.view().0.identities?.identity(at: root.path + "/created.txt"))
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))])
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try store.status().entryCount, 2)
        XCTAssertEqual(resident.status().durableEventID, 0)
        try FileManager.default.moveItem(at: root.appendingPathComponent("created.txt"), to: root.appendingPathComponent("renamed.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("stable.txt"))
        event(resident, ["created.txt", "renamed.txt", "stable.txt"])
        try wait { try resident.view().0.count == 1 }
        XCTAssertEqual(try store.status().entryCount, 2)
        release.signal()
        try wait { resident.status().fullScans == 2 && resident.status().reconciling == false }
        let saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(paths(saved), [root.path + "/renamed.txt"])
        XCTAssertEqual(saved.path(for: id), root.path + "/renamed.txt")
    }
    func testCompactionInstallationCannotOverwriteBufferedUpdate() throws {
        try put("stable.txt")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let hooks = ResidentTestHooks(compactionPreparing: {
            entered.signal(); _ = release.wait(timeout: .now() + 10)
        }, suppressNativeEvents: true, persistencePathLimit: 1)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks, persistenceSeconds: 60)
        defer { release.signal(); resident.stop() }
        try wait { resident.status().fullScans == 1 }
        for i in 0..<8 {
            let names = ["pair-\(i)-a.txt", "pair-\(i)-b.txt"]
            for name in names { try put(name) }
            event(resident, names)
            try wait { try store.status().entryCount == 3 + i * 2 }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        try put("late.txt"); event(resident, ["late.txt"])
        try wait { try resident.view().0.count == 18 }
        let id = try XCTUnwrap(resident.view().0.identities?.identity(at: root.path + "/late.txt"))
        XCTAssertEqual(try store.status().entryCount, 17)
        release.signal()
        try wait { resident.status().compacting == false && resident.status().pendingPersistence == false }
        let saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(saved.count, 18)
        XCTAssertEqual(saved.path(for: id), root.path + "/late.txt")
        XCTAssertNil(resident.status().lastError)
    }
    func testPersistenceFailureBacksOffWithoutFullScanAndKeepsOldCursor() throws {
        try put("stable.txt")
        let failed = DispatchSemaphore(value: 0)
        var first = true
        let hooks = ResidentTestHooks(suppressNativeEvents: true, beforeBufferedCommit: {
            if first { first = false; failed.signal(); throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 0.5)
        defer { resident.stop() }
        let durable = try store.status().token
        let cursor = resident.status().durableEventID
        try put("created.txt"); event(resident, ["created.txt"])
        try wait { try resident.view().0.count == 2 }
        XCTAssertEqual(failed.wait(timeout: .now() + 3), .success)
        try wait { resident.status().lastError != nil }
        XCTAssertEqual(try store.status().token, durable)
        XCTAssertEqual(resident.status().durableEventID, cursor)
        XCTAssertEqual(resident.status().fullScans, 1)
        try put("later.txt"); event(resident, ["later.txt"])
        try wait { try store.status().entryCount == 3 }
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertNil(resident.status().lastError)
    }
    func testPendingCapacityFlushesEarlyWithoutChangingPublishedIDs() throws {
        try put("stable.txt")
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false,
            hooks: ResidentTestHooks(suppressNativeEvents: true, persistencePathLimit: 4), persistenceSeconds: 60)
        defer { resident.stop() }
        for i in 0..<6 { try put("new-\(i).txt") }
        event(resident, (0..<6).map { "new-\($0).txt" })
        try wait { try store.status().entryCount == 7 }
        let live = try resident.view().0, saved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        for row in 0..<live.count {
            XCTAssertEqual(saved.path(for: try XCTUnwrap(live.identity(at: row))), live.path(at: row))
        }
        XCTAssertEqual(resident.status().pendingPersistence, false)
    }
    func testHealthyJournalDoesNotTriggerPeriodicFullScans() throws {
        try put("stable.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        XCTAssertTrue(scope.rescanPaths.isEmpty)
        let resident = try start(interval: 1, volumes: true); defer { resident.stop() }
        let token = try store.status().token
        Thread.sleep(forTimeInterval: 2.3)
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertEqual(try store.status().token, token)
    }
    func testAppliedCursorBarrierCommitsDelayedCheckpointWithoutChangingIndexGeneration() throws {
        try put("stable.txt")
        let resident = try start(volumes: true); defer { resident.stop() }
        let db = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
        let before = try XCTUnwrap(db.recoveryHeader()), cp = try XCTUnwrap(before.volumeCheckpoint)
        let key = try XCTUnwrap(cp.cursors.keys.first), cursor = cp.cursors[key]!
        let marker = base.appendingPathComponent("outside-watched-root.txt")
        try Data("marker".utf8).write(to: marker)
        try wait { FSEventsGetCurrentEventId() > cursor }
        let next = FSEventsGetCurrentEventId()
        resident.receive([FileEvent(path: root.path + "/stable.txt", flags: UInt32(kFSEventStreamEventFlagItemModified), id: next, volumeKey: key)])
        try wait { resident.status().incrementalBatches == 1 }
        XCTAssertEqual(try db.recoveryHeader()?.volumeCheckpoint?.cursors[key], cursor)
        try resident.flushAppliedCheckpoint()
        let after = try XCTUnwrap(db.recoveryHeader())
        XCTAssertEqual(after.volumeCheckpoint?.cursors[key], next)
        XCTAssertEqual(after.token, before.token)
        XCTAssertEqual(after.session, before.session)
        XCTAssertEqual(after.nextID, before.nextID)
    }
    func testCompletedFullRepairRestartsThePeriodicTimer() throws {
        try put("stable.txt")
        let fired = DispatchSemaphore(value: 0)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 2, backgroundStartup: false,
            hooks: ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true, periodicTimerFired: { fired.signal() }),
            persistenceSeconds: 60)
        defer { resident.stop() }
        Thread.sleep(forTimeInterval: 1.2)
        resident.requestReconciliation()
        try wait { resident.status().fullScans == 2 }
        XCTAssertEqual(fired.wait(timeout: .now() + 1), .timedOut)
        XCTAssertEqual(fired.wait(timeout: .now() + 2), .success)
    }
    func testTransientTopologyCaptureRetriesWithoutFullScanOrLostUpdate() throws {
        try put("stable.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: root.deletingLastPathComponent().appendingPathComponent("index").path)
        var attempts = 0
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true)
        hooks.captureTopology = {
            attempts += 1
            if attempts < 3 { throw invalidIndex("fixture mount disappeared during capture") }
            return scope
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 60)
        defer { resident.stop() }
        try put("during-transition.txt")
        resident.receive([FileEvent(path: "/Volumes/transient-fixture", flags: UInt32(kFSEventStreamEventFlagMount))])
        event(resident, ["during-transition.txt"])
        try wait { resident.status().ignoredTopologyEvents == 1 }
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertEqual(try resident.view().0.count, 2)
        XCTAssertEqual(resident.status().repairEvents?.filter { $0["stage"] == "topology-capture-retry" }.count, 2)
        XCTAssertNotNil(resident.status().phaseIO?["refresh"])
    }

    func testUnrelatedMountNotificationsDoNotRescanAndLiveUpdatesContinue() throws {
        try put("stable.txt")
        let resident = try start(volumes: true); defer { resident.stop() }
        let token = try store.status().token
        resident.receive([FileEvent(path: "/Volumes/unrelated-fixture", flags: UInt32(kFSEventStreamEventFlagMount))])
        try wait { resident.status().ignoredTopologyEvents == 1 }
        resident.receive([FileEvent(path: "/Volumes/unrelated-fixture", flags: UInt32(kFSEventStreamEventFlagUnmount))])
        try wait { resident.status().ignoredTopologyEvents == 2 }
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertEqual(resident.status().incrementalBatches, 0)
        XCTAssertEqual(try store.status().token, token)
        try put("new.txt"); event(resident, ["new.txt"])
        try wait { try resident.view().0.count == 2 }
        try FileManager.default.removeItem(at: root.appendingPathComponent("new.txt"))
        event(resident, ["new.txt"])
        try wait { try resident.view().0.count == 1 }
        XCTAssertEqual(resident.status().fullScans, 1)
    }
    func testMountFlagCannotHideDroppedEventsAndReasonIsRecorded() throws {
        try put("stable.txt")
        let resident = try start(volumes: true); defer { resident.stop() }
        try put("missing-event.txt")
        resident.receive([FileEvent(path: root.path,
            flags: UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagKernelDropped))])
        try wait { resident.status().fullScans == 2 }
        XCTAssertEqual(try resident.view().0.count, 2)
        XCTAssertEqual(resident.status().fullScanAttempts, 2)
        XCTAssertEqual(resident.status().fullScanReasons?["kernel-dropped-events"], 1)
    }
    func testDuplicateNotificationsCoalesceAndHotspotAccountingIsBounded() throws {
        try put("stable.txt")
        let resident = try start(); defer { resident.stop() }
        try put("new.txt")
        event(resident, Array(repeating: "new.txt", count: 5000))
        try wait { try resident.view().0.count == 2 }
        XCTAssertEqual(resident.status().incrementalBatches, 1)
        XCTAssertEqual(resident.status().fullScans, 1)
        for i in 0..<40 { try put("group-\(i)/file.txt") }
        event(resident, (0..<40).map { "group-\($0)" })
        try wait { try resident.view().0.count == 82 }
        let status = resident.status()
        XCTAssertLessThanOrEqual(status.inspectedByDirectory?.count ?? 0, 32)
        XCTAssertEqual((status.inspectedByDirectory ?? [:]).values.reduce(0, +) + (status.otherInspectedEntries ?? 0),
            status.incrementalInspectedEntries)
        XCTAssertGreaterThan(status.otherInspectedEntries ?? 0, 0)
    }
    func testDirectoryPermissionGrantRepairsPreviouslyUnreadableChildren() throws {
        guard geteuid() != 0 else { throw XCTSkip("requires an unprivileged process") }
        try put("protected/nested.txt")
        let directory = root.appendingPathComponent("protected")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let resident = try start(); defer { resident.stop() }
        XCTAssertEqual(try resident.view().0.count, 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        event(resident, ["protected"], flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemInodeMetaMod))
        try wait { try resident.view().0.count == 2 }
        XCTAssertNotNil(try resident.view().0.identities?.identity(at: root.path + "/protected/nested.txt"))
        XCTAssertFalse(FileEvent(path: directory.path,
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod)).scansRootChildrenOnly)
        XCTAssertFalse(FileEvent(path: directory.path,
            flags: UInt32(kFSEventStreamEventFlagItemXattrMod), directoryHistory: true).scansChildrenOnly)
    }
    func testOrdinaryDirectoryEventDoesNotWalkUnchangedDescendants() throws {
        for i in 0..<200 { try put("parent/nested/file-\(i).txt") }
        let resident = try start(); defer { resident.stop() }
        event(resident, ["parent"], flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified))
        try wait { resident.status().incrementalBatches > 0 }
        XCTAssertLessThan(resident.status().lastInspectedEntries, 10)
        XCTAssertEqual(try resident.view().0.count, 202)
    }
    func testFreshSubtreeCoverageCanBeProvenDespiteUnlocatedOldErrorsElsewhere() throws {
        try put("folder/stable.txt")
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 1000, strict: true, token: SnapshotToken())
        var coverage = scan.coverage; coverage.errors = 100; coverage.samples = []
        let unknown = ScannedIndex(root: scan.root, startedAt: scan.startedAt, completedAt: scan.completedAt,
            coverage: coverage, search: scan.search, parents: scan.parents, metadata: scan.metadata.materialized)
        var tree = IncrementalTree(unknown, storage: store.directory.path)
        let folder = root.path + "/folder"
        XCTAssertFalse(tree.hasCompleteReadOnlyCoverage(folder))
        _ = try tree.refresh(paths: [folder], limit: 1000, bestEffort: true)
        XCTAssertTrue(tree.hasCompleteReadOnlyCoverage(folder))
        XCTAssertFalse(tree.hasCompleteReadOnlyCoverage(root.path))
    }

    func testMoveOutAndBackSameStatInOneBufferWindowKeepsDiskIdentityAligned() throws {
        try put("a.txt", "same-content")
        let resident = try start(seconds: 60); defer { resident.stop() }
        let pathA = root.path + "/a.txt"
        let originalID = try XCTUnwrap(resident.view().0.identities?.identity(at: pathA))
        let outside = base.appendingPathComponent("stashed-a.txt")
        // Move out (retires originalID, frees local slot LIFO) and move the exact
        // same inode back within one 60s buffer window (reuses local slot with new stableID).
        try FileManager.default.moveItem(at: root.appendingPathComponent("a.txt"), to: outside)
        event(resident, ["a.txt"])
        try wait { try resident.view().0.count == 0 }
        try FileManager.default.moveItem(at: outside, to: root.appendingPathComponent("a.txt"))
        event(resident, ["a.txt"])
        try wait { try resident.view().0.count == 1 }
        let reboundID = try XCTUnwrap(resident.view().0.identities?.identity(at: pathA))
        XCTAssertNotEqual(reboundID, originalID)
        // Flush buffer, then delete a.txt so the next delta references reboundID.
        try resident.flushAppliedCheckpoint()
        let midSaved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(midSaved.identities?.identity(at: pathA), reboundID)
        try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
        event(resident, ["a.txt"])
        try wait { try resident.view().0.count == 0 }
        resident.stop()
        let finalSaved = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(finalSaved.count, 0)
        XCTAssertNil(finalSaved.path(for: reboundID))
    }

    func testTransientTopologyFailurePreservesDurableVolumeCheckpointDuringLiveUpdates() throws {
        try put("stable.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: root.deletingLastPathComponent().appendingPathComponent("index").path)
        var attempts = 0
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true, persistencePathLimit: 1)
        hooks.captureTopology = {
            attempts += 1
            if attempts < 3 { throw invalidIndex("transient mount disappeared") }
            return scope
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 60)
        defer { resident.stop() }
        let db = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: false)
        let originalCheckpoint = try XCTUnwrap(db.recoveryHeader()?.volumeCheckpoint)
        // Trigger topology capture failure #1 alongside 2 live file updates that force an early buffer flush.
        try put("one.txt"); try put("two.txt")
        resident.receive([FileEvent(path: "/Volumes/transient", flags: UInt32(kFSEventStreamEventFlagMount))])
        event(resident, ["one.txt", "two.txt"])
        try wait { try store.status().entryCount == 3 }
        // SQLite must still retain a valid non-nil volumeCheckpoint during retry.
        let duringRetry = try db.recoveryHeader()?.volumeCheckpoint
        XCTAssertNotNil(duringRetry)
        XCTAssertEqual(duringRetry?.scope, originalCheckpoint.scope)
        try wait { resident.status().ignoredTopologyEvents == 1 }
        XCTAssertEqual(resident.status().fullScans, 1)
    }

    func testPersistenceFailureDuringFullRepairPreservesFullScanFlag() throws {
        try put("stable.txt")
        let failed = DispatchSemaphore(value: 0)
        var shouldFail = true
        let hooks = ResidentTestHooks(suppressNativeEvents: true, beforeBufferedCommit: {
            if shouldFail { shouldFail = false; failed.signal(); throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        })
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 0.5)
        defer { resident.stop() }
        try put("buffered.txt"); event(resident, ["buffered.txt"])
        try wait { try resident.view().0.count == 2 }
        try put("missed-by-drop.txt")
        // Trigger a required full scan while bufferedBase != nil; beforeBufferedCommit throws ENOSPC once.
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))])
        XCTAssertEqual(failed.wait(timeout: .now() + 5), .success)
        // After persistence retry succeeds, the full scan must NOT be lost!
        try wait { resident.status().fullScans == 2 }
        XCTAssertEqual(try resident.view().0.count, 3)
        XCTAssertNil(resident.status().lastError)
    }

    func testReadableDirectoryXattrEventStaysShallowWithoutSubtreeOrRootFullScan() throws {
        for i in 0..<100 { try put("parent/nested/file-\(i).txt") }
        let resident = try start(); defer { resident.stop() }
        event(resident, ["parent"], flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod))
        try wait { resident.status().incrementalBatches == 1 }
        XCTAssertLessThan(resident.status().lastInspectedEntries, 10)
        XCTAssertEqual(resident.status().fullScans, 1)
        // An xattr mod on the already-readable root must also stay shallow instead of full-scanning.
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod))])
        try wait { resident.status().incrementalBatches == 2 }
        XCTAssertEqual(resident.status().fullScans, 1)
    }

    func testEphemeralDirectoryDeletionOrReplacementDoesNotEscalateToFullScan() throws {
        try put("stable.txt")
        let resident = try start(seconds: 60); defer { resident.stop() }
        // Exercise concurrent creation, replacement by regular file, and deletion of
        // subdirectories while incremental directory refreshes run; none may escalate
        // ENOENT / ENOTDIR / ESTALE into update-or-scan-failed full scans.
        for i in 0..<25 {
            let dir = root.appendingPathComponent("ephemeral-\(i)")
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("nested"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("nested/file.txt"))
            event(resident, ["ephemeral-\(i)", "ephemeral-\(i)/nested/file.txt"])
            if i % 2 == 0 {
                try FileManager.default.removeItem(at: dir)
            } else {
                try FileManager.default.removeItem(at: dir)
                try Data("now-a-file".utf8).write(to: dir)
            }
            event(resident, ["ephemeral-\(i)"])
        }
        try wait {
            let snap = try resident.view().0
            let expectedFiles = 1 + (0..<25).filter { $0 % 2 == 1 }.count
            return snap.count == expectedFiles && resident.status().pendingPaths == 0
        }
        let status = resident.status()
        XCTAssertEqual(status.fullScans, 1)
        XCTAssertNil(status.fullScanReasons?["update-or-scan-failed"])
        XCTAssertNil(status.lastError)
    }

    func testDirectoryXattrEventWithDeeplyNestedUnreadableChildStaysShallow() throws {
        for i in 0..<100 { try put("parent/nested/file-\(i).txt") }
        try put("parent/deep/protected/secret.txt")
        let protected = root.appendingPathComponent("parent/deep/protected")
        XCTAssertEqual(chmod(protected.path, 0o000), 0)
        defer { _ = chmod(protected.path, 0o700) }

        let resident = try start(); defer { resident.stop() }
        XCTAssertNil(try resident.view().0.identities?.identity(at: protected.appendingPathComponent("secret.txt").path))

        // An xattr/owner touch on `parent` cannot unlock a grandchild directory 2 levels down.
        event(resident, ["parent"], flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod))
        try wait { resident.status().incrementalBatches == 1 }
        XCTAssertLessThan(resident.status().lastInspectedEntries, 15)
        XCTAssertEqual(resident.status().fullScans, 1)

        // Granting permission on `protected` itself must still trigger recursive repair.
        XCTAssertEqual(chmod(protected.path, 0o700), 0)
        event(resident, ["parent/deep/protected"], flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemChangeOwner))
        try wait { try resident.view().0.identities?.identity(at: protected.appendingPathComponent("secret.txt").path) != nil }
        XCTAssertEqual(resident.status().fullScans, 1)
    }

    func testLiveSingleDirectoryDataEventDoesNotFanOutIntoFirmlinks() {
        let dataKey = "vol:journal:/System/Volumes/Data"
        let xattr = FileEvent(path: "/System/Volumes/Data/",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod),
            volumeKey: dataKey)
        XCTAssertEqual(ResidentIndex.eventRepairScopes(for: xattr, root: "/"), ["/System/Volumes/Data"])

        let modified = FileEvent(path: "/System/Volumes/Data",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified),
            volumeKey: dataKey)
        XCTAssertEqual(ResidentIndex.eventRepairScopes(for: modified, root: "/"), ["/System/Volumes/Data"])

        let usersXattr = FileEvent(path: "/System/Volumes/Data/Users",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod),
            volumeKey: dataKey)
        XCTAssertEqual(ResidentIndex.eventRepairScopes(for: usersXattr, root: "/"), ["/Users"])

        let rootCoalesced = FileEvent(path: "/",
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
            volumeKey: "vol:journal:/")
        XCTAssertEqual(ResidentIndex.eventRepairScopes(for: rootCoalesced, root: "/"), ["/"])

        let coalesced = FileEvent(path: "/System/Volumes/Data/",
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
            volumeKey: dataKey)
        XCTAssertEqual(ResidentIndex.eventRepairScopes(for: coalesced, root: "/"), ["/"])

        let subAncestor = FileEvent(path: "/System/Volumes/Data/System",
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
            volumeKey: dataKey)
        XCTAssertTrue(ResidentIndex.eventRepairScopes(for: subAncestor, root: "/").contains("/System/Library/AssetsV2"))

        let offlineHistory = FileEvent(path: "/System/Volumes/Data",
            flags: 0, volumeKey: dataKey, directoryHistory: true)
        let offlineScopes = ResidentIndex.eventRepairScopes(for: offlineHistory, root: "/")
        XCTAssertTrue(offlineScopes.contains("/Users"))
    }

    func testRapidMountBurstSettlesBeforeSingleTopologyCheckWhileLiveUpdatesContinue() throws {
        try put("stable.txt")
        let storagePath = root.deletingLastPathComponent().appendingPathComponent("index").path
        let scope = try VolumeEventScope.capture(root: root.path, storage: storagePath)
        var captureCalls = 0
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true)
        hooks.captureTopology = {
            captureCalls += 1
            return scope
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 60)
        defer { resident.stop() }

        // Simulate macOS Software Update mounting/unmounting transient images over ~0.3s
        // while a live file edit arrives mid-burst.
        for i in 0..<4 {
            let flag = i % 2 == 0 ? UInt32(kFSEventStreamEventFlagMount) : UInt32(kFSEventStreamEventFlagUnmount)
            resident.receive([FileEvent(path: "/System/Volumes/Update/mnt1", flags: flag)])
            if i == 1 {
                try put("live.txt")
                event(resident, ["live.txt"])
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // Live edit publishes promptly even before the 1.5s topology settle finishes.
        try wait { try resident.view().0.count == 2 }
        XCTAssertEqual(captureCalls, 0)
        // Once settled, the entire 4-event mount burst coalesces into a single topology check.
        try wait { resident.status().ignoredTopologyEvents == 1 }
        XCTAssertEqual(captureCalls, 1)
        XCTAssertEqual(resident.status().fullScans, 1)
    }

    func testTransientStreamStartAndSeedScopeDriftRetriesWithoutExtraFullScan() throws {
        try put("stable.txt")
        let storagePath = root.deletingLastPathComponent().appendingPathComponent("index").path
        let realScope = try VolumeEventScope.capture(root: root.path, storage: storagePath)
        let transientVolume = VolumeEventScope.Volume(
            mount: root.path + "/transient-mnt", filesystem: "apfs", device: 999_999,
            flags: UInt32(MNT_LOCAL | MNT_RDONLY), volumeUUID: nil, journalUUID: nil,
            object: realScope.volumes[0].object, binding: nil)
        let expandedScope = VolumeEventScope(
            root: realScope.root, storage: realScope.storage, exclusions: realScope.exclusions,
            volumes: (realScope.volumes + [transientVolume]).sorted { $0.mount.utf8.lexicographicallyPrecedes($1.mount.utf8) },
            rescanPaths: (realScope.rescanPaths + [transientVolume.mount]).sorted())

        var captureStep = 0
        var failStreamStartOnce = true
        var failSeedOnce = true
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true)
        hooks.captureTopology = {
            captureStep += 1
            return captureStep == 1 ? expandedScope : realScope
        }
        hooks.beforeVolumeWatcherStart = {
            // Only fail during topology transition (after initial startup succeeded).
            if captureStep == 1 && failStreamStartOnce {
                failStreamStartOnce = false
                throw invalidIndex("mounted volume scope changed while starting streams")
            }
        }
        hooks.beforeReconciliationSeed = {
            // Only fail on the second full scan (triggered below), not initial startup.
            if captureStep >= 2 && failSeedOnce {
                failSeedOnce = false
                throw invalidIndex("mounted volume scope changed while seeding streams")
            }
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 0)
        defer { resident.stop() }
        XCTAssertEqual(resident.status().fullScans, 1)

        // 1. Trigger a topology event whose first stream start hits transient mount drift.
        //    Old watcher must stay alive and retry without triggering a full scan.
        resident.receive([FileEvent(path: transientVolume.mount, flags: UInt32(kFSEventStreamEventFlagMount))])
        try wait { resident.status().ignoredTopologyEvents == 1 }
        XCTAssertEqual(resident.status().fullScans, 1)
        XCTAssertNil(resident.status().fullScanReasons?["volume-transition-repair-failed"])
        XCTAssertTrue((resident.status().repairEvents ?? []).contains { $0["stage"] == "topology-stream-retry" })

        // 2. Trigger a genuine full scan whose first prepareReconciliationBoundary hits transient mount drift.
        //    Must retry cleanly without incrementing fullScanAttempts twice or recording update-or-scan-failed.
        try put("after-drop.txt")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))])
        try wait { resident.status().fullScans == 2 }
        let finalStatus = resident.status()
        XCTAssertEqual(finalStatus.fullScanAttempts, 2)
        XCTAssertNil(finalStatus.fullScanReasons?["update-or-scan-failed"])
        XCTAssertNil(finalStatus.lastError)
        XCTAssertTrue((finalStatus.repairEvents ?? []).contains { $0["stage"] == "full-start-retry" })
        XCTAssertEqual(try resident.view().0.count, 2)
    }

    func testTransientNoBrowseMountUnmountingBeforeSettleNeverScansOrCommits() throws {
        try put("stable.txt")
        let storagePath = root.deletingLastPathComponent().appendingPathComponent("index").path
        let realScope = try VolumeEventScope.capture(root: root.path, storage: storagePath)
        let mountDir = root.appendingPathComponent("Volumes/msu-target-ephemeral")
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        for i in 0..<40 { try put("Volumes/msu-target-ephemeral/sys-\(i).txt", "os-payload") }

        let transientVolume = VolumeEventScope.Volume(
            mount: mountDir.path, filesystem: "apfs", device: 999_998,
            flags: UInt32(MNT_LOCAL | MNT_RDONLY), volumeUUID: nil, journalUUID: nil,
            object: realScope.volumes[0].object, binding: nil)
        let mountedScope = VolumeEventScope(
            root: realScope.root, storage: realScope.storage, exclusions: realScope.exclusions,
            volumes: (realScope.volumes + [transientVolume]).sorted { $0.mount.utf8.lexicographicallyPrecedes($1.mount.utf8) },
            rescanPaths: (realScope.rescanPaths + [mountDir.path]).sorted())

        let stateLock = NSLock()
        var isMounted = false
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true)
        hooks.isNoBrowseMount = { $0 == mountDir.path }
        hooks.noBrowseSettleMilliseconds = 800
        hooks.captureTopology = {
            stateLock.lock(); defer { stateLock.unlock() }
            return isMounted ? mountedScope : realScope
        }
        // Start with only stable.txt (hide msu-target during initial scan, then create it on mount).
        try FileManager.default.removeItem(at: root.appendingPathComponent("Volumes"))
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 0)
        defer { resident.stop() }
        let initialDurable = resident.status().durablePublications ?? 0

        // Mount transient hidden volume AND touch a real user file concurrently.
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        for i in 0..<40 { try put("Volumes/msu-target-ephemeral/sys-\(i).txt", "os-payload") }
        stateLock.lock(); isMounted = true; stateLock.unlock()
        resident.receive([
            FileEvent(path: root.appendingPathComponent("Volumes").path, flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)),
            FileEvent(path: mountDir.path, flags: UInt32(kFSEventStreamEventFlagMount)),
            FileEvent(path: mountDir.path, flags: 0),
        ])
        try put("user-live.txt")
        event(resident, ["user-live.txt"])

        // User file publishes promptly while hidden mount is still deferred.
        try wait { try resident.view().0.identities?.identity(at: self.root.path + "/user-live.txt") != nil }
        XCTAssertEqual(try resident.view().0.count, 2)
        try wait { (resident.status().repairEvents ?? []).contains { $0["stage"] == "topology-nobrowse-defer" } }

        // Unmount before the 800ms hidden-mount stabilization window elapses.
        stateLock.lock(); isMounted = false; stateLock.unlock()
        try FileManager.default.removeItem(at: root.appendingPathComponent("Volumes"))
        resident.receive([FileEvent(path: mountDir.path, flags: UInt32(kFSEventStreamEventFlagUnmount))])

        try wait { resident.status().ignoredTopologyEvents == 1 && resident.status().pendingPaths == 0 }
        let st = resident.status()
        XCTAssertEqual(st.fullScans, 1)
        XCTAssertNil(st.scopedVolumeRepairs)
        XCTAssertNil(st.inspectedByDirectory?[mountDir.path])
        // Only the 1 user-live.txt update should have committed (not +40/-40 mount churn).
        XCTAssertEqual(st.durablePublications, initialDurable + 1)
    }

    func testLargeCoordinateBurstBuffersAndCancelsOutWithoutDirectBaseRewrite() throws {
        try put("stable.txt")
        var hooks = ResidentTestHooks(suppressNativeEvents: true)
        hooks.changeCaptureBudget = ChangePathBudget(paths: 4, utf8Bytes: 256)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 5000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 60)
        defer { resident.stop() }
        let durableBefore = try store.status().token

        // Add 30 files (exceeds budget -> requiresCoordinateChanges == true).
        for i in 0..<30 { try put("staging/file-\(i).txt", "payload-\(i)") }
        event(resident, ["staging"])
        try wait { try resident.view().0.count == 32 }

        // Must be buffered in memory, NOT synchronously direct-committed to disk!
        XCTAssertEqual(try store.status().token, durableBefore)
        XCTAssertNil(resident.status().phaseIO?["commit-direct"])

        // Delete the staging folder inside the same buffer window; net disk diff is 0 rows!
        try FileManager.default.removeItem(at: root.appendingPathComponent("staging"))
        event(resident, ["staging"])
        try wait { try resident.view().0.count == 1 }
        try resident.flushAppliedCheckpoint()

        XCTAssertNil(resident.status().phaseIO?["commit-direct"])
        XCTAssertEqual(resident.status().lastStorageWrite?.changedEntries, 0)
        XCTAssertNil(resident.status().payloadBytesByWriteMode?["compaction"])
        XCTAssertEqual(try XCTUnwrap(store.loadTree().mappedSnapshot).count, 1)
    }

    func testRegularFileXattrAndFinderInfoEventsAreIgnoredWithoutDroppingModificationsOrDirPermissions() throws {
        // Pure non-indexed metadata on regular files is ignored.
        XCTAssertTrue(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod)).isIgnoredFileMetadataEvent)
        XCTAssertTrue(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemFinderInfoMod)).isIgnoredFileMetadataEvent)
        XCTAssertTrue(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemChangeOwner)).isIgnoredFileMetadataEvent)
        XCTAssertTrue(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod |
                          kFSEventStreamEventFlagItemFinderInfoMod | kFSEventStreamEventFlagItemChangeOwner)).isIgnoredFileMetadataEvent)

        // Content, inode mode, structural, directory, symlink, and directory-history events are never ignored.
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod |
                          kFSEventStreamEventFlagItemModified)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemInodeMetaMod)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated |
                          kFSEventStreamEventFlagItemXattrMod)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCloned |
                          kFSEventStreamEventFlagItemXattrMod)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/dir",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemXattrMod)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/link",
            flags: UInt32(kFSEventStreamEventFlagItemIsSymlink | kFSEventStreamEventFlagItemXattrMod)).isIgnoredFileMetadataEvent)
        XCTAssertFalse(FileEvent(path: "/tmp/a.txt",
            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod),
            directoryHistory: true).isIgnoredFileMetadataEvent)

        // End-to-end: ResidentIndex skips refresh for pure xattr/FinderInfo/owner events on regular files,
        // while still applying real modifications and advancing cursors.
        try put("doc.txt", "v1")
        let resident = try start(seconds: 60)
        defer { resident.stop() }
        let batchesBefore = resident.status().incrementalBatches
        let docPath = root.appendingPathComponent("doc.txt").path

        resident.receive([
            FileEvent(path: docPath, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod), id: 101),
            FileEvent(path: docPath, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemFinderInfoMod), id: 102),
            FileEvent(path: docPath, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemChangeOwner), id: 103),
        ])
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(resident.status().incrementalBatches, batchesBefore)
        XCTAssertEqual(resident.status().pendingPaths, 0)

        try put("doc.txt", "version-2-longer")
        resident.receive([
            FileEvent(path: docPath, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod |
                                                   kFSEventStreamEventFlagItemModified), id: 104),
        ])
        try wait { resident.status().incrementalBatches == batchesBefore + 1 }
        try resident.flushAppliedCheckpoint()
        XCTAssertEqual(try resident.view().0.entry(atPath: docPath)?.metadata.size, 16)
    }

    func testMountAndUnmountWithinBufferedPersistenceWindowUsesScopedRepairWithoutFullScan() throws {
        try put("stable.txt")
        let mountDir = root.appendingPathComponent("Volumes/ephemeral")
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        var st = stat()
        XCTAssertEqual(lstat(mountDir.path, &st), 0)
        let storagePath = root.deletingLastPathComponent().appendingPathComponent("index").path
        let realScope = try VolumeEventScope.capture(root: root.path, storage: storagePath)
        let transientVolume = VolumeEventScope.Volume(
            mount: mountDir.path, filesystem: "apfs", device: st.st_dev + 99, flags: UInt32(MNT_LOCAL),
            volumeUUID: nil, journalUUID: nil, object: ObjectObservation(st), binding: nil)
        let mountedScope = VolumeEventScope(
            root: realScope.root, storage: realScope.storage, exclusions: realScope.exclusions,
            volumes: (realScope.volumes + [transientVolume]).sorted { $0.mount.utf8.lexicographicallyPrecedes($1.mount.utf8) },
            rescanPaths: (realScope.rescanPaths + [mountDir.path]).sorted())

        let stateLock = NSLock()
        var isMounted = false
        var hooks = ResidentTestHooks(forceVolumeEvents: true, suppressNativeEvents: true)
        hooks.noBrowseSettleMilliseconds = 0
        hooks.captureTopology = {
            stateLock.lock(); defer { stateLock.unlock() }
            return isMounted ? mountedScope : realScope
        }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Volumes"))
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 180)
        defer { resident.stop() }

        // 1) Mount volume and index it (remains buffered inside the 180s persistence window).
        try put("Volumes/ephemeral/temp.txt", "hello")
        stateLock.lock(); isMounted = true; stateLock.unlock()
        resident.receive([FileEvent(path: mountDir.path, flags: UInt32(kFSEventStreamEventFlagMount))])
        try wait {
            resident.status().scopedVolumeRepairs == 1 &&
                (try? resident.view().0.entry(atPath: mountDir.appendingPathComponent("temp.txt").path)) != nil
        }
        XCTAssertEqual(resident.status().fullScans, 1)

        // 2) Unmount within the same 180s persistence window: must flush buffered scope and use
        //    scoped repair instead of falling back to "durable inventory differs from active streams".
        stateLock.lock(); isMounted = false; stateLock.unlock()
        try FileManager.default.removeItem(at: root.appendingPathComponent("Volumes"))
        resident.receive([FileEvent(path: mountDir.path, flags: UInt32(kFSEventStreamEventFlagUnmount))])
        try wait {
            resident.status().scopedVolumeRepairs == 2 &&
                (try? resident.view().0.entry(atPath: mountDir.appendingPathComponent("temp.txt").path)) == nil
        }

        let status = resident.status()
        XCTAssertEqual(status.fullScans, 1)
        XCTAssertFalse((status.repairEvents ?? []).contains { ($0["detail"] ?? "").contains("durable inventory differs") })
    }

    func testRepeatedUserDroppedEventsCoalesceDuringStormAndApplyAllFilesOnceQuiet() throws {
        try put("stable.txt")
        var hooks = ResidentTestHooks(suppressNativeEvents: true)
        hooks.droppedEventStormWindowMilliseconds = 60_000
        hooks.droppedEventCooldownSeconds = { streak in streak > 0 ? 0.6 : 0 }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, persistenceSeconds: 60)
        defer { resident.stop() }
        XCTAssertEqual(resident.status().fullScans, 1)

        // 1) Isolated first UserDropped runs promptly with zero storm cooldown.
        try put("first.txt")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
        try wait { resident.status().fullScans == 2 && (try? resident.view().0.entry(atPath: self.root.path + "/first.txt")) != nil }

        // 2) Rapid burst of 3 UserDropped events within the storm window slides the quiet
        //    cooldown and coalesces into ONE single full scan once the burst quiets down.
        for i in 1...3 {
            try put("storm-\(i).txt", "payload-\(i)")
            resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped))])
            if i < 3 { Thread.sleep(forTimeInterval: 0.25) }
        }
        // Still coalescing immediately after the 3rd burst event.
        XCTAssertEqual(resident.status().fullScans, 2)

        // Once quiet for 0.6s, exactly 1 coalesced full scan runs and captures all 3 files.
        try wait {
            resident.status().fullScans == 3 &&
                (try? resident.view().0.entry(atPath: self.root.path + "/storm-3.txt")) != nil
        }
        let view = try resident.view().0
        XCTAssertNotNil(view.entry(atPath: root.path + "/storm-1.txt"))
        XCTAssertNotNil(view.entry(atPath: root.path + "/storm-2.txt"))
        XCTAssertNotNil(view.entry(atPath: root.path + "/storm-3.txt"))
        XCTAssertEqual(resident.status().fullScans, 3)
    }

}
