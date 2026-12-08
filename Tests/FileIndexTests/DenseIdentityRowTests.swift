import XCTest
@testable import FileIndex

final class DenseIdentityRowTests: XCTestCase {
    func testDenseInverseMatchesIndependentSortIncludingHighStableIDs() throws {
        for count in [1, 2, 63, 64, 65, 4097] {
            for minimum in [UInt64(1), UInt64.max - UInt64(count)] {
                // 37 is coprime to every fixture count, including 17*241.
                let values = (0..<count).map { minimum + UInt64(($0 * 37) % count) }
                let expected = values.indices.sorted { values[$0] < values[$1] }.map(UInt32.init)
                let actual = try DenseIdentityRows.make(count: count, minimum: minimum,
                    maximum: minimum + UInt64(count - 1), valueAt: { values[$0] })
                XCTAssertEqual(actual, expected)
            }
        }
    }
    func testGapsFallbackWithoutReadingAndForgedBoundsFailClosed() throws {
        var calls = 0
        XCTAssertNil(try DenseIdentityRows.make(count: 3, minimum: 10, maximum: 13) { _ in calls += 1; return 10 })
        XCTAssertNil(try DenseIdentityRows.make(count: 0, minimum: 0, maximum: 0) { _ in calls += 1; return 0 })
        XCTAssertEqual(calls, 0)
        XCTAssertThrowsError(try DenseIdentityRows.make(count: -1, minimum: 1, maximum: 1) { _ in 1 })
        XCTAssertThrowsError(try DenseIdentityRows.make(count: Int(UInt32.max), minimum: 1, maximum: .max) { _ in 1 })
        let invalid: [[UInt64]] = [[10, 10, 12], [9, 11, 12], [10, 11, 13]]
        for values in invalid {
            XCTAssertThrowsError(try DenseIdentityRows.make(count: 3, minimum: 10, maximum: 12) { values[$0] })
        }
    }
    func testLinearReadBudgetAndStagedReadFailureArePreserved() throws {
        let count = 8192
        var reads = [Int](repeating: 0, count: count)
        let result = try DenseIdentityRows.make(count: count, minimum: 100, maximum: UInt64(99 + count)) { row in
            reads[row] += 1
            return UInt64(100 + (row + 1) % count)
        }
        XCTAssertTrue(reads.allSatisfy { $0 == 1 })
        XCTAssertEqual(result?.first, UInt32(count - 1))
        XCTAssertEqual(result?.last, UInt32(count - 2))
        struct ReadFailure: Error {}
        var attempted: [Int] = []
        XCTAssertThrowsError(try DenseIdentityRows.make(count: 100, minimum: 1, maximum: 100) { row in
            attempted.append(row)
            if row == 17 { throw ReadFailure() }
            return UInt64(row + 1)
        }) { XCTAssertTrue($0 is ReadFailure) }
        XCTAssertEqual(attempted, Array(0...17))
    }
}
