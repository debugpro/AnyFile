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
    func liveGuardEvents(_ events: [FileEvent],
                         aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases) -> [FileEvent] {
        var result: [FileEvent] = []
        for event in events {
            if event.requiresFullScan { result.append(event); continue }
            guard !event.historyDone else { continue }
            var selected = Set<String>()
            for path in Self.repairPaths(mount: event.path, root: root, aliases: aliases) {
                for scope in rescanPaths {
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
}

/// Saved in the same SQLite transaction as the published snapshot and identities.
/// Cursors are independent namespaces; taking their maximum loses information.
struct VolumeEventCheckpoint: Codable, Equatable {
    let scope: VolumeEventScope
    var cursors: [String: UInt64]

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

    init(scope: VolumeEventScope, since: VolumeEventCheckpoint? = nil,
         deviceHistoryBoundary: ((Int32, TimeInterval) -> UInt64)? = nil,
         handler: @escaping ([FileEvent]) -> Void) throws {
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
            guardStream = try FileEvents(binding: rootBinding, since: 0, perDevice: false) { events in
                let needed = scope.liveGuardEvents(events)
                if !needed.isEmpty { handler(needed) }
            }
            for volume in scope.volumes {
                guard let binding = volume.binding else { continue }
                let stream = try FileEvents(binding: binding, since: since?.cursors[volume.key] ?? 0,
                                            volumeKey: volume.key, handler: handler)
                streams.append(stream)
                if let since {
                    directoryHistoryStreams.append(try FileEvents(binding: binding, since: since.cursors[volume.key] ?? 0,
                        volumeKey: volume.key, directoryHistory: true, handler: handler))
                }
            }
            guard scope.isCurrent() else { throw invalidIndex("mounted volume scope changed while starting streams") }
        } catch { stop(); throw error }
    }
    /// Invoked only immediately before a required full scan, never for a normal
    /// saved-index restore. Keep every volume's namespace independent.
    func prepareInitialBoundary(seed capture: ((RootBinding, String) -> UInt64)? = nil) throws {
        guard !historical else { return }
        let scope = startCheckpoint.scope
        for volume in scope.volumes {
            guard let binding = volume.binding, startCheckpoint.cursors[volume.key] == 0 else { continue }
            // An index stored on another volume cannot supply this one's cursor.
            let seed = capture?(binding, scope.storage) ??
                JournalBoundarySeed.capture(binding: binding, storage: scope.storage)
            guard seed < UInt64.max else { throw invalidIndex("invalid per-volume journal marker boundary") }
            startCheckpoint.cursors[volume.key] = seed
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
}
