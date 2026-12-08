import Foundation
import Darwin
import CoreServices
import SearchCore

struct RootBinding: Codable, Equatable {
    let root: String
    let device: Int32
    let volumeUUID: String
    let journalUUID: String
    let mount: String
    let relativeRoot: String
    let object: ObjectObservation
    static func capture(_ root: String) throws -> RootBinding {
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw posixError("Open watched root") }
        defer { close(fd) }
        var info = stat(), fs = statfs(), physical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &info) == 0, fstatfs(fd, &fs) == 0,
              fcntl(fd, F_GETPATH_NOFIRMLINK, &physical) == 0 else { throw posixError("Identify watched volume") }
        let mount = withUnsafePointer(to: &fs.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let path = String(cString: physical)
        var physicalMount = mount
        if !inside(path, physicalMount) {
            // A volume may itself be mounted below a firmlink (e.g. /Users).
            // f_mntonname preserves that logical mount path, while F_GETPATH_
            // NOFIRMLINK returns /System/Volumes/Data/Users/... for its children.
            // Resolve the mount through the same API, checking its device so a
            // concurrent unmount/replacement cannot bind us to the parent disk.
            let mountFD = open(mount, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard mountFD >= 0 else { throw posixError("Open watched mount") }
            defer { close(mountFD) }
            var mountInfo = stat(), mountPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fstat(mountFD, &mountInfo) == 0,
                  fcntl(mountFD, F_GETPATH_NOFIRMLINK, &mountPath) == 0 else { throw posixError("Identify watched mount") }
            guard mountInfo.st_dev == info.st_dev else { throw invalidIndex("watched mount changed during capture") }
            physicalMount = String(cString: mountPath)
        }
        guard inside(path, physicalMount) else { throw invalidIndex("watched root lies outside captured mount") }
        guard let uuid = FSEventsCopyUUIDForDevice(info.st_dev),
              let volume = try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
            throw invalidIndex("volume has no persistent event identity")
        }
        let journal = CFUUIDCreateString(nil, uuid)! as String
        let relative = path == physicalMount ? "" : String(path.dropFirst(physicalMount == "/" ? 1 : physicalMount.count + 1))
        return RootBinding(root: root, device: info.st_dev, volumeUUID: volume, journalUUID: journal,
                           mount: mount, relativeRoot: relative, object: ObjectObservation(info))
    }
    func preservesIdentity(_ other: RootBinding) -> Bool {
        root == other.root && volumeUUID == other.volumeUUID && object == other.object && relativeRoot == other.relativeRoot
    }
    func logicalPath(_ raw: String) -> String? {
        if inside(raw, root) { return raw }
        var relative = raw
        if raw.hasPrefix(mount + "/") { relative = String(raw.dropFirst(mount.count + 1)) }
        while relative.hasPrefix("/") { relative.removeFirst() }
        if relativeRoot.isEmpty { return (root == "/" ? "" : root) + "/" + relative }
        guard relative == relativeRoot || relative.hasPrefix(relativeRoot + "/") else { return nil }
        return root + relative.dropFirst(relativeRoot.count)
    }
    func boundary(before time: TimeInterval = Date().timeIntervalSince1970) -> UInt64 {
        FSEventsGetLastEventIdForDeviceBeforeTime(device, time)
    }
    /// A directory history stream can report the parent of the watched root
    /// (for example its old creation). Clip ancestor coverage to our root;
    /// siblings and unrelated paths must still invalidate coverage.
    func directoryHistoryPath(_ raw: String) -> String? {
        if let path = logicalPath(raw) { return path }
        var path = raw
        while path.utf8.count > 1 && path.utf8.last == 47 {
            path = String(decoding: path.utf8.dropLast(), as: UTF8.self)
        }
        if path.hasPrefix("/"), inside(root, path) { return root }
        if path.hasPrefix(mount + "/") { path = String(path.dropFirst(mount.count + 1)) }
        else if path == mount { path = "" }
        path = String(decoding: path.utf8.drop(while: { $0 == 47 }), as: UTF8.self)
        return path.isEmpty || inside(relativeRoot, path) ? root : nil
    }
}

struct RecoveryState: Codable {
    var version = 1
    var token: SnapshotToken
    let session: UUID
    let nextID: UInt64
    let binding: RootBinding
    let eventID: UInt64
    let lastFullScan: Date
    var hostScope: HostEventScope? = nil
    var volumeCheckpoint: VolumeEventCheckpoint? = nil
    func canResume(binding: RootBinding, manifest: IndexManifest, limit: Int, interval: Double) -> Bool {
        hostScope == nil && volumeCheckpoint == nil && version == 1 && token == manifest.token && self.binding == binding && eventID > 0 && eventID < UInt64.max &&
            !manifest.coverage.isPartial && manifest.entryCount <= limit &&
            Date().timeIntervalSince(lastFullScan) >= 0 && Date().timeIntervalSince(lastFullScan) < interval
    }
    func canResumeHost(binding: RootBinding, scope: HostEventScope?, manifest: IndexManifest,
                       limit: Int, interval: Double, currentEventID: UInt64) -> Bool {
        guard volumeCheckpoint == nil, let scope, hostScope == scope, !scope.rescanPaths.contains(binding.root) else { return false }
        // Permission failures retain their existing partial-coverage diagnosis. They
        // do not invalidate changes in readable directories. Explicit reconnect and
        // the bounded periodic sweep still re-evaluate access to protected paths.
        return version == 1 && token == manifest.token && self.binding == binding &&
            eventID > 0 && eventID < UInt64.max && eventID <= currentEventID &&
            !manifest.coverage.reachedLimit && manifest.entryCount <= limit &&
            Date().timeIntervalSince(lastFullScan) >= 0 && Date().timeIntervalSince(lastFullScan) < interval
    }
    func canResumeVolumes(binding: RootBinding, scope: VolumeEventScope?, manifest: IndexManifest,
                          limit: Int, currentEventIDs: [String: UInt64]) -> Bool {
        guard let scope, let volumeCheckpoint, hostScope == nil else { return false }
        return version == 1 && token == manifest.token && self.binding == binding &&
            !manifest.coverage.reachedLimit && manifest.entryCount <= limit &&
            volumeCheckpoint.canResume(in: scope, currentEventIDs: currentEventIDs)
    }
}

struct IdentityRecord: Codable {
    /// Temporary parent-first record coordinates, never persisted or used as durable IDs.
    struct Binding { let parentRow: Int; let name: String } // -1 denotes the search root.
    let path: String
    let id: UInt64
    let observation: EntryObservation?
    var binding: Binding? = nil
    private enum CodingKeys: String, CodingKey { case path, id, observation }
}
struct RecoveryPosition {
    let binding: RootBinding
    let eventID: UInt64
    let lastFullScan: Date
    var hostScope: HostEventScope? = nil
    var volumeCheckpoint: VolumeEventCheckpoint? = nil
    func state(token: SnapshotToken, identities: EntryIdentities) -> RecoveryState {
        state(token: token, session: identities.session, nextID: identities.nextID)
    }
    func state(token: SnapshotToken, session: UUID, nextID: UInt64) -> RecoveryState {
        RecoveryState(token: token, session: session, nextID: nextID,
                      binding: binding, eventID: eventID, lastFullScan: lastFullScan, hostScope: hostScope,
                      volumeCheckpoint: volumeCheckpoint)
    }
}
struct RecoveryUpdate {
    enum Mutation { case upsert(IdentityNode), remove(UInt64) }
    let state: RecoveryState
    var replaceAll = false
    var records: [IdentityNode] = []
    var removed: [UInt64] = []
    var stream: ((_ visit: (Mutation) throws -> Void) throws -> Void)? = nil
    func forEachMutation(_ body: (Mutation) throws -> Void) throws {
        for id in removed { try body(.remove(id)) }
        for record in records { try body(.upsert(record)) }
        try stream?(body)
    }
    static func full(token: SnapshotToken, pages: [FilePage], identities: EntryIdentities, position: RecoveryPosition) throws -> RecoveryUpdate {
        RecoveryUpdate(state: position.state(token: token, identities: identities), replaceAll: true,
            stream: { visit in try identities.forEachDiskNode(root: position.binding.root) { try visit(.upsert($0)) } })
    }
    static func delta(token: SnapshotToken, changes: some DeltaBatch, previous: EntryIdentities, identities: EntryIdentities, entries: EntryTable, position: RecoveryPosition) throws -> RecoveryUpdate {
        let root = position.binding.root
        let before = previous.entryTable, after = identities.entryTable
        let verified: VerifiedLocalNodes? = {
            guard recoveryPathEqual(root, before.root), recoveryPathEqual(root, after.root),
                  previous.lineage == before.lineage, identities.lineage == after.lineage,
                  entries.sameStorageView(as: after),
                  let value = changes.verifiedLocalNodes(before: before, after: after),
                  value.count == changes.count, value.matches(before: before, after: after) else { return nil }
            return value
        }()
        return RecoveryUpdate(state: position.state(token: token, identities: identities), stream: { visit in
            var reboundChildren = Set<UInt32>()
            func writeIfChanged(_ node: IdentityNode) throws {
                let old = try previous.diskNode(stable: node.id, root: root)
                if old != node { try visit(.upsert(node)) }
            }
            if let verified {
                for row in changes.indices {
                    let oldLocal = verified.before(at: row), newLocal = verified.after(at: row)
                    let old = oldLocal == 0 ? nil : previous.identity(atLocal: oldLocal, lineage: before.lineage)
                    let new = newLocal == 0 ? nil : identities.identity(atLocal: newLocal, lineage: after.lineage)
                    if let old, !identities.contains(old) { try visit(.remove(old.value)) }
                    if newLocal != 0, let node = try identities.diskNode(local: UInt64(newLocal), root: root) {
                        try writeIfChanged(node)
                    }
                    if let old, let new, old != new,
                       after.entry(atNode: UInt64(newLocal))?.metadata.isDirectory == true {
                        // Changed directory IDs also rebind unchanged children.
                        // Resolve this rare subtree against the identity table,
                        // preserving the established child-coordinate semantics.
                        let path = changes.fullPath(at: row, root: root)
                        reboundChildren.formUnion(identities.directChildNodes(of: path))
                    }
                }
            } else {
                for change in changes {
                    let path = (root == "/" ? "" : root) + "/" + change.relativePath
                    let old = previous.identity(at: path)
                    if let old, !identities.contains(old) { try visit(.remove(old.value)) }
                    if let node = try identities.diskNode(at: path, root: root) { try writeIfChanged(node) }
                    // A replaced directory can have unchanged children whose parent
                    // stable ID changed. Keep only child coordinates until streaming.
                    if let old, let new = identities.identity(at: path), old != new,
                       entries[path]?.metadata.isDirectory == true {
                        // Coordinates belong to the identity table. The replacement
                        // search tree may use a different local-node lineage.
                        reboundChildren.formUnion(identities.directChildNodes(of: path))
                    }
                }
            }
            for local in reboundChildren {
                guard let node = try identities.diskNode(local: UInt64(local), root: root) else {
                    throw invalidIndex("missing rebound identity child")
                }
                try writeIfChanged(node)
            }
        })
    }
}
