import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

final class VolumeRecoveryTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-volume-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func put(_ name: String, _ text: String = "data") throws {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func start(force: Bool = false, events: (([FileEvent]) -> Void)? = nil) throws -> ResidentIndex {
        var hooks = ResidentTestHooks(); hooks.forceVolumeEvents = true
        hooks.eventsObserved = events
        return try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, forceReconcile: force)
    }
    /// Model a pre-existing watched root. The time API deliberately returns a
    /// conservative lower bound and can include this fixture's own mkdir event.
    /// Observe an actual per-device event after fixture setup but BEFORE scanning;
    /// that cursor is safe for the scan's checkpoint and does not skip offline work.
    private func establishedRootCheckpoint() throws -> VolumeEventCheckpoint {
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let volume = try XCTUnwrap(scope.volumes.first { $0.binding?.root == root.path })
        let marker = base.appendingPathComponent("event-barrier")
        let lock = NSLock(); var markerID: UInt64 = 0
        let stream = try FileEvents(binding: RootBinding.capture(base.path), since: 0) { events in
            lock.lock(); defer { lock.unlock() }
            for event in events where event.path == marker.path && !event.requiresFullScan && !event.historyDone {
                markerID = max(markerID, event.id)
            }
        }
        defer { stream.stop(); try? FileManager.default.removeItem(at: marker) }
        try Data("barrier".utf8).write(to: marker)
        let deadline = Date().addingTimeInterval(5)
        var observed: UInt64 = 0
        repeat {
            stream.flushPendingEvents()
            lock.lock(); observed = markerID; lock.unlock()
            if observed == 0 { Thread.sleep(forTimeInterval: 0.03) }
        } while observed == 0 && Date() < deadline
        guard observed > 0 else { throw invalidIndex("fixture did not observe its per-device event barrier") }
        var cursors = scope.boundaries()
        cursors[volume.key] = max(cursors[volume.key] ?? 0, observed)
        return VolumeEventCheckpoint(scope: scope, cursors: cursors)
    }
    private func waitFor(_ resident: ResidentIndex, _ predicate: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try predicate() { return }
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTFail("volume history did not converge: \(resident.status())")
    }
    private func replacing(_ scope: VolumeEventScope, volumes: [VolumeEventScope.Volume]? = nil,
                           exclusions: [String]? = nil, rescans: [String]? = nil) -> VolumeEventScope {
        VolumeEventScope(root: scope.root, storage: scope.storage, exclusions: exclusions ?? scope.exclusions,
                         volumes: volumes ?? scope.volumes, rescanPaths: rescans ?? scope.rescanPaths)
    }
    private func replacing(_ volume: VolumeEventScope.Volume, mount: String? = nil, device: Int32? = nil,
                           uuid: String? = nil, journal: String? = nil) -> VolumeEventScope.Volume {
        VolumeEventScope.Volume(mount: mount ?? volume.mount, filesystem: volume.filesystem,
            device: device ?? volume.device, flags: volume.flags, volumeUUID: uuid ?? volume.volumeUUID,
            journalUUID: journal ?? volume.journalUUID, object: volume.object, binding: volume.binding)
    }
    private func seed(_ writer: IndexWriter, checkpoint: VolumeEventCheckpoint) throws -> PagedFileIndexSnapshot {
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000,
                                             strict: true, token: writer.nextToken())
        let canonical = try CanonicalScan(scan), pages = try canonical.pages(), identities = try EntryIdentities(pages: pages)
        let position = RecoveryPosition(binding: try RootBinding.capture(root.path), eventID: 0,
            lastFullScan: Date(timeIntervalSince1970: 946684800), volumeCheckpoint: checkpoint)
        let durable = try writer.commit(canonical.scanned, recovery: .full(token: scan.search.token, pages: pages,
            identities: identities, position: position))
        return PagedFileIndexSnapshot(manifest: durable.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                rebuiltRows: scan.search.count, rebuiltSearchRows: scan.search.count), identities: identities)
    }

    func testIdenticalPhysicalStreamsGroupAliasesButSeparateRootsAndJournals() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let primary = try XCTUnwrap(original.volumes.first { $0.binding != nil })
        let b = primary.binding!
        func alias(_ suffix: String, relative: String, journal: String) -> VolumeEventScope.Volume {
            let path = root.path + suffix
            let binding = RootBinding(root: path, device: b.device, volumeUUID: b.volumeUUID,
                journalUUID: journal, mount: path, relativeRoot: relative, object: b.object)
            return VolumeEventScope.Volume(mount: path, filesystem: primary.filesystem, device: b.device,
                flags: primary.flags, volumeUUID: b.volumeUUID, journalUUID: journal, object: b.object, binding: binding)
        }
        let same = alias("/alias", relative: b.relativeRoot, journal: b.journalUUID)
        let nested = alias("/nested", relative: b.relativeRoot + "/child", journal: b.journalUUID)
        let replaced = alias("/replaced", relative: b.relativeRoot, journal: "new-journal")
        let groups = VolumeFileEvents.streamGroups(replacing(original, volumes: [primary, same, nested, replaced]))
        XCTAssertEqual(groups.map { $0.map(\.key) }, [[primary.key, same.key], [nested.key], [replaced.key]])
    }

    func testOneNativeStreamDeliversEachAliasMappingAndCursor() throws {
        let binding = try RootBinding.capture(root.path)
        let alias = RootBinding(root: root.path + "-alias", device: binding.device, volumeUUID: binding.volumeUUID,
            journalUUID: binding.journalUUID, mount: binding.mount, relativeRoot: binding.relativeRoot, object: binding.object)
        let lock = NSLock(); var captured: [FileEvent] = []
        let stream = try FileEvents(binding: binding, since: 0, volumeKey: "primary", aliases: [(alias, "alias")]) { batch in
            lock.lock(); captured += batch; lock.unlock()
        }
        defer { stream.stop() }
        try put("aliased.txt")
        let deadline = Date().addingTimeInterval(5)
        var result: [FileEvent] = []
        repeat {
            stream.flushPendingEvents()
            lock.lock(); result = captured.filter { $0.path.hasSuffix("/aliased.txt") }; lock.unlock()
            if Set(result.compactMap(\.volumeKey)).count == 2 { break }
            Thread.sleep(forTimeInterval: 0.03)
        } while Date() < deadline
        XCTAssertTrue(result.contains { $0.volumeKey == "primary" && $0.path == root.path + "/aliased.txt" })
        XCTAssertTrue(result.contains { $0.volumeKey == "alias" && $0.path == alias.root + "/aliased.txt" })
        XCTAssertEqual(Set(result.filter { $0.volumeKey == "primary" }.map(\.id)), Set(result.filter { $0.volumeKey == "alias" }.map(\.id)))
    }

    func testMountTransitionKeepsRetainedCursorsAndRepairsOnlyChangedMounts() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let primary = try XCTUnwrap(original.volumes.first { $0.binding != nil })
        let external = replacing(primary, mount: root.path + "/external", device: primary.device + 1,
                                 uuid: "fixture-external", journal: "fixture-journal")
        let old = replacing(original, volumes: [primary])
        let next = replacing(old, volumes: [primary, external])
        let saved = VolumeEventCheckpoint(scope: old, cursors: [primary.key: 10])
        let plan = try XCTUnwrap(saved.transitioning(to: next,
            boundaries: [primary.key: 100, external.key: 200], ceilings: [primary.key: 300, external.key: 300]))
        XCTAssertEqual(plan.paths, [external.mount])
        XCTAssertEqual(plan.checkpoint.cursors, [primary.key: 10, external.key: 200])
        let removed = try XCTUnwrap(plan.checkpoint.transitioning(to: old,
            boundaries: [primary.key: 250], ceilings: [primary.key: 300]))
        XCTAssertEqual(removed.paths, [external.mount])
        XCTAssertEqual(removed.checkpoint.cursors, [primary.key: 10])
        let changed = replacing(external, journal: "replacement-journal")
        let replaced = replacing(old, volumes: [primary, changed])
        let replacement = try XCTUnwrap(plan.checkpoint.transitioning(to: replaced,
            boundaries: [primary.key: 250, changed.key: 270], ceilings: [primary.key: 300, changed.key: 300]))
        XCTAssertEqual(replacement.paths, [external.mount])
        XCTAssertEqual(replacement.checkpoint.cursors[changed.key], 270)
        XCTAssertEqual(replacement.checkpoint.cursors[primary.key], 10)
    }

    func testDataVolumeJournalResetFallsBackToReferenceReconciliationInsteadOfScopedFirmlinkRepair() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let primary = try XCTUnwrap(original.volumes.first { $0.binding != nil })
        let aliases = [(physical: "/System/Volumes/Data/Users", logical: "/Users"),
                       (physical: "/System/Volumes/Data/Library", logical: "/Library")]
        let data = replacing(primary, mount: "/System/Volumes/Data", journal: "journal-before-reset")
        let external = replacing(primary, mount: "/Volumes/External", device: primary.device + 1,
                                 uuid: "fixture-external", journal: "external-journal")
        func scope(_ volumes: [VolumeEventScope.Volume]) -> VolumeEventScope {
            VolumeEventScope(root: "/", storage: store.directory.path, exclusions: [store.directory.path],
                             volumes: volumes, rescanPaths: [])
        }
        let before = scope([data])
        // fseventsd destroyed the Data journal: same mount, new journal UUID. Its firmlinks
        // would all be re-read through the synchronous refresh path; require a full
        // (reference + preserved-subtree) reconciliation instead.
        let afterReset = scope([replacing(data, journal: "journal-after-reset")])
        XCTAssertNil(before.repairPaths(to: afterReset, aliases: aliases))
        // An unrelated external volume still gets a cheap, scoped repair.
        let withExternal = scope([data, external])
        XCTAssertEqual(before.repairPaths(to: withExternal, aliases: aliases), ["/Volumes/External"])
    }

    func testMountTransitionFallsBackForRootChangesAndInvalidHistory() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let primary = try XCTUnwrap(original.volumes.first { $0.binding != nil })
        let old = replacing(original, volumes: [primary])
        let saved = VolumeEventCheckpoint(scope: old, cursors: [primary.key: 10])
        let changedRoot = replacing(old, volumes: [replacing(primary, journal: "replaced-root-journal")])
        XCTAssertNil(old.repairPaths(to: changedRoot))
        XCTAssertNil(old.repairPaths(to: replacing(old, exclusions: old.exclusions + ["/new-exclusion"])))
        let external = replacing(primary, mount: root.path + "/external", device: primary.device + 1,
                                 uuid: "fixture-external", journal: "fixture-journal")
        let next = replacing(old, volumes: [primary, external])
        for invalid: UInt64 in [0, .max, 400] {
            XCTAssertNil(saved.transitioning(to: next, boundaries: [primary.key: 100, external.key: invalid],
                ceilings: [primary.key: 300, external.key: 300]))
        }
        XCTAssertNil(VolumeEventCheckpoint(scope: old, cursors: [:]).transitioning(to: next,
            boundaries: [primary.key: 100, external.key: 200], ceilings: [primary.key: 300, external.key: 300]))
    }

    private func mappedSeed(checkpoint: VolumeEventCheckpoint) throws -> PagedFileIndexSnapshot {
        do { _ = try seed(IndexWriter(directory: store.directory), checkpoint: checkpoint) }
        // Let the production restore/migration path bind mapped publication
        // coordinates, rather than fabricating them from the legacy seed pages.
        let resident = try start(); defer { resident.stop() }
        XCTAssertEqual(resident.status().fullScans, 0)
        let snapshot = try resident.view().0
        XCTAssertEqual(snapshot.manifest.formatVersion, 4)
        return snapshot
    }

    func testStorageRelocationAcceptsOnlyTheStorageExclusionAndKeepsCursors() throws {
        try put("keep.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let cursors = Dictionary(uniqueKeysWithValues: scope.volumes.compactMap { $0.binding == nil ? nil : ($0.key, UInt64(10)) })
        let writer = try IndexWriter(directory: store.directory)
        let snapshot = try seed(writer, checkpoint: VolumeEventCheckpoint(scope: scope, cursors: cursors))
        let state = try XCTUnwrap(writer.recoveryHeader())
        let newPath = base.appendingPathComponent("new-index").path
        let moved = VolumeEventScope(root: scope.root, storage: newPath,
            exclusions: (scope.exclusions.filter { $0 != scope.storage } + [newPath]).sorted(),
            volumes: scope.volumes, rescanPaths: scope.rescanPaths)
        let plan = try VolumeStorageRelocation(saved: state, binding: state.binding, current: moved,
            manifest: snapshot.manifest, limit: 1000, currentEventIDs: cursors)
        XCTAssertEqual(plan.previousStorage, scope.storage)
        XCTAssertEqual(plan.checkpoint.scope, moved)
        XCTAssertEqual(plan.checkpoint.cursors, cursors)
        var changed = scope.volumes
        changed[0] = replacing(changed[0], journal: "changed-journal")
        for invalid in [scope, replacing(moved, volumes: changed),
                        replacing(moved, exclusions: moved.exclusions + ["/different-policy"]),
                        replacing(moved, rescans: [root.path])] {
            XCTAssertThrowsError(try VolumeStorageRelocation(saved: state, binding: state.binding, current: invalid,
                manifest: snapshot.manifest, limit: 1000, currentEventIDs: cursors))
        }
        for ids in [[:], cursors.mapValues { _ in UInt64(0) }, cursors.mapValues { _ in UInt64.max }] {
            XCTAssertThrowsError(try VolumeStorageRelocation(saved: state, binding: state.binding, current: moved,
                manifest: snapshot.manifest, limit: 1000, currentEventIDs: ids))
        }
        XCTAssertThrowsError(try VolumeStorageRelocation(saved: state, binding: state.binding, current: moved,
            manifest: snapshot.manifest, limit: 0, currentEventIDs: cursors))
    }

    func testMovedVolumeStoreRepairsBothLocationsAndPreservesIdentityWithoutFullScan() throws {
        store = PersistentIndexStore(directory: root.appendingPathComponent("OldIndex"))
        try put("keep.txt"); try put("NewIndex/stale.txt")
        let checkpoint = try establishedRootCheckpoint()
        let before: PagedFileIndexSnapshot
        do { before = try mappedSeed(checkpoint: checkpoint) }
        let keep = try XCTUnwrap(before.identities?.identity(at: root.path + "/keep.txt"))
        let original = store.directory
        let destination = root.appendingPathComponent("NewIndex")
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: original, to: destination)
        try put("OldIndex/reused.txt"); try put("offline.txt")
        store = PersistentIndexStore(directory: destination)
        let resumed = try start()
        XCTAssertEqual(resumed.status().fullScans, 0, "\(resumed.status())")
        XCTAssertEqual(resumed.status().resumedFromHistory, true)
        XCTAssertEqual(resumed.status().storageRelocationFrom, original.path)
        XCTAssertNotNil(resumed.status().storageRelocationInspectedEntries)
        let after = try resumed.view().0
        XCTAssertEqual(after.path(for: keep), root.path + "/keep.txt")
        XCTAssertEqual(try after.query(SearchRequest(literal: "reused.txt")).totalCount, 1)
        XCTAssertEqual(try after.query(SearchRequest(literal: "offline.txt")).totalCount, 1)
        XCTAssertEqual(try after.query(SearchRequest(literal: "stale.txt")).totalCount, 0)
        XCTAssertFalse(after.manifest.coverage.excludedPaths.contains(original.path))
        XCTAssertTrue(after.manifest.coverage.excludedPaths.contains(destination.path))
        let actual = IncrementalTree(ScannedIndex(snapshot: try after.materialized()), storage: destination.path).entries
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: destination.path, limit: 1000,
            strict: true, token: SnapshotToken())
        XCTAssertEqual(actual, IncrementalTree(scan, storage: destination.path).entries)
        resumed.stop()
        let reopened = try start(); defer { reopened.stop() }
        XCTAssertEqual(reopened.status().fullScans, 0)
        XCTAssertNil(reopened.status().storageRelocationFrom, "the relocation checkpoint must already be durable")
        XCTAssertEqual(try reopened.view().0.path(for: keep), root.path + "/keep.txt")
    }

    func testMovedOutsideRootStoreOnlyUpdatesCheckpointWithoutRewritingRows() throws {
        try put("keep.txt")
        let checkpoint = try establishedRootCheckpoint()
        let before: PagedFileIndexSnapshot
        do { before = try mappedSeed(checkpoint: checkpoint) }
        let original = store.directory, destination = base.appendingPathComponent("new-index")
        try FileManager.default.moveItem(at: original, to: destination)
        store = PersistentIndexStore(directory: destination)
        let resumed = try start(); defer { resumed.stop() }
        XCTAssertEqual(resumed.status().fullScans, 0)
        XCTAssertEqual(resumed.status().resumedFromHistory, true)
        XCTAssertEqual(resumed.status().storageRelocationInspectedEntries, 0)
        XCTAssertEqual(resumed.status().manifest?.token, before.manifest.token)
        let view = try resumed.view().0
        XCTAssertEqual(view.identities?.session, before.identities?.session)
        XCTAssertEqual(view.manifest.entryCount, 1)
    }

    func testMovedLegacyVolumeStoreAlsoResumesBeforeMappedMigration() throws {
        try put("keep.txt")
        let checkpoint = try establishedRootCheckpoint()
        let before: PagedFileIndexSnapshot
        do { before = try seed(IndexWriter(directory: store.directory), checkpoint: checkpoint) }
        let destination = base.appendingPathComponent("new-index")
        try FileManager.default.moveItem(at: store.directory, to: destination)
        store = PersistentIndexStore(directory: destination)
        let resumed = try start(); defer { resumed.stop() }
        XCTAssertEqual(resumed.status().fullScans, 0)
        XCTAssertEqual(resumed.status().resumedFromHistory, true)
        XCTAssertEqual(try resumed.view().0.identities?.session, before.identities?.session)
        XCTAssertEqual(resumed.status().manifest?.formatVersion, 4)
    }

    func testVolumeCursorsAreIndependentAndRejectChangedIdentityOrMissingHistory() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let first = try XCTUnwrap(original.volumes.first(where: { $0.binding != nil }))
        let second = replacing(first, mount: "/Volumes/other", device: first.device + 1,
                               uuid: "other-volume", journal: "other-journal")
        let scope = replacing(original, volumes: [first, second])
        let checkpoint = VolumeEventCheckpoint(scope: scope, cursors: [first.key: 9_000, second.key: 17])
        let latest: [String: UInt64] = [first.key: 9_001, second.key: 18]
        XCTAssertTrue(checkpoint.canResume(in: scope, currentEventIDs: latest))
        XCTAssertFalse(VolumeEventCheckpoint(scope: scope, cursors: [first.key: 9_000, second.key: 9_000])
            .canResume(in: scope, currentEventIDs: latest), "a host-wide max must never advance the other volume")
        for changed in [replacing(second, mount: "/Volumes/renamed"), replacing(second, device: second.device + 1),
                        replacing(second, uuid: "reformatted"), replacing(second, journal: "purged")] {
            XCTAssertFalse(checkpoint.canResume(in: replacing(scope, volumes: [first, changed]), currentEventIDs: latest))
        }
        XCTAssertFalse(checkpoint.canResume(in: replacing(scope, volumes: [first]), currentEventIDs: latest))
        XCTAssertFalse(checkpoint.canResume(in: replacing(scope, exclusions: scope.exclusions + ["/new-policy"]), currentEventIDs: latest))
        XCTAssertFalse(checkpoint.canResume(in: scope, currentEventIDs: [first.key: 9_001]))
        for invalid: UInt64 in [0, .max, 19] {
            XCTAssertFalse(VolumeEventCheckpoint(scope: scope, cursors: [first.key: 9_000, second.key: invalid])
                .canResume(in: scope, currentEventIDs: latest))
        }
        let withoutHistory = replacing(scope, rescans: [scope.root])
        XCTAssertFalse(VolumeEventCheckpoint(scope: withoutHistory, cursors: checkpoint.cursors)
            .canResume(in: withoutHistory, currentEventIDs: latest))
    }

    func testDurableVolumeCheckpointDoesNotExpireWithBootOrWallClockAndKeepsNamespaceSeparate() throws {
        try put("file.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let cursors = Dictionary(uniqueKeysWithValues: scope.volumes.compactMap { $0.binding == nil ? nil : ($0.key, UInt64(10)) })
        let writer = try IndexWriter(directory: store.directory)
        let snapshot = try seed(writer, checkpoint: VolumeEventCheckpoint(scope: scope, cursors: cursors))
        let saved = try XCTUnwrap(writer.recoveryHeader())
        XCTAssertTrue(saved.canResumeVolumes(binding: saved.binding, scope: scope, manifest: snapshot.manifest,
                                             limit: 1000, currentEventIDs: cursors))
        XCTAssertFalse(saved.canResume(binding: saved.binding, manifest: snapshot.manifest, limit: 1000, interval: .greatestFiniteMagnitude))
        XCTAssertFalse(saved.canResumeHost(binding: saved.binding, scope: try HostEventScope.capture(root: root.path, storage: writer.storage),
            manifest: snapshot.manifest, limit: 1000, interval: .greatestFiniteMagnitude, currentEventID: .max - 1))
        XCTAssertFalse(saved.canResumeVolumes(binding: saved.binding, scope: scope, manifest: snapshot.manifest,
                                              limit: 0, currentEventIDs: cursors))
        var legacy = saved; legacy.volumeCheckpoint = nil
        XCTAssertNil(try JSONDecoder().decode(RecoveryState.self, from: JSONEncoder().encode(legacy)).volumeCheckpoint)
        XCTAssertFalse(legacy.canResumeVolumes(binding: saved.binding, scope: scope, manifest: snapshot.manifest,
                                               limit: 1000, currentEventIDs: cursors))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json["volumeCheckpoint"] = nil
        let old = try JSONDecoder().decode(RecoveryState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.volumeCheckpoint, "pre-volume checkpoints must remain readable")
    }

    func testSavedLiveCursorCanExceedConservativeTimeBoundaryWithoutAdvancingOtherVolumes() throws {
        let original = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let first = try XCTUnwrap(original.volumes.first { $0.binding != nil })
        let second = replacing(first, mount: "/Volumes/other", device: first.device + 1,
                               uuid: "other-volume", journal: "other-journal")
        let scope = replacing(original, volumes: [first, second])
        let conservative: [String: UInt64] = [first.key: 50, second.key: 10]
        let checkpoint = VolumeEventCheckpoint(scope: scope, cursors: [first.key: 90, second.key: 15])
        XCTAssertFalse(checkpoint.canResume(in: scope, currentEventIDs: conservative))
        let ceilings = VolumeEventScope.cursorCeilings(conservative: conservative, hostHighWater: 100)
        XCTAssertTrue(checkpoint.canResume(in: scope, currentEventIDs: ceilings))
        XCTAssertEqual(checkpoint.cursors, [first.key: 90, second.key: 15], "the host sanity ceiling must not advance either cursor")
        XCTAssertFalse(VolumeEventCheckpoint(scope: scope, cursors: [first.key: 101, second.key: 15])
            .canResume(in: scope, currentEventIDs: ceilings))
    }

    func testVolumeCheckpointAtomicRollbackAndCompaction() throws {
        try put("folder/file.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let checkpoint = VolumeEventCheckpoint(scope: scope, cursors: scope.boundaries())
        var writer: IndexWriter? = try IndexWriter(directory: store.directory)
        _ = try seed(writer!, checkpoint: checkpoint)
        let saved = try XCTUnwrap(writer!.recoveryHeader())
        var changed = saved
        for key in checkpoint.cursors.keys { changed.volumeCheckpoint!.cursors[key]! += 1 }
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer!.savePosition(changed) { if $0 == .beforeCommit { throw Failure.injected } })
        XCTAssertEqual(try writer!.recoveryHeader()?.volumeCheckpoint, checkpoint)
        try writer!.savePosition(changed)
        var loaded = try store.loadTree()
        XCTAssertThrowsError(try writer!.restoreIdentities(state: saved, tree: &loaded.tree),
                             "identity restore must pin the same per-volume checkpoint as its header")
        try writer!.savePosition(saved)
        writer = nil
        _ = try store.compact()
        writer = try IndexWriter(directory: store.directory)
        XCTAssertEqual(try writer!.recoveryHeader()?.volumeCheckpoint, checkpoint)
        XCTAssertEqual(try writer!.recoveryHeader()?.session, saved.session)
    }

    func testNoHistoryDataRepairIncludesLogicalFirmlinksAndMappedEventPaths() throws {
        let aliases = [(physical: "/System/Volumes/Data/Users", logical: "/Users"),
                       (physical: "/System/Volumes/Data/private", logical: "/private")]
        XCTAssertEqual(VolumeEventScope.repairPaths(mount: "/System/Volumes/Data", root: "/", aliases: aliases),
                       ["/System/Volumes/Data", "/Users", "/private"])
        XCTAssertEqual(VolumeEventScope.repairPaths(mount: "/System/Volumes/Data/Users/test/External", root: "/", aliases: aliases),
                       ["/Users/test/External"])
        let b = try RootBinding.capture(root.path)
        let data = RootBinding(root: "/System/Volumes/Data", device: b.device, volumeUUID: b.volumeUUID,
            journalUUID: b.journalUUID, mount: "/System/Volumes/Data", relativeRoot: "", object: b.object)
        for raw in ["Users/test/中文.txt", "/Users/test/中文.txt", "/System/Volumes/Data/Users/test/中文.txt"] {
            XCTAssertEqual(data.logicalPath(raw).map { WholeDiskLayout.logicalPath($0, aliases: aliases) }, "/Users/test/中文.txt")
        }
        let path = "/private/file.txt", flags = UInt32(kFSEventStreamEventFlagKernelDropped)
        XCTAssertTrue(FileEvent(path: path, flags: flags, id: 3, volumeKey: "volume").requiresFullScan)
    }

    func testNoHistoryLiveGuardRetainsAncestorAndChildScopesWithoutPrefixOrSiblingLeaks() {
        let scope = VolumeEventScope(root: "/", storage: "/index", exclusions: [], volumes: [],
            rescanPaths: ["/Volumes/资料", "/Volumes/只读盘", "/System/Volumes/Preboot"])
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        func paths(_ path: String, flags: UInt32 = 0) -> [String] {
            scope.liveGuardEvents([FileEvent(path: path, flags: flags, id: 123)], aliases: []).map(\.path)
        }
        XCTAssertEqual(paths("/Volumes/资料/文件.txt"), ["/Volumes/资料/文件.txt"])
        XCTAssertEqual(paths("/Volumes/资料"), ["/Volumes/资料"])
        XCTAssertEqual(paths("/Volumes", flags: mustScan), ["/Volumes/只读盘", "/Volumes/资料"])
        XCTAssertEqual(Set(paths("/", flags: mustScan)), Set(scope.rescanPaths))
        XCTAssertEqual(paths("/System", flags: mustScan), ["/System/Volumes/Preboot"])
        for sibling in ["/Volumes/资料库", "/Volumes/资料.txt", "/Volumes/资料库/file", "/Volumes/other", "/VolumesX/资料"] {
            XCTAssertTrue(paths(sibling, flags: mustScan).isEmpty, sibling)
        }
        let forwarded = scope.liveGuardEvents([FileEvent(path: "/Volumes", flags: mustScan, id: 123)], aliases: [])
        XCTAssertTrue(forwarded.allSatisfy { $0.flags == mustScan && $0.id == 123 && $0.volumeKey == nil })
        XCTAssertTrue(scope.liveGuardEvents([FileEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone))]).isEmpty)
        for flag in [kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
                     kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount] {
            let controls = scope.liveGuardEvents([FileEvent(path: "/outside", flags: UInt32(flag), id: 0)], aliases: [])
            XCTAssertEqual(controls.count, 1)
            XCTAssertTrue(controls[0].requiresFullScan)
            XCTAssertEqual(controls[0].path, "/outside")
        }
    }

    func testNoHistoryDataLiveGuardExpandsPhysicalAncestorsIntoLogicalRepairScopes() {
        let aliases = [(physical: "/System/Volumes/Data/Users", logical: "/Users"),
                       (physical: "/System/Volumes/Data/Library", logical: "/Library")]
        let scope = VolumeEventScope(root: "/", storage: "/index", exclusions: aliases.map(\.physical), volumes: [],
            rescanPaths: ["/System/Volumes/Data", "/Users", "/Library"])
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        for ancestor in ["/System/Volumes/Data", "/System/Volumes", "/System", "/"] {
            let events = scope.liveGuardEvents([FileEvent(path: ancestor, flags: mustScan)], aliases: aliases)
            XCTAssertEqual(Set(events.map(\.path)), Set(scope.rescanPaths), ancestor)
            XCTAssertTrue(events.allSatisfy { !$0.requiresFullScan && $0.volumeKey == nil })
        }
        XCTAssertEqual(scope.liveGuardEvents([FileEvent(path: "/System/Volumes/Data/Users/中文/a.txt", flags: 0)], aliases: aliases)
            .map(\.path), ["/Users/中文/a.txt"])
        XCTAssertTrue(scope.liveGuardEvents([FileEvent(path: "/System/Volumes/DataElsewhere", flags: mustScan)], aliases: aliases).isEmpty)
    }

    func testWholeDiskScopeSeparatesMountedHistoriesAndNoJournalRepairScopes() throws {
        let scope = try VolumeEventScope.capture(root: "/", storage: store.directory.path)
        let rootBinding = try RootBinding.capture("/")
        XCTAssertTrue(scope.volumes.contains { $0.binding == rootBinding })
        XCTAssertEqual(Set(scope.volumes.map(\.key)).count, scope.volumes.count)
        XCTAssertFalse(scope.volumes.contains { $0.mount == "/dev" })
        for volume in scope.volumes where volume.binding == nil {
            let repairs = VolumeEventScope.repairPaths(mount: volume.mount, root: "/")
                .filter { path in !scope.exclusions.contains { inside(path, $0) } }
            XCTAssertTrue(Set(repairs).isSubset(of: Set(scope.rescanPaths)))
        }
        XCTAssertTrue(scope.isCurrent())
    }

    func testRealPerVolumeHistoryReplaysOfflineChangesWithTaggedNamespace() throws {
        try put("folder/keep.txt"); try put("remove.txt")
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let first = try VolumeFileEvents(scope: scope) { _ in }
        try first.prepareInitialBoundary()
        let checkpoint = first.startCheckpoint
        first.stop()
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("remove.txt"))
        try put("new/中文.txt", "offline")
        let lock = NSLock()
        var received: [FileEvent] = []
        let second = try VolumeFileEvents(scope: try VolumeEventScope.capture(root: root.path, storage: store.directory.path), since: checkpoint) { events in
            lock.lock(); received.append(contentsOf: events); lock.unlock()
        }
        defer { second.stop() }
        XCTAssertTrue(second.waitForHistory(seconds: 10))
        // HistoryDone ends durable replay, but changes made immediately before
        // stream creation can still be in the kernel/daemon's live-delivery path.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            lock.lock()
            let paths = received.filter { !$0.historyDone }.map(\.path)
            lock.unlock()
            if ["folder", "renamed", "remove.txt", "new"].allSatisfy({ name in paths.contains { inside(root.path + "/" + name, $0) } }) { break }
            Thread.sleep(forTimeInterval: 0.03)
        }
        lock.lock(); let events = received; lock.unlock()
        XCTAssertTrue(events.contains { $0.historyDone && $0.volumeKey != nil })
        XCTAssertTrue(events.filter { !$0.requiresFullScan && !$0.historyDone }.allSatisfy { $0.volumeKey != nil })
        let changed = events.filter { !$0.historyDone }.map(\.path)
        for name in ["folder", "renamed", "remove.txt", "new"] {
            XCTAssertTrue(changed.contains { inside(root.path + "/" + name, $0) }, "missing historical scope for \(name): \(changed)")
        }
    }

    func testResidentResumesOldVolumeCheckpointAndPreservesOfflineMoveIdentity() throws {
        try put("folder/keep.txt"); try put("remove.txt"); try put("stable.txt")
        let established = try establishedRootCheckpoint()
        let first = try start()
        let before = try first.view().0
        let child = try XCTUnwrap(before.identities?.identity(at: root.path + "/folder/keep.txt"))
        let stable = try XCTUnwrap(before.identities?.identity(at: root.path + "/stable.txt"))
        XCTAssertEqual(first.status().fullScans, 1)
        XCTAssertFalse(try XCTUnwrap(first.status().durableVolumeCursors).isEmpty)
        XCTAssertEqual(first.status().durableEventID, 0)
        first.stop()
        do {
            let writer = try IndexWriter(directory: store.directory)
            let saved = try XCTUnwrap(writer.recoveryHeader())
            XCTAssertEqual(saved.volumeCheckpoint?.scope, established.scope)
            let old = RecoveryState(token: saved.token, session: saved.session, nextID: saved.nextID,
                binding: saved.binding, eventID: 0, lastFullScan: Date(timeIntervalSince1970: 946684800),
                volumeCheckpoint: established)
            try writer.savePosition(old)
        }
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("remove.txt"))
        try put("new/中文🗂.txt", "offline")
        let second = try start(); defer { second.stop() }
        try waitFor(second) {
            let view = try second.view().0
            let added = try view.query(SearchRequest(literal: "中文")).totalCount
            let removed = try view.query(SearchRequest(literal: "remove.txt")).totalCount
            return view.path(for: child) == self.root.path + "/renamed/keep.txt" && added == 1 && removed == 0
        }
        XCTAssertEqual(second.status().fullScans, 0, "\(second.status())")
        XCTAssertEqual(second.status().resumedFromHistory, true)
        XCTAssertTrue(second.status().recovery.contains("independent per-volume"))
        XCTAssertEqual(try second.view().0.path(for: stable), root.path + "/stable.txt")
        XCTAssertNil(second.status().lastError)
        let expected = try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 1000,
                                                  strict: true, token: SnapshotToken())
        XCTAssertEqual(IncrementalTree(ScannedIndex(snapshot: try second.snapshot()), storage: store.directory.path).entries,
                       IncrementalTree(expected, storage: store.directory.path).entries)
        // The old wall-clock deadline used to trigger another whole scan one
        // second after a successful reopen, hiding the benefit of replay.
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertEqual(second.status().fullScans, 0)
    }

    func testResidentHostGuardNeverAdvancesVolumeCursorAndDroppedHistoryRepairs() throws {
        try put("file.txt")
        let established = try establishedRootCheckpoint()
        let first = try start(); first.stop()
        do {
            let writer = try IndexWriter(directory: store.directory)
            var saved = try XCTUnwrap(writer.recoveryHeader())
            XCTAssertEqual(saved.volumeCheckpoint?.scope, established.scope)
            saved.volumeCheckpoint = established
            try writer.savePosition(saved)
        }
        let eventLock = NSLock(); var replayed: [FileEvent] = []
        let resumed = try start(events: { batch in eventLock.lock(); replayed.append(contentsOf: batch); eventLock.unlock() })
        defer { resumed.stop() }
        eventLock.lock(); let trace = replayed.map { "\($0.path): flags=\($0.flags), id=\($0.id), volume=\($0.volumeKey ?? "host")" }; eventLock.unlock()
        XCTAssertEqual(resumed.status().fullScans, 0, "\(resumed.status()); events=\(trace)")
        let batch = resumed.status().incrementalBatches
        resumed.receive([FileEvent(path: root.path + "/file.txt", flags: 0, id: UInt64.max - 2)])
        try waitFor(resumed) { resumed.status().incrementalBatches > batch }
        XCTAssertTrue(try XCTUnwrap(resumed.status().durableVolumeCursors).values.allSatisfy { $0 < UInt64.max - 2 })
        XCTAssertEqual(resumed.status().durableEventID, 0)
        resumed.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))])
        try waitFor(resumed) { resumed.status().fullScans == 1 }
        resumed.receive([FileEvent(path: root.path, flags: 0)])
        try waitFor(resumed) { resumed.status().fullScans == 2 }
        XCTAssertNil(resumed.status().lastError)
    }

    func testHistoryDoneIsOnlyABarrierAndRealEventsAdvanceTheDurableVolumeCursor() throws {
        try put("folder/file.txt", "before")
        let established = try establishedRootCheckpoint()
        do {
            let writer = try IndexWriter(directory: store.directory)
            _ = try seed(writer, checkpoint: established)
        }
        let resident = try start()
        defer { resident.stop() }
        XCTAssertEqual(resident.status().fullScans, 0)
        let before = try XCTUnwrap(resident.status().durableVolumeCursors)
        let key = try XCTUnwrap(before.keys.first)
        let token = try XCTUnwrap(resident.status().manifest?.token)
        let sentinelID = UInt64.max - 2
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagHistoryDone),
                                   id: sentinelID, volumeKey: key)])
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(resident.status().durableVolumeCursors, before)
        XCTAssertEqual(resident.status().manifest?.token, token)
        // A subsequent real callback and transaction must not accidentally persist
        // the large sentinel that preceded it in the inbox.
        try put("folder/file.txt", "after: a real filesystem change")
        try waitFor(resident) {
            let status = resident.status()
            return status.manifest?.token != token && (status.durableVolumeCursors?[key] ?? 0) > before[key]!
        }
        let applied = try XCTUnwrap(resident.status().durableVolumeCursors?[key])
        XCTAssertLessThan(applied, sentinelID)
        XCTAssertEqual(resident.status().fullScans, 0)
        XCTAssertNil(resident.status().lastError)
        resident.stop()
        let writer = try IndexWriter(directory: store.directory)
        XCTAssertEqual(try writer.recoveryHeader()?.volumeCheckpoint?.cursors[key], applied)
        XCTAssertNotEqual(try writer.recoveryHeader()?.token, token)
    }

    func testResidentExplicitRepairAndChangedVolumeCheckpointStillReconcile() throws {
        try put("file.txt")
        let first = try start(); first.stop()
        let forced = try start(force: true)
        XCTAssertEqual(forced.status().fullScans, 1)
        XCTAssertTrue(forced.status().recovery.contains("explicitly requested"))
        forced.stop()
        do {
            let writer = try IndexWriter(directory: store.directory)
            var state = try XCTUnwrap(writer.recoveryHeader())
            let checkpoint = try XCTUnwrap(state.volumeCheckpoint)
            let changed = checkpoint.scope.volumes.map { replacing($0, journal: "different-journal") }
            state.volumeCheckpoint = VolumeEventCheckpoint(scope: replacing(checkpoint.scope, volumes: changed), cursors: checkpoint.cursors)
            try writer.savePosition(state)
        }
        let repaired = try start(); defer { repaired.stop() }
        XCTAssertEqual(repaired.status().fullScans, 1)
        XCTAssertNotEqual(repaired.status().resumedFromHistory, true)
        XCTAssertTrue(repaired.status().recovery.contains("volume/journal/device/configuration changed"))
        XCTAssertNil(repaired.status().lastError)
    }
    func testSameInventoryRemountRepairKeepsExistingJournalCursors() throws {
        let scope = try VolumeEventScope.capture(root: root.path, storage: store.directory.path)
        let cursors = Dictionary(uniqueKeysWithValues: scope.volumes.compactMap { $0.binding == nil ? nil : ($0.key, UInt64(10)) })
        let saved = VolumeEventCheckpoint(scope: scope, cursors: cursors)
        let boundaries = cursors.mapValues { _ in UInt64(100) }, ceilings = cursors.mapValues { _ in UInt64(200) }
        let mount = root.path + "/readonly-image"
        let plan = try XCTUnwrap(saved.transitioning(to: scope, boundaries: boundaries, additionalRepairs: [mount], ceilings: ceilings))
        XCTAssertEqual(plan.paths, [mount]); XCTAssertEqual(plan.checkpoint.cursors, cursors)
        XCTAssertNil(saved.transitioning(to: scope, boundaries: boundaries, additionalRepairs: [root.path], ceilings: ceilings))
        XCTAssertNil(saved.transitioning(to: scope, boundaries: boundaries, additionalRepairs: ["/outside"], ceilings: ceilings))
    }

}
