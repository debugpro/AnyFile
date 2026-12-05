import XCTest
import SearchCore
import BenchmarkSupport

final class SegmentedSearchTests: XCTestCase {
    func segmented(_ flat: IndexSnapshot, sizes: [Int]) throws -> SegmentedIndexSnapshot {
        var segments: [IndexSnapshot] = [], row = 0, index = 0
        while row < flat.count {
            var builder = SnapshotBuilder()
            let size = sizes[index % sizes.count]
            for current in row..<min(flat.count, row + size) { try builder.append(name: flat.name(at: current), kind: flat.kind(at: current)) }
            segments.append(builder.finish()); row += size; index += 1
        }
        segments.insert(SnapshotBuilder().finish(), at: 0)
        segments.append(SnapshotBuilder().finish())
        return SegmentedIndexSnapshot(segments: segments, token: flat.token)
    }
    func check(_ flat: IndexSnapshot, queries: [String]) throws {
        let snapshot = try segmented(flat, sizes: [1, 63, 257, 4096])
        for query in queries {
            for top in [0, 1, 100, 10_000] {
                for kind in [nil, UInt8(4)] {
                    let request = try SearchRequest(literal: query, kind: kind, topK: top)
                    let expected = ReferenceEngine.search(request, snapshot: flat)
                    for kernel in [KernelMode.scalar, .simd] {
                        let result = try SegmentedSearchEngine(configuration: .init(kernel: kernel, workers: 4)).search(request, snapshot: snapshot)
                        XCTAssertEqual(result.allEntryIDs(), expected.ids)
                        XCTAssertEqual(result.top, expected.top)
                        XCTAssertEqual(result.totalCount, expected.ids.count)
                        XCTAssertEqual(result.snapshotToken, flat.token)
                        XCTAssertFalse(result.contains(entryID: 0)); XCTAssertFalse(result.contains(entryID: UInt64(flat.count) + 1))
                        for id in expected.ids { XCTAssertTrue(result.contains(entryID: id)) }
                    }
                }
            }
        }
    }
    func testExactGlobalCountsTopKAndUnicodeAcrossIrregularPages() throws {
        try check(Corpora.semantic().snapshot, queries: ["", "needle", "café", "文档", "👨‍👩‍👧‍👦", "bc", "no-match"])
        for density in [0, 1, 50, 99, 100] {
            try check(Corpora.synthetic(count: 4300, hitPercent: density, seed: 29).snapshot, queries: ["needle"])
        }
    }
    func testEmptySegmentsCursorAndCancellation() throws {
        let empty = SegmentedIndexSnapshot(segments: [], token: SnapshotToken())
        XCTAssertEqual(try SegmentedSearchEngine().search(SearchRequest(literal: ""), snapshot: empty).totalCount, 0)
        let flat = try Corpora.synthetic(count: 9000, hitPercent: 50, seed: 5).snapshot
        let snapshot = try segmented(flat, sizes: [0, 64, 4096])
        let request = try SearchRequest(literal: "needle")
        let result = try SegmentedSearchEngine().search(request, snapshot: snapshot)
        let cursor = result.makeCursor(); var ids: [UInt64] = []
        XCTAssertTrue(cursor.next(limit: 0).isEmpty)
        while true { let page = cursor.next(limit: 37); if page.isEmpty { break }; ids += page }
        XCTAssertEqual(ids, ReferenceEngine.search(request, snapshot: flat).ids)
        XCTAssertTrue(cursor.next().isEmpty)
        let cancelled = try CancellationToken(); cancelled.cancel()
        XCTAssertThrowsError(try SegmentedSearchEngine().search(request, snapshot: snapshot, cancellation: cancelled))
        // A completed handle and cursor retain the original segment owners.
        XCTAssertEqual(result.top, ReferenceEngine.search(request, snapshot: flat).top)
    }
}
