import XCTest
import Foundation
import Darwin
import CoreServices
@testable import FileIndex

final class ReadOnlyVolumePolicyTests: XCTestCase {
    private typealias Policy = ReadOnlyVolumePolicy
    private let image = "/fixture/image"
    private var object: ObjectObservation { ObjectObservation(device: 7, inode: 100, birthSeconds: 1, birthNanoseconds: 0, generation: 0, type: UInt32(S_IFDIR)) }
    private var access: [Policy.Access] { [Policy.Access(object: object, mode: UInt32(S_IFDIR | 0o755), owner: 501, group: 20)] }
    private func mount(path: String = "/fixture/image", source: String = "/dev/disk-static", fsid: Int32 = 7,
                       flags: UInt32 = UInt32(MNT_LOCAL | MNT_RDONLY), files: UInt64 = 1000) -> Policy.Mount {
        Policy.Mount(path: path, source: source, filesystem: "apfs", fsid0: fsid, fsid1: 1, flags: flags, files: files, blocks: 2000)
    }
    private func volume(filesystem: String = "apfs", flags: UInt32 = UInt32(MNT_LOCAL | MNT_RDONLY)) -> VolumeEventScope.Volume {
        .init(mount: image, filesystem: filesystem, device: 7, flags: flags, volumeUUID: "static-uuid", journalUUID: nil, object: object, binding: nil)
    }
    private func scope() -> VolumeEventScope { .init(root: "/fixture", storage: "/index", exclusions: ["/index"], volumes: [volume()], rescanPaths: [image]) }
    private final class State {
        var mounts: [Policy.Mount]
        var access: [Policy.Access]
        var uuids: [String: String] = [:]
        init(_ mounts: [Policy.Mount], _ access: [Policy.Access]) { self.mounts = mounts; self.access = access }
    }
    private func policy(_ state: State) -> Policy {
        Policy(scope: scope(), mounts: { state.mounts }, access: { _ in state.access }, uuid: { state.uuids[$0] })
    }
    func testCoverageProofIsRequiredAndNeverSurvivesAReopen() {
        let state = State([mount()], access), first = policy(State([mount()], access))
        XCTAssertTrue(first.suppressedScopes().isEmpty)
        first.authorize(proven: [image], uncertain: [])
        XCTAssertEqual(first.suppressedScopes(), [image])
        XCTAssertTrue(policy(state).suppressedScopes().isEmpty)
        first.authorize(proven: [], uncertain: [image])
        XCTAssertTrue(first.suppressedScopes().isEmpty)
    }
    func testWritableAliasesAndNestedMountsPreventStaticClassification() {
        let base = mount()
        for extra in [mount(path: "/other", source: base.source, fsid: 20, flags: UInt32(MNT_LOCAL)),
                      mount(path: image + "/nested", source: "/dev/nested", fsid: 21)] {
            XCTAssertFalse(Policy.eligible(volume(), root: "/fixture", mounts: [base, extra], writableUUIDs: []))
        }
        XCTAssertFalse(Policy.eligible(volume(), root: "/fixture", mounts: [base], writableUUIDs: ["static-uuid"]))
        XCTAssertFalse(Policy.eligible(volume(), root: image, mounts: [base], writableUUIDs: []))
        XCTAssertFalse(Policy.eligible(volume(filesystem: "smbfs"), root: "/fixture", mounts: [base], writableUUIDs: []))
        XCTAssertFalse(Policy.eligible(volume(flags: UInt32(MNT_RDONLY)), root: "/fixture", mounts: [base], writableUUIDs: []))
    }
    func testRemountCountsAndAccessChangesPermanentlyInvalidateTheConnectionProof() {
        for replacement in [mount(fsid: 8), mount(files: 1001), mount(flags: UInt32(MNT_LOCAL))] {
            let state = State([mount()], access), original = state.mounts
            let p = policy(state); p.authorize(proven: [image], uncertain: [])
            state.mounts = [replacement]
            XCTAssertTrue(p.suppressedScopes().isEmpty); XCTAssertEqual(p.repairPaths(), [image])
            state.mounts = original
            XCTAssertTrue(p.suppressedScopes().isEmpty, "signature returning to its old value cannot erase a mount gap")
        }
        let state = State([mount()], access), p = policy(state)
        p.authorize(proven: [image], uncertain: [])
        state.access = [Policy.Access(object: object, mode: UInt32(S_IFDIR | 0o700), owner: 501, group: 20)]
        XCTAssertEqual(p.repairPaths(), [image])
    }
    func testAncestorNotificationsAreSuppressedButControlAndDirectEventsAreNot() {
        let p = policy(State([mount()], access)); p.authorize(proven: [image], uncertain: [])
        let ancestor = FileEvent(path: "/fixture", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        p.observe([ancestor])
        XCTAssertTrue(scope().liveGuardEvents([ancestor], suppressing: p.suppressedScopes()).isEmpty)
        let dropped = FileEvent(path: "/fixture", flags: UInt32(kFSEventStreamEventFlagKernelDropped))
        XCTAssertEqual(scope().liveGuardEvents([dropped], suppressing: [image]).count, 1)
        for event in [FileEvent(path: image, flags: UInt32(kFSEventStreamEventFlagUnmount)),
                      FileEvent(path: image + "/changed", flags: UInt32(kFSEventStreamEventFlagItemModified)), dropped] {
            let fresh = policy(State([mount()], access)); fresh.authorize(proven: [image], uncertain: [])
            fresh.observe([event]); XCTAssertEqual(fresh.repairPaths(), [image])
        }
    }
    func testUnrelatedMountPreservesProofAndNewWritableAliasRevokesIt() {
        let state = State([mount()], access), p = policy(state); p.authorize(proven: [image], uncertain: [])
        let extra = mount(path: "/unrelated", source: "/dev/unrelated", fsid: 90, flags: UInt32(MNT_LOCAL))
        state.mounts.append(extra); state.uuids[extra.path] = "different-volume"
        p.observe([FileEvent(path: extra.path, flags: UInt32(kFSEventStreamEventFlagMount))])
        XCTAssertEqual(p.suppressedScopes(), [image])
        state.uuids[extra.path] = "static-uuid"
        XCTAssertEqual(p.repairPaths(), [image])
    }
    func testHandoffOnlyInheritsExactContinuouslyMountedProvenCoverage() {
        let state = State([mount()], access), old = policy(state); old.authorize(proven: [image], uncertain: [])
        let same = policy(state); same.inherit(from: old); XCTAssertEqual(same.suppressedScopes(), [image])
        state.mounts = [mount(fsid: 8)]
        let remounted = policy(state); remounted.inherit(from: old)
        XCTAssertTrue(remounted.suppressedScopes().isEmpty)
        XCTAssertEqual(old.repairPaths(), [image])
    }
    func testRealInventoryProbeOnlyReadsMountMetadata() throws {
        let mounts = try Policy.mounts(); XCTAssertFalse(mounts.isEmpty)
        let scope = try VolumeEventScope.capture(root: "/", storage: "/private/tmp/af-policy-excluded")
        let p = Policy(scope: scope)
        print("READ_ONLY_RUNTIME candidate_mounts=\(p.candidatePaths.count)")
        XCTAssertTrue(p.suppressedScopes().isEmpty, "real mounts also need a fresh coverage proof")
        for path in p.candidatePaths {
            let volume = try XCTUnwrap(scope.volumes.first { $0.mount == path })
            XCTAssertEqual(volume.flags & UInt32(MNT_LOCAL | MNT_RDONLY), UInt32(MNT_LOCAL | MNT_RDONLY))
            XCTAssertNil(volume.binding)
        }
    }
    func testCtimeChangeInvalidatesAccessProofAndPendingInvalidationConsumesOnce() {
        let state = State([mount()], access), p = policy(state)
        p.authorize(proven: [image], uncertain: [])
        XCTAssertFalse(p.consumePendingInvalidation())
        state.access = [Policy.Access(object: object, mode: UInt32(S_IFDIR | 0o755), owner: 501, group: 20,
                                      ctimeSeconds: 12345, ctimeNanoseconds: 6789)]
        XCTAssertTrue(p.suppressedScopes().isEmpty)
        XCTAssertEqual(p.repairPaths(), [image])
        XCTAssertTrue(p.consumePendingInvalidation())
        XCTAssertFalse(p.consumePendingInvalidation(), "repeated host callbacks must not re-fire wakeups for the same invalidated mount")
    }
}
