import Foundation
import Darwin

/// Held from BEFORE reading the manifest until all required segments are opened.
/// Queries own their mappings; unlinking obsolete inodes does not invalidate them.
final class ReaderLease {
    private let fd: Int32
    init(directory: URL, exclusive: Bool = false) throws {
        let path = directory.appendingPathComponent("readers.lock").path
        var descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 && errno == ENOENT {
            descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { throw posixError("Open reader lease") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor); throw invalidIndex("reader lease must be a regular file")
        }
        guard flock(descriptor, exclusive ? LOCK_EX | LOCK_NB : LOCK_SH) == 0 else {
            let error = posixError("Acquire reader lease"); close(descriptor); throw error
        }
        fd = descriptor
    }
    deinit { flock(fd, LOCK_UN); close(fd) }
}
