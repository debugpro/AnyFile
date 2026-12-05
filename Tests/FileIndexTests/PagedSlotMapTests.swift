import XCTest
@testable import FileIndex

final class PagedSlotMapTests: XCTestCase {
    func testSparseBoundariesCopyIsolationAndPageReclamation() {
        var map = PagedSlotMap<String>(), reference: [UInt64: String] = [:]
        let keys: [UInt64] = [0, 1, 255, 256, 257, 511, 512, UInt64.max - 1, UInt64.max]
        for key in keys { map[key] = "value-\(key)"; reference[key] = map[key] }
        let held = map
        for key in keys {
            map[key] = "changed"
            XCTAssertEqual(held[key], reference[key])
            map[key] = nil
            XCTAssertNil(map[key]); XCTAssertEqual(held[key], reference[key])
        }
        XCTAssertEqual(map.allocatedPages, 0)
        map[256] = "reused"; XCTAssertEqual(map.allocatedPages, 1)
        XCTAssertEqual(held[256], reference[256])
    }

    func testMixedUpdatesMatchDictionaryAcrossRetainedSnapshots() {
        var map = PagedSlotMap<Int>(), reference: [UInt64: Int] = [:]
        var retained: [(PagedSlotMap<Int>, [UInt64: Int])] = []
        var random: UInt64 = 79
        for step in 0..<20000 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            let id = random >> 32 & 4095
            let value = random & 3 == 0 ? nil : step
            map[id] = value; reference[id] = value
            if step % 2000 == 0 { retained.append((map, reference)) }
        }
        retained.append((map, reference))
        for (snapshot, expected) in retained {
            for id in UInt64(0)..<4096 { XCTAssertEqual(snapshot[id], expected[id]) }
        }
    }
}
