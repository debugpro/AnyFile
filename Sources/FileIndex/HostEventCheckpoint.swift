import Foundation
import Darwin
import CoreServices

/// A deliberately short-lived host cursor. It is never reused across boots or a
/// changed mount/journal set. Volumes without history still receive subtree scans.
/// Cross-boot recovery needs independent per-volume cursors, not this host ID.
struct HostEventScope: Codable, Equatable {
    struct Volume: Codable, Equatable {
        var mount: String
        var source: String
        var type: String
        var fsid: [Int32]
        var flags: UInt32
        var device: Int32
        var journal: String?
    }
    var bootSession: String
    var volumes: [Volume]
    var exclusions: [String]
    var rescanPaths: [String]

    static func capture(root: String, storage: String) throws -> HostEventScope {
        var length = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &length, nil, 0) == 0,
              length > 1, length <= 128 else { throw invalidIndex("cannot identify boot session") }
        var boot = [CChar](repeating: 0, count: length)
        guard sysctlbyname("kern.bootsessionuuid", &boot, &length, nil, 0) == 0 else { throw posixError("Read boot session") }
        // getmntinfo uses a process-global buffer. Own our buffer instead; queries and
        // filesystem work may run concurrently. Retry if the mount table grows.
        var mounts: [statfs] = []
        for _ in 0..<3 {
            let count = getfsstat(nil, 0, MNT_NOWAIT)
            guard count > 0, count < 16_384 else { throw invalidIndex("cannot enumerate mounted volumes") }
            mounts = Array<statfs>(repeating: statfs(), count: Int(count) + 16)
            let capacity = mounts.count
            let read = mounts.withUnsafeMutableBufferPointer {
                getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
            }
            guard read >= 0 else { throw posixError("Read mounted volumes") }
            if read < capacity { mounts.removeLast(capacity - Int(read)); break }
            mounts.removeAll()
        }
        guard !mounts.isEmpty else { throw invalidIndex("mount table changed during capture") }
        func string<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
            }
        }
        let exclusions = ([storage] + (root == "/" ? WholeDiskLayout.exclusions : [])).sorted()
        var volumes: [Volume] = [], rescans = Set<String>()
        for var fs in mounts {
            let mount = string(&fs.f_mntonname), source = string(&fs.f_mntfromname), type = string(&fs.f_fstypename)
            var info = stat()
            guard lstat(mount, &info) == 0 else { throw posixError("Identify mounted volume") }
            let journal = FSEventsCopyUUIDForDevice(info.st_dev).map { CFUUIDCreateString(nil, $0)! as String }
            volumes.append(Volume(mount: mount, source: source, type: type,
                fsid: [fs.f_fsid.val.0, fs.f_fsid.val.1], flags: fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY),
                device: info.st_dev, journal: journal))
            // A host stream cannot replay a volume that has no persistent history.
            // Recheck that mount only, including read-only mounts. Do not silently
            // declare its contents current just because the main Data volume resumed.
            let path = root == "/" ? WholeDiskLayout.logicalPath(mount) : mount
            let scope = inside(root, path) ? root : path
            if journal == nil, inside(scope, root), !exclusions.contains(where: { inside(scope, $0) }) {
                rescans.insert(scope)
            }
        }
        volumes.sort { $0.mount.utf8.lexicographicallyPrecedes($1.mount.utf8) }
        return HostEventScope(bootSession: String(cString: boot), volumes: volumes,
                              exclusions: exclusions, rescanPaths: rescans.sorted())
    }
}
