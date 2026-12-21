import Foundation
import Darwin
import CoreServices

/// Durable event namespaces for exactly the mounted volumes visible to this index.
/// Device numbers are currently required to remain equal: persisted observations
/// also contain st_dev, so remapping them must precede relaxing this restriction.
/// No boot identifier or wall-clock expiry is used to establish journal continuity.
struct VolumeEventScope: Codable, Equatable {
    struct Volume: Codable, Equatable {
        let mount: String
        let filesystem: String
        let device: Int32
        let flags: UInt32
        let volumeUUID: String?
        let journalUUID: String?
        let object: ObjectObservation
        let binding: RootBinding?

        var key: String { "\(volumeUUID ?? ""):\(journalUUID ?? ""):\(mount)" }
    }
    let root: String
    let storage: String
    let exclusions: [String]
    let volumes: [Volume]
    let rescanPaths: [String]

    static func capture(root: String, storage: String) throws -> VolumeEventScope {
        var last: Error?
        for _ in 0..<3 {
            do { return try captureOnce(root: root, storage: storage) }
            catch { last = error }
        }
        throw last!
    }
    private static func captureOnce(root: String, storage: String) throws -> VolumeEventScope {
        let rootBinding = try RootBinding.capture(root)
        var mounts: [statfs] = []
        for _ in 0..<3 {
            let count = getfsstat(nil, 0, MNT_NOWAIT)
            guard count > 0, count < 16_384 else { throw invalidIndex("cannot enumerate mounted volumes") }
            mounts = Array(repeating: statfs(), count: Int(count) + 16)
            let capacity = mounts.count
            let read = mounts.withUnsafeMutableBufferPointer {
                getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
            }
            guard read >= 0 else { throw posixError("Read mounted volumes") }
            if read < capacity { mounts.removeLast(capacity - Int(read)); break }
            mounts.removeAll()
        }
        guard !mounts.isEmpty else { throw invalidIndex("mount table changed during volume capture") }
        func string<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
            }
        }
        let exclusions = ([storage] + (root == "/" ? WholeDiskLayout.exclusions : [])).sorted()
        var volumes: [Volume] = [], rescans = Set<String>(), foundRoot = false
        for var fs in mounts {
            let mount = string(&fs.f_mntonname), filesystem = string(&fs.f_fstypename)
            let primary = mount == rootBinding.mount
            let logical = root == "/" ? WholeDiskLayout.logicalPath(mount) : mount
            guard primary || inside(logical, root) else { continue }
            if !primary && exclusions.contains(where: { inside(logical, $0) }) { continue }
            var info = stat()
            guard lstat(mount, &info) == 0 else { throw posixError("Identify mounted volume") }
            let volumeUUID = try URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            let journalUUID = FSEventsCopyUUIDForDevice(info.st_dev).map { CFUUIDCreateString(nil, $0)! as String }
            let binding: RootBinding?
            if primary {
                guard info.st_dev == rootBinding.device, volumeUUID == rootBinding.volumeUUID,
                      journalUUID == rootBinding.journalUUID else { throw invalidIndex("root volume changed during capture") }
                binding = rootBinding; foundRoot = true
            } else if journalUUID != nil, volumeUUID != nil {
                let captured = try RootBinding.capture(mount)
                guard captured.device == info.st_dev, captured.volumeUUID == volumeUUID,
                      captured.journalUUID == journalUUID else { throw invalidIndex("volume changed during capture") }
                binding = captured
            } else { binding = nil }
            volumes.append(Volume(mount: mount, filesystem: filesystem, device: info.st_dev,
                flags: fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY), volumeUUID: volumeUUID,
                journalUUID: journalUUID, object: ObjectObservation(info), binding: binding))
            if binding == nil {
                for path in repairPaths(mount: mount, root: root) where !exclusions.contains(where: { inside(path, $0) }) {
                    rescans.insert(path)
                }
            }
        }
        guard foundRoot else { throw invalidIndex("watched root volume is not mounted") }
        volumes.sort { $0.mount.utf8.lexicographicallyPrecedes($1.mount.utf8) }
        guard Set(volumes.map(\.key)).count == volumes.count else { throw invalidIndex("ambiguous event volume identity") }
        return VolumeEventScope(root: root, storage: storage, exclusions: exclusions, volumes: volumes, rescanPaths: rescans.sorted())
    }

    /// The Data mount also owns user-facing firmlink paths outside its physical
    /// mount prefix. A repair limited to /System/Volumes/Data would miss those.
    static func repairPaths(mount: String, root: String,
                            aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases) -> [String] {
        var paths = Set<String>()
        let logical = root == "/" ? WholeDiskLayout.logicalPath(mount, aliases: aliases) : mount
        if inside(root, logical) { paths.insert(root) }
        else if inside(logical, root) { paths.insert(logical) }
        if root == "/" {
            for alias in aliases where inside(alias.physical, mount) { paths.insert(alias.logical) }
        }
        return paths.sorted()
    }

    /// A host event may be coalesced ABOVE an unjournaled mount, including with
    /// MustScanSubDirs alone. Repair the intersecting unjournaled scopes rather
    /// than discarding their ancestor or turning it into a whole-index sweep.
    /// Data ancestors must cover logical firmlinks as well as their physical path.
    func liveGuardEvents(_ events: [FileEvent], suppressing stableReadOnlyScopes: Set<String> = [],
                         aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases) -> [FileEvent] {
        var result: [FileEvent] = []
        for event in events {
            if event.requiresFullScan { result.append(event); continue }
            guard !event.historyDone else { continue }
            var selected = Set<String>()
            for path in Self.repairPaths(mount: event.path, root: root, aliases: aliases) {
                for scope in rescanPaths where !stableReadOnlyScopes.contains(scope) {
                    if inside(path, scope) { selected.insert(path) }
                    else if inside(scope, path) { selected.insert(scope) }
                }
            }
            for path in selected.sorted() {
                result.append(FileEvent(path: path, flags: event.flags, id: event.id))
            }
        }
        return result
    }

    func boundaries(using lookup: ((Int32, TimeInterval) -> UInt64)? = nil) -> [String: UInt64] {
        let now = Date().timeIntervalSince1970
        return Dictionary(uniqueKeysWithValues: volumes.compactMap { volume in
            volume.binding.map { (volume.key, lookup?($0.device, now) ?? FSEventsGetLastEventIdForDeviceBeforeTime($0.device, now)) }
        })
    }
    /// FSEvents.h documents GetLastEventIdForDeviceBeforeTime as a conservative
    /// START boundary and GetCurrentEventId as the latest system-wide generated
    /// ID. The former is not a maximum legal saved ID: delivered live events can
    /// be newer. The latter is only a broad sanity ceiling here, never a cursor;
    /// it is not proof that a volume's old journal records remain available. Each
    /// cursor still belongs to its own volume+journal and advances only from that
    /// stream's applied callbacks. UUID changes/drop/wrap still force repair.
    func cursorCeilings() -> [String: UInt64] {
        Self.cursorCeilings(conservative: boundaries(), hostHighWater: FSEventsGetCurrentEventId())
    }
    static func cursorCeilings(conservative: [String: UInt64], hostHighWater: UInt64) -> [String: UInt64] {
        conservative.mapValues { max($0, hostHighWater) }
    }
    func isCurrent() -> Bool { self == (try? Self.capture(root: root, storage: storage)) }

    /// A topology change below the watched root needs only the old/new mount
    /// scopes. Replacing a root volume, journal, exclusions or firmlink owner
    /// still requires a complete reconciliation.
    func repairPaths(to next: VolumeEventScope,
                     aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases) -> Set<String>? {
        guard root == next.root, storage == next.storage, exclusions == next.exclusions else { return nil }
        let old = Dictionary(uniqueKeysWithValues: volumes.map { ($0.mount, $0) })
        let new = Dictionary(uniqueKeysWithValues: next.volumes.map { ($0.mount, $0) })
        var paths = Set<String>()
        for mount in Set(old.keys).union(new.keys) where old[mount] != new[mount] {
            if [old[mount], new[mount]].contains(where: { $0?.binding?.root == root && $0?.binding?.mount == mount }) {
                return nil
            }
            let affected = Self.repairPaths(mount: mount, root: root, aliases: aliases)
            guard !affected.isEmpty else { return nil }
            // The Data volume owns every user-facing firmlink (/Users, /Library, ...).
            // Re-reading all of them through the synchronous path refresh costs more
            // than the background reference reconciliation (which also skips the
            // sealed system snapshot) and forces a whole-base rewrite. Leave it to
            // the complete reconciliation instead of a scoped repair.
            if root == "/", affected.contains(where: { path in aliases.contains { $0.logical == path } }) { return nil }
            for path in affected {
                guard path != root else { return nil }
                if !exclusions.contains(where: { inside(path, $0) }) { paths.insert(path) }
            }
        }
        return paths
    }
}

/// Saved in the same SQLite transaction as the published snapshot and identities.
/// Cursors are independent namespaces; taking their maximum loses information.
struct VolumeEventCheckpoint: Codable, Equatable {
    let scope: VolumeEventScope
    var cursors: [String: UInt64]

    /// Retained volumes replay from their saved cursors, never from a newer
    /// time boundary. Only changed/new mounts may use a pre-scan boundary.
    func transitioning(to next: VolumeEventScope, boundaries: [String: UInt64], additionalRepairs: Set<String> = [],
                       ceilings: [String: UInt64]) -> (checkpoint: Self, paths: Set<String>)? {
        guard let changed = scope.repairPaths(to: next) else { return nil }
        let paths = changed.union(additionalRepairs)
        guard !paths.isEmpty, paths.allSatisfy({ path in
            path != next.root && inside(path, next.root) && !next.exclusions.contains(where: { inside(path, $0) })
        }) else { return nil }
        var nextCursors = boundaries
        for volume in next.volumes where volume.binding != nil && scope.volumes.contains(volume) {
            guard let cursor = cursors[volume.key] else { return nil }
            nextCursors[volume.key] = cursor
        }
        let checkpoint = Self(scope: next, cursors: nextCursors)
        guard checkpoint.canResume(in: next, currentEventIDs: ceilings) else { return nil }
        return (checkpoint, paths)
    }

    func canResume(in current: VolumeEventScope, currentEventIDs: [String: UInt64]) -> Bool {
        guard scope == current, !scope.rescanPaths.contains(scope.root) else { return false }
        let keys = Set(scope.volumes.compactMap { $0.binding == nil ? nil : $0.key })
        guard !keys.isEmpty, Set(cursors.keys) == keys, Set(currentEventIDs.keys) == keys else { return false }
        return keys.allSatisfy { key in
            let saved = cursors[key]!, latest = currentEventIDs[key]!
            return saved > 0 && saved < UInt64.max && latest < UInt64.max && saved <= latest
        }
    }
}

/// Persistent per-volume streams plus a live host guard for mount/control events
/// and volumes without a journal. The guard's host IDs never become durable IDs.
final class VolumeFileEvents {
    private(set) var startCheckpoint: VolumeEventCheckpoint
    private var streams: [FileEvents] = []
    private var directoryHistoryStreams: [FileEvents] = []
    private var guardStream: FileEvents?
    private let historical: Bool
    private let readOnlyPolicy: ReadOnlyVolumePolicy

    init(scope: VolumeEventScope, since: VolumeEventCheckpoint? = nil,
         deviceHistoryBoundary: ((Int32, TimeInterval) -> UInt64)? = nil,
         isCurrent: (() -> Bool)? = nil,
         handler: @escaping ([FileEvent]) -> Void) throws {
        readOnlyPolicy = ReadOnlyVolumePolicy(scope: scope)
        // Capture EVERY boundary before starting any stream. A full scan publishes
        // these conservative boundaries, never IDs for changes not yet applied.
        let boundaries = scope.boundaries(using: deviceHistoryBoundary)
        guard boundaries.values.allSatisfy({ $0 < UInt64.max }) else { throw invalidIndex("invalid per-volume event boundary") }
        if let since, !since.canResume(in: scope, currentEventIDs: scope.cursorCeilings()) {
            throw invalidIndex("invalid per-volume event checkpoint")
        }
        startCheckpoint = VolumeEventCheckpoint(scope: scope, cursors: since?.cursors ?? boundaries)
        historical = since != nil
        do {
            let rootBinding = try RootBinding.capture(scope.root)
            let candidateScopes = readOnlyPolicy.candidatePaths.flatMap { VolumeEventScope.repairPaths(mount: $0, root: scope.root) }
            // Directory-level host guard covers mount/unmount/control events and
            // unjournaled volumes without duplicating every per-file callback across
            // journaled volumes (which otherwise causes buffer drops and CPU churn).
            guardStream = try FileEvents(binding: rootBinding, since: 0, perDevice: false,
                                         fileEvents: false, allowOutOfRootMount: true,
                                         latency: 0.35, noDefer: false) { [policy = readOnlyPolicy] events in
                policy.observe(events)
                var needed = scope.liveGuardEvents(events)
                // Most host callbacks concern journaled files already covered by
                // device streams. Avoid mount/ancestor syscalls for those batches.
                // Validate evidence only when it would actually suppress a repair.
                if !candidateScopes.isEmpty,
                   needed.contains(where: { event in !event.requiresFullScan && candidateScopes.contains(where: { inside(event.path, $0) || inside($0, event.path) }) }) {
                    needed = scope.liveGuardEvents(events, suppressing: policy.suppressedScopes())
                }
                if policy.consumePendingInvalidation() { needed.append(FileEvent(path: scope.root, flags: 0, validatesReadOnlyMounts: true)) }
                if !needed.isEmpty { handler(needed) }
            }
            for group in Self.streamGroups(scope) {
                let volume = group[0], binding = volume.binding!
                let aliases = group.dropFirst().map { ($0.binding!, $0.key) }
                // Identical physical streams replay from the oldest saved alias
                // cursor, then fan out path mappings in one callback. Persisted
                // keys and independent-volume cursor semantics remain unchanged.
                let cursor = since.map { checkpoint in group.map { checkpoint.cursors[$0.key]! }.min()! } ?? 0
                streams.append(try FileEvents(binding: binding, since: cursor,
                    volumeKey: volume.key, latency: 0.35, noDefer: false, aliases: aliases, handler: handler))
                if since != nil {
                    directoryHistoryStreams.append(try FileEvents(binding: binding, since: cursor,
                        volumeKey: volume.key, directoryHistory: true, aliases: aliases, handler: handler))
                }
            }
            guard (isCurrent?() ?? scope.isCurrent()) else { throw invalidIndex("mounted volume scope changed while starting streams") }
        } catch { stop(); throw error }
    }
    static func streamGroups(_ scope: VolumeEventScope) -> [[VolumeEventScope.Volume]] {
        var groups: [[VolumeEventScope.Volume]] = []
        for volume in scope.volumes where volume.binding != nil {
            let binding = volume.binding!
            if let index = groups.firstIndex(where: { group in
                let first = group[0].binding!
                return first.device == binding.device && first.volumeUUID == binding.volumeUUID &&
                    first.journalUUID == binding.journalUUID && first.relativeRoot == binding.relativeRoot
            }) { groups[index].append(volume) }
            else { groups.append([volume]) }
        }
        return groups
    }
    /// Invoked only immediately before a required full scan, never for a normal
    /// saved-index restore. Keep every volume's namespace independent.
    func prepareInitialBoundary(seed capture: ((RootBinding, String) -> UInt64)? = nil) throws {
        guard !historical else { return }
        let scope = startCheckpoint.scope
        for group in Self.streamGroups(scope) {
            let needsSeed = group.contains { startCheckpoint.cursors[$0.key] == 0 }
            guard needsSeed, let binding = group[0].binding else { continue }
            // An index stored on another volume cannot supply this one's cursor.
            // Aliases sharing one physical journal reuse a single boundary marker.
            let seed = capture?(binding, scope.storage) ??
                JournalBoundarySeed.capture(binding: binding, storage: scope.storage)
            guard seed < UInt64.max else { throw invalidIndex("invalid per-volume journal marker boundary") }
            for volume in group where startCheckpoint.cursors[volume.key] == 0 {
                startCheckpoint.cursors[volume.key] = seed
            }
        }
        guard scope.isCurrent() else { throw invalidIndex("mounted volume scope changed while seeding streams") }
    }
    func waitForHistory(seconds: Double = 5) -> Bool {
        guard historical else { return true }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1_000_000_000)
        for stream in streams + directoryHistoryStreams {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline, stream.waitForHistory(seconds: Double(deadline - now) / 1_000_000_000) else { return false }
        }
        return true
    }
    func flushPendingEvents() {
        for stream in directoryHistoryStreams { stream.flushPendingEvents() }
        for stream in streams { stream.flushPendingEvents() }
        // Include mount/control changes before validating the captured inventory.
        guardStream?.flushPendingEvents()
    }
    /// Called after both history barriers and flush, before draining the shared
    /// inbox. Live monitoring continues on the file streams alone.
    func finishDirectoryHistory() {
        for stream in directoryHistoryStreams { stream.finishDirectoryHistory() }
        directoryHistoryStreams.removeAll()
    }
    func stop() {
        // General teardown may run when the last owner is released from a
        // callback. Only the explicit startup barrier synchronizes its queue.
        for stream in directoryHistoryStreams { stream.stop() }
        directoryHistoryStreams.removeAll()
        guardStream?.stop(); guardStream = nil
        for stream in streams { stream.stop() }
        streams.removeAll()
    }
    deinit { stop() }

    func periodicRepairPaths() -> Set<String> { Set(startCheckpoint.scope.rescanPaths).subtracting(readOnlyPolicy.suppressedScopes()) }
    func validatedReadOnlyMounts() -> Set<String> { readOnlyPolicy.validatedPaths() }
    func inheritReadOnlyCoverage(from previous: VolumeFileEvents) { readOnlyPolicy.inherit(from: previous.readOnlyPolicy) }
    func readOnlyRepairPaths() -> Set<String> { Set(readOnlyPolicy.repairPaths().flatMap { VolumeEventScope.repairPaths(mount: $0, root: startCheckpoint.scope.root) }) }
    func updateReadOnlyCoverage(_ tree: IncrementalTree) {
        let candidates = readOnlyPolicy.candidatePaths
        func paths(_ mount: String) -> [String] { VolumeEventScope.repairPaths(mount: mount, root: startCheckpoint.scope.root) }
        readOnlyPolicy.authorize(proven: Set(candidates.filter { !paths($0).isEmpty && paths($0).allSatisfy(tree.hasCompleteReadOnlyCoverage) }),
            uncertain: Set(candidates.filter { paths($0).contains(where: tree.hasKnownUncertainty) }))
    }
}
