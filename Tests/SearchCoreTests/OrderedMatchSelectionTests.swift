import XCTest
@testable import SearchCore

final class OrderedMatchSelectionTests: XCTestCase {
    private func snapshot(_ names: [String]) throws -> IndexSnapshot {
        var builder = SnapshotBuilder()
        for name in names { try builder.append(name: name) }
        return builder.finish()
    }
    func testCompletePermutationAcrossChunksRankPagingAndSourceLifetime() throws {
        let count = 70_000, pageSize = 3000
        let names = (0..<count).map { index -> String in
            switch index % 4 {
            case 0: return "Item\(index).txt"
            case 1: return "张三😀\(index)"
            case 2: return "e\u{301}.txt"
            default: return "tail-\(index).bin"
            }
        }
        let segments = try stride(from: 0, to: count, by: pageSize).map {
            try snapshot(Array(names[$0..<min(count, $0 + pageSize)]))
        }
        let segmented = SegmentedIndexSnapshot(segments: segments, token: SnapshotToken())
        let globals = (0..<count).map { $0 * 7919 % count }
        let order = globals.map { UInt32($0 / pageSize) << 12 | UInt32($0 % pageSize) }
        for query in ["", "item", "*.txt", "张三", "é.txt", "missing"] {
            var matches: SegmentedResultHandle? = try SegmentedSearchEngine().search(FilenamePattern(query), snapshot: segmented)
            let all = try SegmentedSearchEngine().search(FilenamePattern("*"), snapshot: segmented)
            let txt = try SegmentedSearchEngine().search(FilenamePattern("*.txt"), snapshot: segmented)
            XCTAssertTrue(try matches!.isSubset(of: all))
            XCTAssertEqual(try all.isSubset(of: matches!), matches!.totalCount == count)
            XCTAssertEqual(try matches!.isSubset(of: txt), query != "" && query != "张三")
            weak var retired = matches
            let selected = try matches!.selectingOrder(order)
            matches = nil; XCTAssertNil(retired, "The ordered subset must not pin its source query")
            let expected = globals.filter { row in
                let name = normalizedSearchKey(names[row])
                return query.isEmpty || (query == "*.txt" ? name.hasSuffix(".txt") : name.contains(query))
            }.map { UInt32($0 / pageSize) << 12 | UInt32($0 % pageSize) }
            XCTAssertEqual(selected.totalCount, expected.count)
            let cursor = selected.makeCursor(); var actual: [UInt32] = []
            while true { let page = cursor.next(limit: 127); if page.isEmpty { break }; actual += page }
            XCTAssertEqual(actual, expected)
            for index in [0, 126, 4095, 65535, expected.count - 1] where expected.indices.contains(index) {
                XCTAssertEqual(selected.coordinate(at: index), expected[index])
                XCTAssertEqual(selected.firstIndex(of: expected[index]), index)
            }
            XCTAssertNil(selected.coordinate(at: -1)); XCTAssertNil(selected.coordinate(at: expected.count))
            XCTAssertNil(selected.firstIndex(of: UInt32.max))
            XCTAssertLessThan(selected.retainedBytes, count * 5, "Dense output keeps bits rather than another full coordinate array")
        }
    }
    func testFragmentedLogicalPagesEmptyPagesInvalidCoordinatesAndCancellation() throws {
        let source = try snapshot(["a.txt", "中文😀", "b.txt", "tail"])
        let fragment = try IndexSnapshot.composing(sources: [source], addresses: [3, 0, 2, 1], kinds: [0, 0, 0, 0])
        let segments = SegmentedIndexSnapshot(segments: [try snapshot([]), fragment], token: SnapshotToken())
        let matches = try SegmentedSearchEngine().search(FilenamePattern("*.txt"), snapshot: segments)
        let order: [UInt32] = [1 << 12 | 3, 1 << 12 | 2, 1 << 12 | 1, 1 << 12]
        let selected = try matches.selectingOrder(order)
        XCTAssertEqual(selected.makeCursor().next(limit: 10), [1 << 12 | 2, 1 << 12 | 1])
        XCTAssertThrowsError(try matches.selectingOrder([0]))
        XCTAssertThrowsError(try matches.selectingOrder([2 << 12]))
        XCTAssertThrowsError(try matches.selectingOrder([1 << 12 | 4]))
        XCTAssertThrowsError(try matches.selectingOrder(order, rowBits: 0))
        let cancelled = try CancellationToken(); cancelled.cancel()
        XCTAssertThrowsError(try matches.selectingOrder(order, cancellation: cancelled))
        XCTAssertEqual(try matches.selectingOrder([]).totalCount, 0)
        let empty = SegmentedIndexSnapshot(segments: [], token: SnapshotToken())
        XCTAssertEqual(try SegmentedSearchEngine().search(FilenamePattern("*"), snapshot: empty).selectingOrder([]).totalCount, 0)
    }
    func testCoverageProofRejectsDifferentMembersWithEqualCounts() throws {
        let source = SegmentedIndexSnapshot(segments: [try snapshot(["a.txt", "b.txt", "c", "😀"])], token: SnapshotToken())
        let a = try SegmentedSearchEngine().search(FilenamePattern("a"), snapshot: source)
        let b = try SegmentedSearchEngine().search(FilenamePattern("b"), snapshot: source)
        let txt = try SegmentedSearchEngine().search(FilenamePattern("*.txt"), snapshot: source)
        XCTAssertEqual(a.totalCount, b.totalCount)
        XCTAssertFalse(try a.isSubset(of: b)); XCTAssertFalse(try b.isSubset(of: a))
        XCTAssertTrue(try a.isSubset(of: txt)); XCTAssertTrue(try b.isSubset(of: txt))
        let cancelled = try CancellationToken(); cancelled.cancel()
        XCTAssertThrowsError(try a.isSubset(of: txt, cancellation: cancelled))
        let unrelated = SegmentedIndexSnapshot(segments: source.segments, token: source.token)
        let sameNames = try SegmentedSearchEngine().search(FilenamePattern("a"), snapshot: unrelated)
        XCTAssertFalse(try a.isSubset(of: sameNames), "Identity of the immutable logical layout must also agree")
    }
}
