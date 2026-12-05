import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class PathLookupPerformanceTests: XCTestCase {
    // Previous production algorithm, retained only as a measured reference.
    private func reference(_ path: String, in snapshot: PagedFileIndexSnapshot) -> UInt64? {
        let pages = snapshot.pages
        var lo = 0, hi = pages.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pages[mid].paths.last!.utf8.lexicographicallyPrecedes(path.utf8) { lo = mid + 1 } else { hi = mid }
        }
        guard lo < pages.count else { return nil }
        let pageIndex = lo, page = pages[lo]; lo = 0; hi = page.paths.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if page.paths[mid].utf8.lexicographicallyPrecedes(path.utf8) { lo = mid + 1 } else { hi = mid }
        }
        return lo < page.paths.count && recoveryPathEqual(page.paths[lo], path) ? UInt64(pageIndex) << 32 | UInt64(lo) : nil
    }
    func testFrozenMappedLookupABBA() throws {
        guard let path = ProcessInfo.processInfo.environment["EM_PATH_LOOKUP_FROZEN_DB"] else {
            throw XCTSkip("opt-in frozen mapped path lookup benchmark")
        }
        let directory = URL(fileURLWithPath: path)
        let descriptor = open(directory.appendingPathComponent("writer.lock").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw invalidIndex("missing frozen writer lock") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { throw invalidIndex("frozen index has active writer") }
        let loaded = try PersistentIndexStore(directory: directory).loadTree()
        let snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        let count = min(32768, snapshot.count)
        guard count > 1 else { throw invalidIndex("path lookup benchmark needs at least two rows") }
        var probes: [String] = [], expected: [UInt64] = []
        var page = 0
        for index in 0..<count {
            let row = index * (snapshot.count - 1) / (count - 1)
            while page + 1 < snapshot.pages.count && snapshot.search.starts[page + 1] <= row { page += 1 }
            let local = row - snapshot.search.starts[page], path = snapshot.pages[page].paths[local]
            probes.append(path); expected.append(UInt64(page) << 32 | UInt64(local))
            if index % 8 == 0 {
                // Validated names cannot contain NUL: a guaranteed absent probe,
                // without making an assumption about the user's file names.
                probes.append(path + "\0"); expected.append(.max)
            }
        }
        for (pass, borrowed) in [false, true, true, false].enumerated() {
            let start = monotonicMilliseconds()
            let found = probes.map { borrowed ? snapshot.address(atPath: $0) ?? UInt64.max : reference($0, in: snapshot) ?? UInt64.max }
            let elapsed = monotonicMilliseconds() - start
            XCTAssertEqual(found, expected, "Every hit coordinate and guaranteed miss must agree")
            let values: [String: Any] = ["pass": pass, "borrowed": borrowed, "entries": snapshot.count,
                "probes": probes.count, "hits": count, "elapsedMs": elapsed, "pid": getpid()]
            print("PATH_LOOKUP_STAGE " + String(data: try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), encoding: .utf8)!)
            fflush(stdout)
        }
        withExtendedLifetime(loaded) {}
    }
}
