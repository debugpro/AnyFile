import XCTest
@testable import FileIndex

final class PagedIdentityMapTests: XCTestCase {
    func testSparseExtremesDensePromotionDemotionAndRetainedCopies() {
        var map = PagedIdentityMap()
        for id in UInt64(256)..<512 { map[id] = id + 1 }
        map[UInt64.max] = UInt64.max
        XCTAssertEqual(map.count, 257); XCTAssertEqual(map.densePages, 1)
        let full = map
        for id in UInt64(256)..<480 { map[id] = nil }
        XCTAssertEqual(map.densePages, 0); XCTAssertEqual(map.count, 33)
        let sparse = map
        for id in UInt64(256)..<512 { map[id] = id + 2 }
        for id in UInt64(256)..<512 {
            XCTAssertEqual(full[id], id + 1)
            XCTAssertEqual(sparse[id], id < 480 ? nil : id + 1)
            map[id] = nil
        }
        map[UInt64.max] = nil
        XCTAssertEqual(map.count, 0); XCTAssertEqual(map.allocatedPages, 0)
        XCTAssertEqual(full[UInt64.max], UInt64.max)
        // Large, non-contiguous IDs allocate sparse entries, never dense pages.
        for i in UInt64(1)...1000 { map[i << 40] = i }
        XCTAssertEqual(map.allocatedPages, 1000); XCTAssertEqual(map.densePages, 0)
        var keys: [UInt64] = []
        map.forEach { key, value in keys.append(key); XCTAssertEqual(value, key >> 40) }
        XCTAssertEqual(keys, (UInt64(1)...1000).map { $0 << 40 })
    }

    func testMixedUpdatesAgainstDictionaryWithOldGenerations() {
        var map = PagedIdentityMap(), expected: [UInt64: UInt64] = [:]
        var held: [(PagedIdentityMap, [UInt64: UInt64])] = []
        var random: UInt64 = 91
        for step in 0..<24000 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            let id = (random >> 32 & 4095) + 1
            let value = random & 3 == 0 ? nil : UInt64(step + 1)
            map[id] = value; expected[id] = value
            if step % 3000 == 0 { held.append((map, expected)) }
        }
        held.append((map, expected))
        for (copy, reference) in held {
            XCTAssertEqual(copy.count, reference.count)
            for id in UInt64(1)...4096 { XCTAssertEqual(copy[id], reference[id]) }
            var keys: [UInt64] = []
            copy.forEach { id, value in keys.append(id); XCTAssertEqual(value, reference[id]) }
            XCTAssertEqual(keys, reference.keys.sorted())
        }
    }
}
