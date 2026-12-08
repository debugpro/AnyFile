import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

/// Opt-in benchmark on an already frozen mapped index. Both paths use exactly
/// the same immutable records/names; only the shared-base sorting proof differs.
/// Never writes an index or performs filesystem enumeration.
final class PathSortPerformanceTests: XCTestCase {
    private func mark(_ stage: String, _ fields: [String: Any] = [:]) {
        var value = fields; value["stage"] = stage; value["pid"] = getpid()
        print("PATH_SORT_STAGE " + String(data: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8)!)
        fflush(stdout)
    }

    func testFrozenMappedPathSortABBA() throws {
        guard let path = ProcessInfo.processInfo.environment["EM_PATH_SORT_FROZEN_DB"] else {
            throw XCTSkip("opt-in frozen mapped index benchmark")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        // Cooperate with all production writers for the entire read-only run.
        let descriptor = open(directory.appendingPathComponent("writer.lock").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw invalidIndex("missing frozen index writer lock") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { throw invalidIndex("frozen index has an active writer") }
        mark("begin")
        let loaded = try PersistentIndexStore(directory: directory).loadTree()
        let snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        let base = try XCTUnwrap(snapshot.canonicalBaseForPathSort)
        XCTAssertGreaterThan(snapshot.pages.count, 1)
        // A distinct validated base forces the exact general comparator. It
        // shares all backing columns and needs no full-path or key sidecar.
        let foreign = try BasePathColumns(root: base.root, validated: base.validated)
        var pages = snapshot.pages
        pages[0] = try FilePage(base: foreign, rows: 0..<pages[0].search.count, entries: pages[0].entries)
        let reference = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: pages,
            memoryUpdate: snapshot.memoryUpdate, identities: snapshot.identities)
        XCTAssertNil(reference.canonicalBaseForPathSort)
        mark("ready", ["entries": snapshot.count])
        for query in ["", "*e*", "*.txt"] {
            for ascending in [true, false] {
                var expected: [UInt64]?
                for (pass, fast) in [false, true, true, false].enumerated() {
                    let result = try BrowseResult(snapshot: fast ? snapshot : reference, status: ResidentStatus(),
                        query: query, sort: .path, ascending: ascending, selection: nil, cancellation: CancellationToken())
                    if let expected { XCTAssertEqual(Array(result.rows), expected, "all coordinates/order must agree") }
                    else { expected = Array(result.rows) }
                    // Full comparison is outside engine elapsedMs. It retains a
                    // reference result, intentionally exercising pinned queries.
                    mark("query", ["query": query, "ascending": ascending, "pass": pass,
                        "variant": fast ? "parentRank" : "general", "matches": result.rows.count,
                        "engineMs": result.elapsedMs])
                }
            }
        }
        mark("verified", ["entries": snapshot.count])
        withExtendedLifetime(loaded) {}
    }
}
