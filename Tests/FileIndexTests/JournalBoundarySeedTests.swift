import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

final class JournalBoundarySeedTests: XCTestCase {
    private var base: URL!, root: URL!, index: URL!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-journal-seed-" + UUID().uuidString)
        root = base.appendingPathComponent("source 中文")
        index = base.appendingPathComponent("private index")
        for path in [root!, index!] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    func testRealMarkerProvidesPerDeviceHistoryBeforeOfflineChanges() throws {
        let binding = try RootBinding.capture(root.path)
        let seed = JournalBoundarySeed.capture(binding: binding, storage: index.path)
        XCTAssertGreaterThan(seed, 0, "A real private marker must be observed before the scan starts")
        guard seed > 0 else { return }
        XCTAssertLessThan(seed, UInt64.max)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: index.path), [])
        // Changes happen AFTER the seed and with no source stream running.
        let created = root.appendingPathComponent("offline 中文.txt")
        try Data("offline".utf8).write(to: created)
        let lock = NSLock(); var paths: [String] = []
        let stream = try FileEvents(binding: binding, since: seed) { events in
            lock.lock(); defer { lock.unlock() }
            paths.append(contentsOf: events.filter { !$0.historyDone }.map(\.path))
        }
        defer { stream.stop() }
        XCTAssertTrue(stream.waitForHistory(seconds: 5))
        let deadline = Date().addingTimeInterval(5)
        var found = false
        repeat {
            lock.lock(); found = paths.contains(created.path); lock.unlock()
            if !found { Thread.sleep(forTimeInterval: 0.03) }
        } while !found && Date() < deadline
        XCTAssertTrue(found, "Seed must replay the actual offline file: \(paths)")
        print("Private journal seed: device=\(binding.device) timeAPI=\(binding.boundary()) seed=\(seed) offline=\(found)")
    }

    func testRejectsDifferentJournalAndNonPrivateStorageWithoutMarkerWrites() throws {
        let binding = try RootBinding.capture(root.path)
        let changed = RootBinding(root: binding.root, device: binding.device,
            volumeUUID: binding.volumeUUID, journalUUID: "different", mount: binding.mount,
            relativeRoot: binding.relativeRoot, object: binding.object)
        XCTAssertEqual(JournalBoundarySeed.capture(binding: changed, storage: index.path), 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: index.path)
        XCTAssertEqual(JournalBoundarySeed.capture(binding: binding, storage: index.path), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: index.path), [])
    }

    func testMarkerCannotUseHistorySentinelUnrelatedPathOrDroppedCoverage() {
        let marker = index.appendingPathComponent("marker").path
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let observation = JournalBoundarySeed.Observation()
        observation.receive([
            FileEvent(path: marker, flags: UInt32(kFSEventStreamEventFlagHistoryDone), id: 100),
            FileEvent(path: marker + "-other", flags: file, id: 101),
            FileEvent(path: marker, flags: file, id: 0),
            FileEvent(path: marker, flags: file, id: .max),
            FileEvent(path: marker, flags: UInt32(kFSEventStreamEventFlagItemIsDir), id: 102)
        ], marker: marker)
        XCTAssertEqual(observation.result(), 0)
        observation.receive([FileEvent(path: marker, flags: file, id: 103)], marker: marker)
        XCTAssertEqual(observation.result(), 103)
        for dropped in [kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
                        kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagEventIdsWrapped,
                        kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagUnmount] {
            let invalid = JournalBoundarySeed.Observation()
            invalid.receive([FileEvent(path: marker, flags: file, id: 103),
                FileEvent(path: index.path, flags: UInt32(dropped), id: 104)], marker: marker)
            XCTAssertEqual(invalid.result(), 0, "A real marker cannot override lost coverage")
        }
    }

    func testTimeoutAndSymlinkStorageLeaveNoPrivateMarker() throws {
        let binding = try RootBinding.capture(root.path)
        XCTAssertEqual(JournalBoundarySeed.capture(binding: binding, storage: index.path, seconds: 0), 0)
        XCTAssertEqual(JournalBoundarySeed.capture(binding: binding, storage: index.path, seconds: .infinity), 0)
        let link = base.appendingPathComponent("index-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: index)
        XCTAssertEqual(JournalBoundarySeed.capture(binding: binding, storage: link.path), 0)
        // A real bounded wait timeout must remove its own created marker too.
        _ = JournalBoundarySeed.capture(binding: binding, storage: index.path, seconds: 0.000001)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: index.path), [])
    }

    func testInvalidMarkerCannotPublishResumableCheckpoint() throws {
        for volume in [false, true] {
            let directory = index.appendingPathComponent(volume ? "volume" : "device")
            let store = PersistentIndexStore(directory: directory)
            var hooks = ResidentTestHooks()
            hooks.deviceHistoryBoundary = { _, _ in 0 }
            hooks.journalBoundarySeed = { _, _ in .max }
            hooks.forceVolumeEvents = volume
            XCTAssertThrowsError(try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
                reconcileSeconds: 300, backgroundStartup: false, hooks: hooks))
            XCTAssertThrowsError(try store.status())
        }
    }

    func testUnavailableMarkerLeavesCheckpointNonResumable() throws {
        let store = PersistentIndexStore(directory: index)
        var hooks = ResidentTestHooks()
        hooks.deviceHistoryBoundary = { _, _ in 0 }
        hooks.journalBoundarySeed = { _, _ in 0 }
        hooks.suppressNativeEvents = true
        let first = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        XCTAssertEqual(first.status().durableEventID, 0)
        first.stop()
        let second = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        defer { second.stop() }
        XCTAssertEqual(second.status().fullScans, 1)
        XCTAssertEqual(second.status().durableEventID, 0)
        XCTAssertNotEqual(second.status().resumedFromHistory, true)
    }

    func testDeviceResidentReplaysOfflineChangesWhenTimeAPIRemainsZero() throws {
        try checkOfflineRecovery(volume: false, background: false)
    }
    func testVolumeResidentReplaysOfflineChangesWhenTimeAPIRemainsZero() throws {
        try checkOfflineRecovery(volume: true, background: false)
    }
    func testBackgroundDeviceResidentReplaysOfflineChangesWhenTimeAPIRemainsZero() throws {
        try checkOfflineRecovery(volume: false, background: true)
    }
    func testBackgroundVolumeResidentReplaysOfflineChangesWhenTimeAPIRemainsZero() throws {
        try checkOfflineRecovery(volume: true, background: true)
    }

    func testDeviceSeedCannotSkipChangeMadeAfterEnumeration() throws {
        try checkChangeAfterEnumeration(volume: false)
    }
    func testVolumeSeedCannotSkipChangeMadeAfterEnumeration() throws {
        try checkChangeAfterEnumeration(volume: true)
    }

    private func checkChangeAfterEnumeration(volume: Bool) throws {
        try Data("keep".utf8).write(to: root.appendingPathComponent("keep.txt"))
        let store = PersistentIndexStore(directory: index)
        var hooks = ResidentTestHooks()
        hooks.forceVolumeEvents = volume
        hooks.deviceHistoryBoundary = { _, _ in 0 }
        let first = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
        first.stop()
        do {
            let writer = try IndexWriter(directory: index)
            let saved = try XCTUnwrap(writer.recoveryHeader())
            let checkpoint = saved.volumeCheckpoint.map {
                VolumeEventCheckpoint(scope: $0.scope, cursors: $0.cursors.mapValues { _ in 0 })
            }
            try writer.savePosition(RecoveryState(token: saved.token, session: saved.session, nextID: saved.nextID,
                binding: saved.binding, eventID: 0, lastFullScan: saved.lastFullScan, volumeCheckpoint: checkpoint))
        }
        hooks.suppressNativeEvents = true
        hooks.backgroundScanned = {
            do { try Data("after enumeration".utf8).write(to: self.root.appendingPathComponent("during-scan.txt")) }
            catch { XCTFail("Fixture write: \(error)") }
        }
        let second = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        try waitFor(second) { $0.fullScans == 1 && $0.reconciling != true }
        // Suppression forces the next startup to use the saved pre-scan marker;
        // this row did not enter the snapshot via either scan or live delivery.
        XCTAssertEqual(try second.view().0.query(SearchRequest(literal: "during-scan")).totalCount, 0)
        second.stop()
        hooks.suppressNativeEvents = false; hooks.backgroundScanned = nil
        hooks.journalBoundarySeed = { _, _ in XCTFail("Saved history restore must not create a marker"); return 0 }
        let third = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { third.stop() }
        try waitFor(third) { $0.resumedFromHistory == true && $0.state == "watching" }
        XCTAssertEqual(third.status().fullScans, 0, String(describing: third.status()))
        XCTAssertEqual(try third.view().0.query(SearchRequest(literal: "during-scan")).totalCount, 1)
    }

    private func checkOfflineRecovery(volume: Bool, background: Bool) throws {
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        try Data("remove".utf8).write(to: root.appendingPathComponent("remove.txt"))
        let store = PersistentIndexStore(directory: index)
        var hooks = ResidentTestHooks()
        hooks.forceVolumeEvents = volume
        hooks.deviceHistoryBoundary = { _, _ in 0 }
        let first = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: background, hooks: hooks)
        try waitFor(first) { $0.state == "watching" }
        let child = try XCTUnwrap(first.view().0.identities?.identity(at: folder.appendingPathComponent("keep.txt").path))
        XCTAssertEqual(first.status().fullScans, 1)
        if volume {
            let cursors = try XCTUnwrap(first.status().durableVolumeCursors)
            XCTAssertFalse(cursors.isEmpty)
            XCTAssertTrue(cursors.values.allSatisfy { $0 > 0 && $0 < UInt64.max })
        } else { XCTAssertGreaterThan(first.status().durableEventID, 0) }
        first.stop()
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("remove.txt"))
        try Data("new offline".utf8).write(to: root.appendingPathComponent("new 中文.txt"))
        hooks.journalBoundarySeed = { _, _ in XCTFail("Saved history restore must not create a marker"); return 0 }
        let began = Date()
        let second = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: background, hooks: hooks)
        defer { second.stop() }
        try waitFor(second) { $0.state == "watching" && $0.resumedFromHistory == true }
        let historyReady = Date().timeIntervalSince(began)
        // HistoryDone is a replay barrier, not a promise that just-closed writes
        // have left the daemon's live latency buffer. Require the actual rows,
        // as well as zero scans, and record the complete catch-up latency.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let candidate = try second.view().0
            if try candidate.path(for: child) == root.appendingPathComponent("renamed/keep.txt").path &&
                candidate.query(SearchRequest(literal: "remove.txt")).totalCount == 0 &&
                candidate.query(SearchRequest(literal: "new 中文")).totalCount == 1 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let view = try second.view().0
        XCTAssertEqual(second.status().fullScans, 0, String(describing: second.status()))
        XCTAssertNil(second.status().lastError)
        XCTAssertEqual(view.path(for: child), root.appendingPathComponent("renamed/keep.txt").path)
        XCTAssertEqual(try view.query(SearchRequest(literal: "remove.txt")).totalCount, 0)
        XCTAssertEqual(try view.query(SearchRequest(literal: "new 中文")).totalCount, 1)
        let oracle = try DirectoryIndexer.scan(root: root.path, excluding: index.path, limit: 1000,
            strict: true, token: SnapshotToken())
        XCTAssertEqual(IncrementalTree(ScannedIndex(snapshot: try second.snapshot()), storage: index.path).entries,
                       IncrementalTree(oracle, storage: index.path).entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: index.path).contains {
            $0.hasPrefix(".history-boundary-")
        })
        print("Zero time-API offline recovery: volume=\(volume) background=\(background) historyReadyMs=\(historyReady * 1000) completeRowsMs=\(Date().timeIntervalSince(began) * 1000) fullScans=\(second.status().fullScans)")
    }

    private func waitFor(_ resident: ResidentIndex, _ predicate: (ResidentStatus) -> Bool) throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let status = resident.status()
            if predicate(status) { return }
            if status.state == "failed" { break }
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTFail("Resident recovery did not converge: \(resident.status())")
    }
}
