import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

final class VolumeDeviceRemappingTests: XCTestCase {
    private func object(_ value: ObjectObservation, device: UInt64) -> ObjectObservation {
        ObjectObservation(device: device, inode: value.inode, birthSeconds: value.birthSeconds,
            birthNanoseconds: value.birthNanoseconds, generation: value.generation, type: value.type)
    }
    private func binding(_ value: RootBinding, devices: [UInt64: UInt64]) -> RootBinding {
        let device = devices[value.object.device] ?? value.object.device
        return RootBinding(root: value.root, device: Int32(bitPattern: UInt32(device)), volumeUUID: value.volumeUUID,
            journalUUID: value.journalUUID, mount: value.mount, relativeRoot: value.relativeRoot,
            object: object(value.object, device: device))
    }
    private func scope(_ value: VolumeEventScope, devices: [UInt64: UInt64]) -> VolumeEventScope {
        VolumeEventScope(root: value.root, storage: value.storage, exclusions: value.exclusions,
            volumes: value.volumes.map { v in
                let device = devices[v.object.device] ?? v.object.device
                return VolumeEventScope.Volume(mount: v.mount, filesystem: v.filesystem,
                    device: Int32(bitPattern: UInt32(device)), flags: v.flags, volumeUUID: v.volumeUUID,
                    journalUUID: v.journalUUID, object: object(v.object, device: device),
                    binding: v.binding.map { binding($0, devices: devices) })
            }, rescanPaths: value.rescanPaths)
    }
    private func fixture() -> (RecoveryState, VolumeEventScope) {
        func volume(_ device: Int32, _ root: String, _ mount: String) -> VolumeEventScope.Volume {
            let object = ObjectObservation(device: UInt64(device), inode: UInt64(device + 100),
                birthSeconds: 1000, birthNanoseconds: 42, generation: 3, type: 0o040000)
            let binding = RootBinding(root: root, device: device, volumeUUID: "volume-\(device)",
                journalUUID: "journal-\(device)", mount: mount, relativeRoot: root == mount ? "" : "fixture", object: object)
            return VolumeEventScope.Volume(mount: mount, filesystem: "apfs", device: device, flags: 0,
                volumeUUID: binding.volumeUUID, journalUUID: binding.journalUUID, object: object, binding: binding)
        }
        let volumes = [volume(7, "/fixture", "/"), volume(9, "/fixture/external", "/fixture/external")]
        let scope = VolumeEventScope(root: "/fixture", storage: "/store", exclusions: ["/store"], volumes: volumes, rescanPaths: [])
        let checkpoint = VolumeEventCheckpoint(scope: scope, cursors: [volumes[0].key: 100, volumes[1].key: 200])
        return (RecoveryState(token: SnapshotToken(), session: UUID(), nextID: 20, binding: volumes[0].binding!,
            eventID: 0, lastFullScan: Date(), volumeCheckpoint: checkpoint), scope)
    }
    func testSwappedDeviceNumbersKeepIndependentCursorsAndRequireDurableRebase() throws {
        let (saved, old) = fixture(), translation: [UInt64: UInt64] = [7: 9, 9: 7]
        let current = scope(old, devices: translation), active = binding(saved.binding, devices: translation)
        let plan = try VolumeDeviceRemapping(saved: saved, currentBinding: active, current: current)
        XCTAssertEqual(plan.translation.devices, translation)
        XCTAssertTrue(plan.translation.changesNumbers)
        XCTAssertEqual(plan.checkpoint.cursors, saved.volumeCheckpoint?.cursors)
        XCTAssertFalse(saved.binding.preservesIdentity(active), "Old raw records cannot be used with new devices")
        XCTAssertFalse(saved.volumeCheckpoint!.canResume(in: current, currentEventIDs: plan.checkpoint.cursors))
        XCTAssertTrue(plan.checkpoint.canResume(in: current, currentEventIDs: plan.checkpoint.cursors))
        XCTAssertThrowsError(try DeviceNumberTranslation([7: 9, 8: 9]))
        XCTAssertThrowsError(try DeviceNumberTranslation([UInt64(UInt32.max) + 1: 9]))
    }
    func testChangedVolumeJournalObjectOrPolicyCannotBeTreatedAsRenumbering() throws {
        let (saved, old) = fixture(), devices: [UInt64: UInt64] = [7: 17, 9: 19]
        let current = scope(old, devices: devices), active = binding(saved.binding, devices: devices)
        func replacing(_ volume: VolumeEventScope.Volume) -> VolumeEventScope {
            VolumeEventScope(root: current.root, storage: current.storage, exclusions: current.exclusions,
                volumes: [current.volumes[0], volume], rescanPaths: current.rescanPaths)
        }
        let v = current.volumes[1]
        for mutation in 0..<5 {
            let changed = VolumeEventScope.Volume(mount: mutation == 0 ? v.mount + "-other" : v.mount,
                filesystem: v.filesystem, device: v.device, flags: mutation == 1 ? 1 : v.flags,
                volumeUUID: mutation == 2 ? "replacement" : v.volumeUUID,
                journalUUID: mutation == 3 ? "new-journal" : v.journalUUID,
                object: mutation == 4 ? ObjectObservation(device: v.object.device, inode: v.object.inode,
                    birthSeconds: v.object.birthSeconds + 1, birthNanoseconds: v.object.birthNanoseconds,
                    generation: v.object.generation, type: v.object.type) : v.object, binding: v.binding)
            XCTAssertThrowsError(try VolumeDeviceRemapping(saved: saved, currentBinding: active, current: replacing(changed)))
        }
        let changed = VolumeEventScope(root: current.root, storage: current.storage,
            exclusions: current.exclusions + ["/fixture/new-exclusion"], volumes: current.volumes, rescanPaths: current.rescanPaths)
        XCTAssertThrowsError(try VolumeDeviceRemapping(saved: saved, currentBinding: active, current: changed))
        var noCursor = saved; noCursor.volumeCheckpoint?.cursors.removeValue(forKey: old.volumes[1].key)
        XCTAssertThrowsError(try VolumeDeviceRemapping(saved: noCursor, currentBinding: active, current: current))
    }
    func testUnknownIndexedDeviceFailsWithoutChangingTheTree() throws {
        var tree = EntryTable(root: "/fixture")
        tree["/fixture/a"] = TreeEntry(kind: 3, metadata: EntryMetadata(device: 55, inode: 1, size: 0,
            modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644))
        XCTAssertThrowsError(try tree.remappingDevices(DeviceNumberTranslation([7: 9])))
        XCTAssertEqual(tree["/fixture/a"]?.metadata.device, 55)
    }
    func testUnjournaledVolumeKeepsRepairScopeAndRequiresUUIDForRenumbering() throws {
        var (saved, old) = fixture()
        let v = old.volumes[1]
        func unjournaled(uuid: String?) -> VolumeEventScope {
            let volume = VolumeEventScope.Volume(mount: v.mount, filesystem: v.filesystem, device: v.device,
                flags: v.flags, volumeUUID: uuid, journalUUID: nil, object: v.object, binding: nil)
            return VolumeEventScope(root: old.root, storage: old.storage, exclusions: old.exclusions,
                volumes: [old.volumes[0], volume], rescanPaths: [v.mount])
        }
        for uuid in [v.volumeUUID, nil] {
            old = unjournaled(uuid: uuid)
            saved.volumeCheckpoint = VolumeEventCheckpoint(scope: old, cursors: [old.volumes[0].key: 100])
            let devices: [UInt64: UInt64] = [7: 17, 9: 19], current = scope(old, devices: devices)
            let active = binding(saved.binding, devices: devices)
            if uuid == nil {
                XCTAssertThrowsError(try VolumeDeviceRemapping(saved: saved, currentBinding: active, current: current))
            } else {
                let plan = try VolumeDeviceRemapping(saved: saved, currentBinding: active, current: current)
                XCTAssertEqual(plan.checkpoint.scope.rescanPaths, [v.mount])
                XCTAssertEqual(plan.checkpoint.cursors, [old.volumes[0].key: 100])
                XCTAssertTrue(plan.checkpoint.canResume(in: current, currentEventIDs: plan.checkpoint.cursors))
            }
        }
    }
    func testResidentRebasesOldDeviceNamespaceBeforeLiveUpdatesAndNextReopen() throws {
        let base = URL(fileURLWithPath: "/private/tmp/em-device-rebase-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), directory = base.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("kept".utf8).write(to: root.appendingPathComponent("kept.txt"))
        var writer: IndexWriter? = try IndexWriter(directory: directory)
        let active = try RootBinding.capture(root.path), current = try VolumeEventScope.capture(root: root.path, storage: writer!.storage)
        // Establish a cursor after fixture mkdir/writes, without flushing or
        // skipping any work after the simulated prior-boot index is published.
        let marker = base.appendingPathComponent("barrier"), lock = NSLock()
        var markerID: UInt64 = 0
        let stream = try FileEvents(binding: RootBinding.capture(base.path), since: 0) { events in
            lock.lock(); defer { lock.unlock() }
            for event in events where event.path == marker.path && !event.historyDone && !event.requiresFullScan {
                markerID = max(markerID, event.id)
            }
        }
        try Data("barrier".utf8).write(to: marker)
        let deadline = Date().addingTimeInterval(5)
        var boundary: UInt64 = 0
        repeat {
            stream.flushPendingEvents(); lock.lock(); boundary = markerID; lock.unlock()
            if boundary == 0 { Thread.sleep(forTimeInterval: 0.01) }
        } while boundary == 0 && Date() < deadline
        stream.stop(); XCTAssertGreaterThan(boundary, 0)
        var devices: [UInt64: UInt64] = [:]
        for (offset, v) in current.volumes.enumerated() { devices[v.object.device] = UInt64(UInt32.max) - UInt64(offset + 100) }
        let oldScope = scope(current, devices: devices), oldBinding = binding(active, devices: devices)
        var cursors = current.boundaries()
        let rootVolume = try XCTUnwrap(current.volumes.first { $0.binding?.root == root.path })
        cursors[rootVolume.key] = max(cursors[rootVolume.key] ?? 0, boundary)
        let checkpoint = VolumeEventCheckpoint(scope: oldScope, cursors: cursors)
        let scan = try CanonicalScan(DirectoryIndexer.scan(root: root.path, excluding: writer!.storage,
            limit: 1000, strict: true, token: writer!.nextToken()))
        var tree = IncrementalTree(scan.scanned, storage: writer!.storage)
        tree.entries = try tree.entries.remappingDevices(DeviceNumberTranslation(devices))
        let pages = try PagedFileIndexSnapshot.build(tree), ids = try EntryIdentities(pages: pages, entries: tree.entries)
        let position = RecoveryPosition(binding: oldBinding, eventID: 0, lastFullScan: Date(), volumeCheckpoint: checkpoint)
        let old = try writer!.commitMapped(pages: pages, identities: ids, root: root.path, coverage: scan.scanned.coverage,
            token: scan.scanned.search.token, startedAt: Date(),
            recovery: position.state(token: scan.scanned.search.token, identities: ids)).mappedSnapshot!
        let identity = try XCTUnwrap(old.identities?.identity(at: root.path + "/kept.txt"))
        writer = nil
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks(); hooks.forceVolumeEvents = true
        hooks.deviceRebasePrepared = { entered.signal(); _ = proceed.wait(timeout: .now() + 10) }
        let resident = try ResidentIndex(store: PersistentIndexStore(directory: directory), root: root.path,
            limit: 1000, strict: false, reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { proceed.signal(); resident.stop() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let projected = try resident.view().0
        XCTAssertEqual(projected.path(for: identity), root.path + "/kept.txt")
        XCTAssertEqual(projected.entry(atPath: root.path + "/kept.txt")?.metadata.device, active.object.device)
        XCTAssertEqual(resident.status().replayingHistory, true)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).status().token, old.manifest.token,
                       "Old namespace is durable until the atomic base/header switch")
        proceed.signal()
        func wait(_ predicate: () throws -> Bool) throws {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if try predicate() { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Device recovery did not converge: \(resident.status())")
        }
        try wait { resident.status().resumedFromHistory == true && resident.status().replayingHistory == false }
        XCTAssertEqual(resident.status().fullScans, 0)
        XCTAssertNotNil(resident.status().recoveryStageMs?["deviceRebase"])
        try Data("after".utf8).write(to: root.appendingPathComponent("new.txt"))
        resident.receive([FileEvent(path: root.path + "/new.txt", flags: 0)])
        try wait { try resident.view().0.count == 2 }
        resident.stop()
        XCTAssertEqual(old.entry(atPath: root.path + "/kept.txt")?.metadata.device, oldBinding.object.device)
        var againHooks = ResidentTestHooks(); againHooks.forceVolumeEvents = true
        let again = try ResidentIndex(store: PersistentIndexStore(directory: directory), root: root.path,
            limit: 1000, strict: false, reconcileSeconds: 300, backgroundStartup: false, hooks: againHooks)
        defer { again.stop() }
        XCTAssertEqual(again.status().fullScans, 0)
        XCTAssertNil(again.status().recoveryStageMs?["deviceRebase"], "Rebase is not repeated on normal reopening")
        XCTAssertEqual(try again.view().0.path(for: identity), root.path + "/kept.txt")
        for row in 0..<(try again.view().0.count) {
            XCTAssertEqual(try again.view().0.metadata(at: row).device, active.object.device)
        }
        XCTAssertNil(again.status().lastError)
    }
}
