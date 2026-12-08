import XCTest
import CSearchKernels
@testable import SearchCore

final class SnapshotFragmentsTests: XCTestCase {
    private func snapshot(_ names: [String]) throws -> IndexSnapshot {
        var builder = SnapshotBuilder()
        for (index, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(index % 5)) }
        return builder.finish()
    }

    func testBorrowedSlicesReturnLogicalHitsAndExactRankedPrefix() throws {
        let original = try snapshot(["unused", "File10.txt", "é.txt", "file2.txt", "", "中文😀", "tail"])
        let first = try original.slicing(rows: 1..<6)
        let second = try snapshot(["new.txt", "file2.txt", "file1.txt"])
        let addresses: [UInt32] = [2, 1 << 16 | 2, 0, 1 << 16, 4, 1]
        let fragments = try SnapshotFragments(sources: [first, second], addresses: addresses)
        var builder = SnapshotBuilder()
        var kinds: [UInt8] = []
        for row in 0..<fragments.count {
            let resolved = fragments.resolve(row), kind = UInt8((row + 2) % 5)
            try builder.append(copying: resolved.source, row: resolved.row, kind: kind)
            kinds.append(kind)
        }
        let flat = builder.finish()
        for query in ["", "file", "txt", "é", "中文", "missing"] {
            for kind: Int32 in [-1, 0, 3, 4] {
                let request = try SearchRequest(literal: query, kind: kind < 0 ? nil : UInt8(kind), topK: 3)
                let expected = try CompactSearchEngine().search(request, snapshot: flat)
                let needle = Array(normalizedSearchKey(query).utf8)
                for materialized: Int32 in [0, 1] {
                    let chunk = fragments.withSearchFragments { sources in
                        kinds.withUnsafeBufferPointer { kinds in
                            needle.withUnsafeBufferPointer { needle in
                                em_search_fragments(sources.baseAddress, sources.count, kinds.baseAddress,
                                    0, UInt32(fragments.count), needle.baseAddress, needle.count, kind, 3, 1, materialized, nil, nil)
                            }
                        }
                    }
                    let value = try XCTUnwrap(chunk)
                    defer { em_chunk_destroy(value) }
                    XCTAssertEqual(value.pointee.status, 0)
                    XCTAssertEqual(Int(value.pointee.count), expected.totalCount)
                    for row in 0..<fragments.count {
                        XCTAssertEqual(em_chunk_contains(value, UInt32(row)) != 0, expected.contains(entryID: UInt64(row + 1)))
                    }
                    let top = (0..<value.pointee.top_count).map { index in
                        let hit = value.pointee.top![index]
                        return RankedHit(entryID: UInt64(hit.row) + 1, rank: hit.rank)
                    }
                    XCTAssertEqual(top, expected.top)
                }
            }
        }
    }

    func testBoundsDuplicatesPruningAndScopedBorrowFailure() throws {
        let source = try snapshot(["a", "b"])
        XCTAssertThrowsError(try SnapshotFragments(sources: [source], addresses: [2]))
        XCTAssertThrowsError(try SnapshotFragments(sources: [source], addresses: [1 << 16]))
        XCTAssertThrowsError(try SnapshotFragments(sources: [source], addresses: [1, 1]))
        XCTAssertThrowsError(try SnapshotFragments(sources: Array(repeating: source, count: 17), addresses: []))
        XCTAssertThrowsError(try SnapshotFragments(sources: [source], addresses: Array(repeating: 0, count: 65536)))
        var unused: IndexSnapshot? = try snapshot(["unused"])
        weak var lifetime = unused
        let selected = try SnapshotFragments(sources: [unused!, source], addresses: [1 << 16 | 1])
        unused = nil
        XCTAssertNil(lifetime, "An unused source must not retain an older arena")
        XCTAssertEqual(selected.sources.count, 1)
        XCTAssertEqual(selected.resolve(0).source.name(at: selected.resolve(0).row), "b")
        enum Stop: Error { case expected }
        XCTAssertThrowsError(try selected.withSearchFragments { _ -> Void in throw Stop.expected })
        selected.withSearchFragments { pointers in
            XCTAssertEqual(pointers.count, 1)
            XCTAssertEqual(pointers[0].logical_rows![0], UInt16.max)
            XCTAssertEqual(pointers[0].logical_rows![1], 0)
        }
        let empty = try SnapshotFragments(sources: [source], addresses: [])
        XCTAssertTrue(empty.sources.isEmpty)
        empty.withSearchFragments { XCTAssertTrue($0.isEmpty) }
    }
}
