import XCTest
@testable import SearchCore

final class ComposedSnapshotTests: XCTestCase {
    private func make(_ names: [String]) throws -> IndexSnapshot {
        var builder = SnapshotBuilder()
        for (row, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(row % 5)) }
        return builder.finish()
    }
    private func fixture() throws -> (IndexSnapshot, IndexSnapshot) {
        let original = try make((0..<200).map { "Cafe\u{301}-中文-file\($0).txt" } + ["", "é", "e\u{301}", "😀.txt"])
        let source = try original.slicing(rows: 3..<original.count)
        let inserted = try make(["file1.txt", "file01.txt", "file10.txt", "张三.txt", "😀.txt", "", "é"])
        var addresses: [UInt32] = [], kinds: [UInt8] = []
        for row in stride(from: source.count - 1, through: 0, by: -1) where row % 5 != 0 {
            addresses.append(UInt32(row)); kinds.append(UInt8((row + 1) % 5))
        }
        for row in 0..<inserted.count {
            addresses.insert(UInt32(1 << 16) | UInt32(row), at: row * 2)
            kinds.insert(UInt8((row + 3) % 5), at: row * 2)
        }
        let composite = try IndexSnapshot.composing(sources: [source, inserted], addresses: addresses, kinds: kinds)
        var expected = SnapshotBuilder()
        for (row, address) in addresses.enumerated() {
            try expected.append(copying: address >> 16 == 0 ? source : inserted, row: Int(address & 0xffff), kind: kinds[row])
        }
        XCTAssertNotNil(composite.fragments)
        return (composite, expected.finish())
    }

    func testComposedQueriesPatternsSortsSlicesAndArchiveMatchOwnedReference() throws {
        let (source, expected) = try fixture()
        XCTAssertEqual(source.archiveColumns(), expected.archiveColumns())
        XCTAssertEqual(source.columnBytes, expected.columnBytes)
        XCTAssertFalse(source.hasName(utf8: UnsafeBufferPointer(start: nil, count: 0), at: -1))
        for row in 0..<source.count {
            XCTAssertEqual(Array(source.name(at: row).utf8), Array(expected.name(at: row).utf8))
            XCTAssertEqual(source.key(at: row), expected.key(at: row))
            XCTAssertEqual(source.kind(at: row), expected.kind(at: row))
            XCTAssertEqual(source.naturalNamePrefix(at: row), expected.naturalNamePrefix(at: row))
            let bytes = Array(expected.name(at: row).utf8)
            bytes.withUnsafeBufferPointer { value in
                XCTAssertTrue(source.hasName(utf8: value, at: row))
                XCTAssertEqual(source.compareOriginalName(at: row, utf8: value), 0)
            }
            for query in ["", "*", "*张三*.txt", "?.txt", "*é*", "file?*.txt", "*中文*", "missing"] {
                let pattern = FilenamePattern(query)
                XCTAssertEqual(pattern.matches(snapshot: source, row: row), pattern.matches(snapshot: expected, row: row))
            }
            for other in 0..<source.count {
                XCTAssertEqual(source.compareName(at: row, to: source, row: other),
                    expected.compareName(at: row, to: expected, row: other))
            }
        }
        for kernel in [KernelMode.scalar, .simd] {
            for storage in [ResultStorage.array, .adaptive] {
                let engine = CompactSearchEngine(configuration: .init(kernel: kernel, storage: storage, chunkSize: 64, workers: 2))
                for literal in ["", "file", "中文", "é", "😀", "not-present"] {
                    for kind: UInt8? in [nil, 0, 3] {
                        let request = try SearchRequest(literal: literal, kind: kind, topK: 25)
                        let actual = try engine.search(request, snapshot: source)
                        let reference = try engine.search(request, snapshot: expected)
                        XCTAssertEqual(actual.allEntryIDs(), reference.allEntryIDs())
                        XCTAssertEqual(actual.top, reference.top)
                        for id in 1...UInt64(source.count) { XCTAssertEqual(actual.contains(entryID: id), reference.contains(entryID: id)) }
                    }
                }
            }
        }
        let cancel = try CancellationToken(); cancel.cancel()
        XCTAssertThrowsError(try CompactSearchEngine().search(SearchRequest(literal: "missing"), snapshot: source, cancellation: cancel))
        for range in [0..<0, 0..<source.count, 1..<37, 39..<source.count] {
            XCTAssertEqual(try source.slicing(rows: range).archiveColumns(), try expected.slicing(rows: range).archiveColumns())
        }
        XCTAssertEqual(try source.selecting(rows: [9, 1, 9, 0]).archiveColumns(), try expected.selecting(rows: [9, 1, 9, 0]).archiveColumns())
    }

    func testCompositionsFlattenHistoryAndBoundDeadOwnedStorage() throws {
        var first: IndexSnapshot? = try fixture().0
        weak var released = first
        let second = try IndexSnapshot.composing(sources: [first!], addresses: (0..<first!.count).map(UInt32.init),
            kinds: (0..<first!.count).map { first!.kind(at: $0) })
        first = nil
        XCTAssertNil(released, "The new page must borrow flat columns, not retain an older composed page")
        XCTAssertNotNil(second.fragments)
        XCTAssertTrue(second.fragments!.sources.allSatisfy { $0.fragments == nil })
        let duplicate = try IndexSnapshot.composing(sources: [second], addresses: [0, 0], kinds: [1, 4])
        XCTAssertNil(duplicate.fragments)
        XCTAssertEqual(duplicate.name(at: 0), duplicate.name(at: 1))
        XCTAssertEqual(duplicate.kind(at: 0), 1); XCTAssertEqual(duplicate.kind(at: 1), 4)
        var large: IndexSnapshot? = try make((0..<1000).map { "\(String(repeating: "a", count: 200))-\($0)" })
        weak var retired = large
        let small = try IndexSnapshot.composing(sources: [large!], addresses: [17], kinds: [3])
        large = nil
        XCTAssertNil(small.fragments, "A tiny selection must not pin a large owned arena")
        XCTAssertNil(retired)
        let emptyNames = try make(Array(repeating: "", count: 20_000))
        var emptySlice: IndexSnapshot? = try emptyNames.slicing(rows: 20..<21)
        weak var retiredSlice = emptySlice
        let tiny = try IndexSnapshot.composing(sources: [emptySlice!], addresses: [0], kinds: [3])
        emptySlice = nil
        XCTAssertNil(tiny.fragments, "Even empty names must not hide large owned offset/kind backing arrays")
        XCTAssertNil(retiredSlice)
        var reservedOffsets: [UInt32] = [0, 0]
        reservedOffsets.reserveCapacity(100_000)
        var reserved: IndexSnapshot? = try IndexSnapshot.validatedColumns(originalBytes: ImmutableColumn([]),
            originalOffsets: ImmutableColumn(reservedOffsets), keys: ImmutableColumn([0]),
            offsets: ImmutableColumn(reservedOffsets), kinds: ImmutableColumn([3]), token: SnapshotToken())
        weak var retiredReserved = reserved
        let compact = try IndexSnapshot.composing(sources: [reserved!], addresses: [0], kinds: [3])
        reserved = nil
        XCTAssertNil(compact.fragments, "Unused reserved capacity is retained storage too")
        XCTAssertNil(retiredReserved)
        var current = second
        for index in 0..<40 {
            let fresh = try make(["new-\(index)"])
            let rows = (0..<current.count).map(UInt32.init) + [UInt32(1 << 16)]
            current = try IndexSnapshot.composing(sources: [current, fresh], addresses: rows, kinds: Array(repeating: 3, count: rows.count))
            XCTAssertLessThanOrEqual(current.fragments?.sources.count ?? 0, 16)
            XCTAssertTrue(current.fragments?.sources.allSatisfy { $0.fragments == nil } ?? true)
        }
        XCTAssertEqual(current.count, second.count + 40)
        XCTAssertEqual(current.name(at: current.count - 1), "new-39")
        XCTAssertThrowsError(try IndexSnapshot.composing(sources: [second], addresses: [0], kinds: []))
        XCTAssertThrowsError(try IndexSnapshot.composing(sources: [second], addresses: [1 << 16], kinds: [0]))
        XCTAssertThrowsError(try IndexSnapshot.composing(sources: [second], addresses: [UInt32(second.count)], kinds: [0]))
    }

    func testStreamedCompositeColumnsMatchReferenceIncludingFailurePropagation() throws {
        let (source, _) = try fixture()
        let pages = [try source.slicing(rows: 0..<73), try source.slicing(rows: 73..<source.count)]
        let stream = try ColumnArchiveStream(segments: pages)
        var bytes = Data()
        try stream.write { bytes.append(contentsOf: $0) }
        XCTAssertEqual(bytes, source.archiveColumns())
        XCTAssertEqual(stream.byteCount, bytes.count)
        let restored = try IndexSnapshot.restoreColumns(bytes, token: source.token)
        XCTAssertEqual(restored.archiveColumns(), source.archiveColumns())
        enum Stop: Error { case expected }
        var count = 0
        XCTAssertThrowsError(try stream.write { _ in count += 1; if count == 7 { throw Stop.expected } })
        XCTAssertEqual(count, 7)
    }
}
