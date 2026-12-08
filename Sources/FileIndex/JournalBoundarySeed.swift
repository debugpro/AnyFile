import Foundation
import Darwin
import CoreServices

/// A real per-device callback, obtained before enumeration starts. This is only
/// a fallback when the time-based journal lookup cannot provide a start cursor.
/// Never call this after scanning and use its result as that scan's boundary.
enum JournalBoundarySeed {
    final class Observation {
        let lock = NSLock(), ready = DispatchSemaphore(value: 0)
        var cursor: UInt64 = 0
        var invalid = false
        func receive(_ events: [FileEvent], marker: String) {
            lock.lock(); defer { lock.unlock() }
            for event in events {
                if event.requiresFullScan || event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    invalid = true; ready.signal()
                } else if event.path == marker && !event.historyDone && event.id > 0 && event.id < UInt64.max &&
                            event.flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 {
                    cursor = max(cursor, event.id); ready.signal()
                }
            }
        }
        func result() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return invalid ? 0 : cursor
        }
    }

    static func capture(binding: RootBinding, storage: String, seconds: Double = 1) -> UInt64 {
        guard seconds > 0, seconds.isFinite, seconds <= 5,
              let index = try? RootBinding.capture(storage),
              index.device == binding.device, index.volumeUUID == binding.volumeUUID,
              index.journalUUID == binding.journalUUID else { return 0 }
        let directory = open(storage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return 0 }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, ObjectObservation(info) == index.object,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { return 0 }
        let name = ".history-boundary-" + UUID().uuidString
        let marker = (storage == "/" ? "" : storage) + "/" + name
        let observed = Observation()
        guard let stream = try? FileEvents(binding: index, since: 0, handler: {
            observed.receive($0, marker: marker)
        }) else { return 0 }
        // Draining the callback queue makes the final rejection of dropped
        // events deterministic. Cleanup uses the held directory, not a path
        // that could have been replaced while the daemon delivered the marker.
        defer { stream.finishDirectoryHistory() }
        let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return 0 }
        close(file)
        defer { unlinkat(directory, name, 0) }
        guard observed.ready.wait(timeout: .now() + seconds) == .success,
              (try? RootBinding.capture(binding.root)) == binding,
              (try? RootBinding.capture(storage)) == index else { return 0 }
        stream.finishDirectoryHistory()
        return observed.result()
    }
}
