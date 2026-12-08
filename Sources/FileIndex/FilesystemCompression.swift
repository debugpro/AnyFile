import Foundation
import Darwin
import CFilesystemSupport

/// Shared cancellation for in-process streaming compression. No child process
/// or full-file buffer is retained, and shutdown refuses subsequent copies.
final class CompressionControl {
    static let shared = CompressionControl()
    private let value = af_compression_control_create()
    var isStopping: Bool { af_compression_control_cancelled(value) != 0 }
    func cancel() { af_compression_control_cancel(value) }
    deinit { af_compression_control_destroy(value) }
    func copy(_ source: URL, to target: URL, timeoutMilliseconds: UInt32 = 30_000) -> Bool {
        source.withUnsafeFileSystemRepresentation { sourcePath in
            target.withUnsafeFileSystemRepresentation { targetPath in
                guard let sourcePath, let targetPath else { return false }
                return af_compress_staging_file(sourcePath, targetPath, value, timeoutMilliseconds) == 0
            }
        }
    }
}

enum FilesystemCompression {
    static func supports(_ directory: URL, cloning: Bool = false) -> Bool {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { return false }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "apfs" || (!cloning && type == "hfs")
    }
    /// Uses the OS libarchive disk writer with UF_COMPRESSED. The staging owner
    /// independently verifies bytes, allocation and durability before adoption.
    /// Unsupported or restricted storage keeps the original staging inode.
    static func copy(_ source: URL, to target: URL) throws -> Bool {
        CompressionControl.shared.copy(source, to: target)
    }
}
