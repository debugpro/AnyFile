import Foundation
import Darwin
import CoreServices

/// Connection-local evidence only. Never encoded in a manifest or checkpoint.
/// Reopening still repairs every unjournaled volume before granting this proof.
final class ReadOnlyVolumePolicy {
    struct Mount: Equatable {
        let path: String
        let source: String
        let filesystem: String
        let fsid0: Int32
        let fsid1: Int32
        let flags: UInt32
        let files: UInt64
        let blocks: UInt64
        var writable: Bool { flags & UInt32(MNT_RDONLY) == 0 }
    }
    struct Access: Equatable {
        let object: ObjectObservation
        let mode: UInt32
        let owner: UInt32
        let group: UInt32
        let ctimeSeconds: Int64
        let ctimeNanoseconds: Int64
        init(object: ObjectObservation, mode: UInt32, owner: UInt32, group: UInt32,
             ctimeSeconds: Int64 = 0, ctimeNanoseconds: Int64 = 0) {
            self.object = object; self.mode = mode; self.owner = owner; self.group = group
            self.ctimeSeconds = ctimeSeconds; self.ctimeNanoseconds = ctimeNanoseconds
        }
    }
    struct Evidence: Equatable {
        let mount: Mount
        let access: [Access]
    }
    private let scope: VolumeEventScope
    private let baseline: [String: Evidence]
    private let knownMounts: [Mount]
    private let volumeUUIDs: [String: String]
    private let captureMounts: () throws -> [Mount]
    private let captureAccess: (String) -> [Access]?
    private let captureUUID: (String) throws -> String?
    private let lock = NSLock()
    private var authorized = Set<String>()
    private var invalidated = Set<String>()
    private var notifiedInvalidations = Set<String>()

    static func mounts() throws -> [Mount] {
        func string<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
        }
        for _ in 0..<3 {
            let count = getfsstat(nil, 0, MNT_NOWAIT)
            guard count > 0, count < 16_384 else { throw invalidIndex("cannot capture runtime mounts") }
            var values: [statfs] = Array(repeating: statfs(), count: Int(count) + 16)
            let capacity = values.count
            let read = values.withUnsafeMutableBufferPointer { getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT) }
            guard read >= 0 else { throw posixError("Capture runtime mounts") }
            if read >= capacity { continue }
            return values.prefix(Int(read)).map { value in
                var fs = value
                return Mount(path: string(&fs.f_mntonname), source: string(&fs.f_mntfromname),
                    filesystem: string(&fs.f_fstypename), fsid0: fs.f_fsid.val.0, fsid1: fs.f_fsid.val.1,
                    flags: fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY), files: fs.f_files, blocks: fs.f_blocks)
            }
        }
        throw invalidIndex("runtime mount table is unstable")
    }
    static func access(_ path: String) -> [Access]? {
        var result: [Access] = [], current = path
        while true {
            var info = stat()
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            result.append(Access(object: ObjectObservation(info), mode: UInt32(info.st_mode), owner: info.st_uid, group: info.st_gid,
                ctimeSeconds: Int64(info.st_ctimespec.tv_sec), ctimeNanoseconds: Int64(info.st_ctimespec.tv_nsec)))
            if current == "/" { return result }
            current = (current as NSString).deletingLastPathComponent
        }
    }
    static func eligible(_ volume: VolumeEventScope.Volume, root: String, mounts: [Mount],
                         writableUUIDs: Set<String>) -> Bool {
        guard volume.mount != root, volume.binding == nil, let uuid = volume.volumeUUID,
              !writableUUIDs.contains(uuid), ["apfs", "hfs", "cd9660", "udf"].contains(volume.filesystem),
              volume.flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL | MNT_RDONLY),
              let observed = mounts.first(where: { $0.path == volume.mount }),
              observed.flags == volume.flags, observed.filesystem == volume.filesystem else { return false }
        // Include mounts outside the index and physical firmlink aliases. Any
        // nested mount is conservatively excluded, even if itself read-only.
        return !mounts.contains { other in
            other.path != observed.path && (inside(other.path, observed.path) ||
                other.writable && (other.source == observed.source ||
                    other.fsid0 == observed.fsid0 && other.fsid1 == observed.fsid1))
        }
    }
    static func uuid(_ path: String) throws -> String? { try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
    init(scope: VolumeEventScope, mounts captureMounts: @escaping () throws -> [Mount] = ReadOnlyVolumePolicy.mounts,
         access captureAccess: @escaping (String) -> [Access]? = ReadOnlyVolumePolicy.access,
         uuid captureUUID: @escaping (String) throws -> String? = ReadOnlyVolumePolicy.uuid) {
        self.scope = scope
        self.captureMounts = captureMounts; self.captureAccess = captureAccess; self.captureUUID = captureUUID
        var found: [String: Evidence] = [:]
        let observedMounts = (try? captureMounts()) ?? []
        knownMounts = observedMounts
        volumeUUIDs = Dictionary(uniqueKeysWithValues: scope.volumes.compactMap { volume in volume.volumeUUID.map { (volume.mount, $0) } })
        if !observedMounts.isEmpty {
            let mounts = observedMounts
            var writableUUIDs = Set<String>(), uncertain = false
            for mount in mounts where mount.writable && mount.flags & UInt32(MNT_LOCAL) != 0 && ["apfs", "hfs"].contains(mount.filesystem) {
                do {
                    if let uuid = try captureUUID(mount.path) {
                        writableUUIDs.insert(uuid)
                    } else if mount.flags & UInt32(MNT_LOCAL) != 0, ["apfs", "hfs"].contains(mount.filesystem) { uncertain = true }
                } catch { uncertain = true }
            }
            if !uncertain {
                for volume in scope.volumes where Self.eligible(volume, root: scope.root, mounts: mounts, writableUUIDs: writableUUIDs) {
                    guard let mount = mounts.first(where: { $0.path == volume.mount }), let access = captureAccess(volume.mount),
                          access.first?.object == volume.object else { continue }
                    found[volume.mount] = Evidence(mount: mount, access: access)
                }
            }
        }
        baseline = found
    }
    var candidatePaths: Set<String> { Set(baseline.keys) }
    var hasInvalidatedPaths: Bool { lock.lock(); defer { lock.unlock() }; return !invalidated.isEmpty }
    /// Returns true once per newly invalidated mount path, avoiding repeated
    /// callback wakeups while a topology repair is already pending.
    func consumePendingInvalidation() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let unseen = invalidated.subtracting(notifiedInvalidations)
        guard !unseen.isEmpty else { return false }
        notifiedInvalidations.formUnion(unseen)
        return true
    }
    func authorize(proven: Set<String>, uncertain: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        authorized.formUnion(proven.intersection(baseline.keys)); authorized.subtract(uncertain)
    }
    func inherit(from previous: ReadOnlyVolumePolicy) {
        let valid = previous.validatedPaths()
        authorize(proven: Set(valid.filter { baseline[$0] != nil && baseline[$0] == previous.baseline[$0] }), uncertain: [])
    }
    func observe(_ events: [FileEvent]) {
        lock.lock(); defer { lock.unlock() }
        guard !baseline.isEmpty else { return }
        for event in events where !event.historyDone {
            let global = event.flags & UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged) != 0
            let control = event.flags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount |
                kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod) != 0
            let eventLogical = scope.root == "/" ? WholeDiskLayout.logicalPath(event.path) : event.path
            for path in baseline.keys {
                if global { invalidated.insert(path); continue }
                let pathLogical = scope.root == "/" ? WholeDiskLayout.logicalPath(path) : path
                if inside(event.path, path) || inside(eventLogical, pathLogical) ||
                   (control && (inside(path, event.path) || inside(pathLogical, eventLogical))) {
                    invalidated.insert(path)
                }
            }
        }
    }
    func validatedPaths() -> Set<String> {
        let mounts = try? captureMounts()
        var changed = Set<String>()
        var newWritableUUIDs = Set<String>(), uncertainAlias = false
        for mount in mounts ?? [] where mount.writable && mount.flags & UInt32(MNT_LOCAL) != 0 && ["apfs", "hfs"].contains(mount.filesystem) {
            let known = knownMounts.contains { $0.path == mount.path && $0.source == mount.source &&
                $0.fsid0 == mount.fsid0 && $0.fsid1 == mount.fsid1 && $0.flags == mount.flags && $0.filesystem == mount.filesystem }
            if !known {
                do {
                    if let uuid = try captureUUID(mount.path) { newWritableUUIDs.insert(uuid) }
                    else { uncertainAlias = true }
                } catch { uncertainAlias = true }
            }
        }
        for (path, evidence) in baseline {
            guard !uncertainAlias, !newWritableUUIDs.contains(volumeUUIDs[path] ?? ""),
                  let mounts, let current = mounts.first(where: { $0.path == path }), current == evidence.mount,
                  captureAccess(path) == evidence.access,
                  !mounts.contains(where: { $0.path != path && (inside($0.path, path) ||
                      $0.writable && ($0.source == current.source || $0.fsid0 == current.fsid0 && $0.fsid1 == current.fsid1)) }) else {
                changed.insert(path); continue
            }
        }
        lock.lock(); defer { lock.unlock() }
        invalidated.formUnion(changed)
        return authorized.subtracting(invalidated)
    }
    func repairPaths() -> Set<String> {
        _ = validatedPaths()
        lock.lock(); defer { lock.unlock() }; return invalidated
    }
    func suppressedScopes() -> Set<String> {
        let stable = validatedPaths()
        return Set(scope.volumes.filter { stable.contains($0.mount) }.flatMap {
            VolumeEventScope.repairPaths(mount: $0.mount, root: scope.root)
        })
    }
}
