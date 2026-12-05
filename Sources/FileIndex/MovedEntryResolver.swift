import Foundation
import Darwin

/// Best-effort correlation when a source event precedes the destination event.
/// No global inode table or retained paths: resolve only missing observed entries.
enum MovedEntryResolver {
    static func path(for observation: EntryObservation, missingPath: String) -> String? {
        guard observation.canCorrelateMove else { return nil }
        // An existing ancestor supplies the actual filesystem ID. Do not invent
        // an fsid from st_dev, or resolve against a replacement/unmounted volume.
        var ancestor = (missingPath as NSString).deletingLastPathComponent
        var info = stat(), filesystem = statfs()
        while lstat(ancestor, &info) != 0 {
            guard errno == ENOENT || errno == ENOTDIR, ancestor != "/" else { return nil }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              UInt64(UInt32(bitPattern: info.st_dev)) == observation.object.device,
              statfs(ancestor, &filesystem) == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = fsgetpath(&buffer, buffer.count, &filesystem.f_fsid, observation.object.inode)
        guard length > 1, length <= buffer.count, buffer[Int(length) - 1] == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(validatingUTF8: $0.baseAddress!) }
    }
}
