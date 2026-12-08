import XCTest
import Foundation
@testable import FileIndex

final class CoordinatePathCacheTests: XCTestCase {
    func testHitsCollisionsByteBudgetAndOversizedPaths() {
        let cache = CoordinatePathCache(slots: 2, maximumBytes: 8)
        var built = 0
        func read(_ key: Int, _ value: String) -> String {
            cache.value(at: key) { built += 1; return value }
        }
        XCTAssertEqual(read(0, "é"), "é")
        XCTAssertEqual(read(0, "unused"), "é")
        XCTAssertEqual(built, 1)
        XCTAssertEqual(cache.retainedUTF8Bytes, 2)
        XCTAssertEqual(read(2, "e\u{301}"), "e\u{301}")
        XCTAssertEqual(cache.retainedUTF8Bytes, 3)
        XCTAssertEqual(read(1, "123456"), "123456")
        XCTAssertEqual(cache.retainedUTF8Bytes, 6, "budget eviction releases other slots")
        XCTAssertEqual(read(3, String(repeating: "长", count: 10)), String(repeating: "长", count: 10))
        XCTAssertEqual(cache.retainedUTF8Bytes, 6, "oversized temporary paths are never retained")
        XCTAssertEqual(read(0, "ok"), "ok")
        XCTAssertLessThanOrEqual(cache.retainedUTF8Bytes, 8)
    }
    func testConcurrentCollidingReadsNeverReturnAnotherCoordinate() {
        let cache = CoordinatePathCache(slots: 4, maximumBytes: 64)
        let lock = NSLock()
        var wrong = 0
        DispatchQueue.concurrentPerform(iterations: 512) { index in
            let key = index % 31, expected = "路径-\(key)"
            let value = cache.value(at: key) { expected }
            if !value.utf8.elementsEqual(expected.utf8) { lock.lock(); wrong += 1; lock.unlock() }
        }
        XCTAssertEqual(wrong, 0)
        XCTAssertLessThanOrEqual(cache.retainedUTF8Bytes, 64)
    }
}
