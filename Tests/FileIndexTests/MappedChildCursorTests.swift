import XCTest
@testable import FileIndex

final class MappedChildCursorTests: XCTestCase {
    private func flags(_ count: Int, _ parents: [Int]) -> [UInt64] {
        var values = [UInt64](repeating: 0, count: (count + 1 + 63) / 64)
        for parent in parents { values[parent >> 6] |= UInt64(1) << (parent & 63) }
        return values
    }
    func testSparseAndDenseOffsetsPositionsAndCOWMatch() throws {
        let count = 10_000, parents = [0, 1, 63, 64, 65, 127, 128, 9999]
        var sparse = try MappedChildCursors(rowCount: count, parentFlags: flags(count, parents))
        var dense = try MappedChildCursors(rowCount: count)
        XCTAssertTrue(sparse.usesSparseStorage)
        XCTAssertLessThan(sparse.storageBytes, dense.storageBytes / 8)
        var reference = [UInt32](repeating: 0, count: count + 1)
        for row in 0..<count {
            let parent = parents[row % parents.count]
            try sparse.increment(parent: parent); try dense.increment(parent: parent)
            reference[parent] += 1
        }
        let old = sparse
        var a: [UInt32] = [], b: [UInt32] = [], expected: [UInt32] = []
        var running: UInt32 = 0
        for amount in reference { expected.append(running); running += amount }
        expected.append(running)
        try sparse.writeOffsets { a.append($0) }; try dense.writeOffsets { b.append($0) }
        XCTAssertEqual(a, expected); XCTAssertEqual(b, expected)
        for row in 0..<count {
            let parent = parents[row % parents.count]
            let position = try sparse.take(parent: parent)
            XCTAssertEqual(position, try dense.take(parent: parent))
        }
        var retained = old, oldOffsets: [UInt32] = []
        try retained.writeOffsets { oldOffsets.append($0) }
        XCTAssertEqual(oldOffsets, expected, "Mutating a later cursor must preserve the previous value")
    }
    func testDenseInventoryFallbackAndEmptyRoot() throws {
        let count = 255
        let all = flags(count, Array(0...count))
        let dense = try MappedChildCursors(rowCount: count, parentFlags: all)
        XCTAssertFalse(dense.usesSparseStorage)
        XCTAssertEqual(dense.storageBytes, (count + 1) * 4)
        var empty = try MappedChildCursors(rowCount: 0, parentFlags: [1])
        var offsets: [UInt32] = []
        try empty.writeOffsets { offsets.append($0) }
        XCTAssertEqual(offsets, [0, 0])
        XCTAssertThrowsError(try empty.take(parent: 0))
    }
    func testInvalidInventoryParentsCountsAndInterruptedOffsetsFailClosed() throws {
        XCTAssertThrowsError(try MappedChildCursors(rowCount: -1))
        XCTAssertThrowsError(try MappedChildCursors(rowCount: Int(UInt32.max)))
        XCTAssertThrowsError(try MappedChildCursors(rowCount: 64, parentFlags: [1]))
        XCTAssertThrowsError(try MappedChildCursors(rowCount: 64, parentFlags: [0, 0]))
        XCTAssertThrowsError(try MappedChildCursors(rowCount: 64, parentFlags: [1, 2]))
        var sparse = try MappedChildCursors(rowCount: 1000, parentFlags: flags(1000, [0, 64]))
        XCTAssertThrowsError(try sparse.take(parent: 0))
        XCTAssertThrowsError(try sparse.increment(parent: 63))
        XCTAssertThrowsError(try sparse.increment(parent: -1))
        XCTAssertThrowsError(try sparse.increment(parent: 1001))
        for _ in 0..<1000 { try sparse.increment(parent: 64) }
        struct Interrupted: Error {}
        XCTAssertThrowsError(try sparse.writeOffsets { _ in throw Interrupted() })
        XCTAssertThrowsError(try sparse.increment(parent: 64))
        XCTAssertThrowsError(try sparse.writeOffsets { _ in })
        XCTAssertThrowsError(try sparse.take(parent: 64))
        var incomplete = try MappedChildCursors(rowCount: 2)
        try incomplete.increment(parent: 0)
        XCTAssertThrowsError(try incomplete.writeOffsets { _ in })
        XCTAssertThrowsError(try incomplete.take(parent: 0))
    }
}
