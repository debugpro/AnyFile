import XCTest
import SearchCore

final class IndexedMatchesTests: XCTestCase {
    private func fixture(_ counts: [Int]) throws -> (SegmentedIndexSnapshot, [(Int, Int)]) {
        var segments: [IndexSnapshot] = [], expected: [(Int, Int)] = []
        for (segment, count) in counts.enumerated() {
            var builder = SnapshotBuilder()
            for row in 0..<count {
                // Empty 512-row blocks and tails exercise repeated prefix counts.
                let hit = (row / 512) % 3 != 1 && row % 7 != 0
                try builder.append(name: hit ? "needle-\(row).txt" : "other-\(row)", kind: 3)
                if hit { expected.append((segment, row)) }
            }
            segments.append(builder.finish())
        }
        return (SegmentedIndexSnapshot(segments: segments, token: SnapshotToken()), expected)
    }

    func testRankSelectSparseBitmapMaterializedAndEmptySegmentBoundaries() throws {
        let (snapshot, expected) = try fixture([0, 17, 4097, 0, 70001, 1, 0])
        for storage in [ResultStorage.adaptive, .array] {
            for chunkSize in [65, 4096, 65536] {
                let result = try SegmentedSearchEngine(configuration: .init(storage: storage, chunkSize: chunkSize, workers: 2))
                    .search(SearchRequest(literal: "needle", topK: 0), snapshot: snapshot)
                XCTAssertEqual(result.totalCount, expected.count)
                XCTAssertNil(result.location(atMatchIndex: -1)); XCTAssertNil(result.location(atMatchIndex: expected.count))
                for index in stride(from: 0, to: expected.count, by: 37) {
                    let actual = try XCTUnwrap(result.location(atMatchIndex: index))
                    XCTAssertEqual(actual.segment, expected[index].0); XCTAssertEqual(actual.row, expected[index].1)
                    XCTAssertEqual(result.matchIndex(segment: actual.segment, row: actual.row), index)
                }
                let last = try XCTUnwrap(result.location(atMatchIndex: expected.count - 1))
                XCTAssertEqual(last.segment, expected.last!.0); XCTAssertEqual(last.row, expected.last!.1)
                XCTAssertNil(result.matchIndex(segment: -1, row: 0))
                XCTAssertNil(result.matchIndex(segment: snapshot.segments.count, row: 0))
                for segment in snapshot.segments.indices {
                    XCTAssertNil(result.matchIndex(segment: segment, row: -1))
                    XCTAssertNil(result.matchIndex(segment: segment, row: snapshot.segments[segment].count))
                    if snapshot.segments[segment].count > 0 { XCTAssertNil(result.matchIndex(segment: segment, row: 0)) }
                }
                let ids = expected.map { UInt64(snapshot.starts[$0.0] + $0.1 + 1) }
                XCTAssertEqual(result.allEntryIDs(), ids)
            }
        }
    }

    func testUnrankedSelectionIsExactIndependentAndCancellable() throws {
        let (snapshot, expected) = try fixture([0, 4097, 0, 1025])
        var original: SegmentedResultHandle? = try SegmentedSearchEngine().search(SearchRequest(literal: "needle", topK: 0), snapshot: snapshot)
        weak var retired = original
        let selected = try original!.selectingMatches { segment, row in row % 97 == segment }
        let subset = expected.filter { $0.1 % 97 == $0.0 }
        XCTAssertTrue(selected.top.isEmpty)
        XCTAssertEqual(selected.allEntryIDs(), subset.map { UInt64(snapshot.starts[$0.0] + $0.1 + 1) })
        for (index, value) in subset.enumerated() {
            let location = try XCTUnwrap(selected.location(atMatchIndex: index))
            XCTAssertEqual(location.segment, value.0); XCTAssertEqual(location.row, value.1)
            XCTAssertEqual(selected.matchIndex(segment: value.0, row: value.1), index)
        }
        let empty = try original!.selectingMatches { _, _ in false }
        XCTAssertEqual(empty.totalCount, 0); XCTAssertNil(empty.location(atMatchIndex: 0))
        XCTAssertNil(empty.matchIndex(segment: 1, row: 1))
        let token = try CancellationToken(); token.cancel()
        XCTAssertThrowsError(try original!.selectingMatches(cancellation: token) { _, _ in true })
        let during = try CancellationToken(); var calls = 0
        XCTAssertThrowsError(try original!.selectingMatches(cancellation: during) { _, _ in
            calls += 1; if calls == 19 { during.cancel() }; return true
        })
        XCTAssertEqual(original!.totalCount, expected.count)
        original = nil; XCTAssertNil(retired, "A selected result must not retain its predecessor")
        XCTAssertEqual(selected.totalCount, subset.count)
    }
}
