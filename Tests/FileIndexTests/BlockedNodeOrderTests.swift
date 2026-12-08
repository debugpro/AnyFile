import XCTest
@testable import FileIndex

final class BlockedNodeOrderTests: XCTestCase {
    func testEmptyRunsAndUInt32BoundaryValuesRoundTrip() {
        var order = BlockedNodeOrder()
        XCTAssertEqual(Array(order), [])
        var values = (0..<10000).map { UInt32($0 + 100) }
        values += [UInt32.max - 1, .max, 0, 1, 0, 0]
        for value in values { order.append(value) }
        order.finish()
        XCTAssertEqual(order.count, values.count)
        XCTAssertEqual(Array(order), values)
        XCTAssertEqual(Array(order), values)
        XCTAssertLessThan(order.storageBytes, values.count * 4)
    }
    func testDensePrefixDoesNotPreventLaterBlockCompression() {
        var values: [UInt32] = [], seed: UInt64 = 7
        for _ in 0..<(BlockedNodeOrder.blockSize * 2) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            values.append(UInt32(truncatingIfNeeded: seed >> 16))
        }
        values += (0..<(BlockedNodeOrder.blockSize * 3 + 19)).map { UInt32(100000 + $0) }
        var order = BlockedNodeOrder()
        for value in values { order.append(value) }
        order.finish()
        XCTAssertEqual(Array(order), values)
        XCTAssertLessThan(order.storageBytes, values.count * 3)
    }
    func testUnsealedTailAndRetainedIteratorsAreImmutable() {
        var order = BlockedNodeOrder()
        for i in 0..<500 { order.append(UInt32(i)) }
        let old = order
        var iterator = order.makeIterator()
        for i in 0..<100 { XCTAssertEqual(iterator.next(), UInt32(i)) }
        for i in 500..<10000 { order.append(UInt32(i)) }
        order.finish()
        XCTAssertEqual(Array(old), (0..<500).map(UInt32.init))
        var remaining: [UInt32] = []
        while let value = iterator.next() { remaining.append(value) }
        XCTAssertEqual(remaining, (100..<500).map(UInt32.init))
        var fork = order; fork.append(90000); fork.finish()
        XCTAssertEqual(Array(order), (0..<10000).map(UInt32.init))
        XCTAssertEqual(Array(fork), Array(order) + [90000])
    }
    func testMixedRandomRunsDuplicatesAndPartialBlocksMatchArray() {
        var seed: UInt64 = 123
        for round in 0..<16 {
            var values: [UInt32] = [], next = UInt32.max - 100
            for i in 0..<(BlockedNodeOrder.blockSize * 3 + round * 13 + 1) {
                seed = seed &* 2862933555777941757 &+ 3037000493
                if i % 256 < 192 { values.append(next); next &+= 1 }
                else { values.append(UInt32(truncatingIfNeeded: seed)) }
            }
            var order = BlockedNodeOrder()
            for value in values { order.append(value) }
            order.finish()
            XCTAssertEqual(Array(order), values)
            XCTAssertLessThanOrEqual(order.storageBytes, values.count * 4)
        }
    }
}
