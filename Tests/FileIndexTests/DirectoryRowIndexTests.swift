import XCTest
@testable import FileIndex

final class DirectoryRowIndexTests: XCTestCase {
    private func order(_ values: [UInt32]) -> BlockedNodeOrder {
        var order = BlockedNodeOrder()
        for value in values { order.append(value) }
        order.finish(); return order
    }
    func testRankMappingAcrossWordsAndBlocksMatchesIndependentRows() throws {
        let limit = 8195, directories: [UInt32] = [1, 63, 64, 65, 127, 128, 4095, 4096, 8192, 8194]
        var flags = [UInt64](repeating: 0, count: (limit + 63) / 64)
        for local in directories { flags[Int(local) >> 6] |= UInt64(1) << (Int(local) & 63) }
        let sequence = Array((UInt32(1)..<UInt32(limit)).reversed())
        let mapping = try DirectoryRowIndex(flags: flags, coordinateLimit: limit, order: order(sequence))
        flags[0] = 0
        let expected = Dictionary(uniqueKeysWithValues: sequence.enumerated().map { ($0.element, UInt32($0.offset)) })
        for local in UInt32(0)...UInt32(limit) {
            XCTAssertEqual(mapping[local], directories.contains(local) ? expected[local] : nil)
        }
        XCTAssertNil(mapping[UInt32.max])
        let empty = try DirectoryRowIndex(flags: [0], coordinateLimit: 1, order: order([]))
        XCTAssertNil(empty[0]); XCTAssertNil(empty[1]); XCTAssertEqual(empty.storageBytes, 0)
    }
    func testMalformedRootPaddingMissingAndDuplicateCoordinatesAreRejected() throws {
        XCTAssertThrowsError(try DirectoryRowIndex(flags: [], coordinateLimit: 1, order: order([])))
        XCTAssertThrowsError(try DirectoryRowIndex(flags: [1], coordinateLimit: 64, order: order([1])))
        XCTAssertThrowsError(try DirectoryRowIndex(flags: [0, UInt64(1) << 63], coordinateLimit: 65, order: order([64])))
        let flags = [UInt64(1) << 63]
        XCTAssertThrowsError(try DirectoryRowIndex(flags: flags, coordinateLimit: 64, order: order([1, 2])))
        XCTAssertThrowsError(try DirectoryRowIndex(flags: flags, coordinateLimit: 64, order: order([63, 63])))
        XCTAssertThrowsError(try DirectoryRowIndex(flags: flags, coordinateLimit: 64, order: order([0, 63])))
        XCTAssertThrowsError(try DirectoryRowIndex(flags: flags, coordinateLimit: 64, order: order([UInt32.max, 63])))
    }
}
