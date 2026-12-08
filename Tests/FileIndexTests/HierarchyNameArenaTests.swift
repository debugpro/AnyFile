import XCTest
@testable import FileIndex

final class HierarchyNameArenaTests: XCTestCase {
    func testBorrowedSlicesKeepStorageAliveAndMutationsPreserveSnapshots() {
        var names = HierarchyNameArena()
        names.append(contentsOf: "é/报告/e\u{301}".utf8)
        let original = Array(names), snapshot = names
        let slice = names[1..<names.count]
        names.append(contentsOf: slice)
        XCTAssertEqual(Array(snapshot), original)
        XCTAssertEqual(Array(slice), Array(original.dropFirst()))
        XCTAssertEqual(Array(names), original + Array(original.dropFirst()))
        names = HierarchyNameArena()
        XCTAssertEqual(Array(slice), Array(original.dropFirst()))
        var detached = snapshot
        detached.reserveCapacity(4096)
        detached.append(contentsOf: [0, 255])
        XCTAssertEqual(Array(snapshot), original)
        XCTAssertEqual(Array(detached.suffix(2)), [0, 255])
    }
    func testFullPagePayloadFitsEightKiBWithoutArrayHeaderPadding() {
        var arena = HierarchyNameArena()
        for _ in 0..<256 { arena.append(contentsOf: [UInt8](repeating: 97, count: 32)) }
        let snapshot = arena
        arena.trimCapacity()
        XCTAssertEqual(arena.count, 8192)
        XCTAssertEqual(arena.capacity, 8192, "A full 8KiB payload should not consume a third 4KiB allocation page")
        XCTAssertTrue(arena.allSatisfy { $0 == 97 })
        XCTAssertEqual(Array(snapshot), Array(arena))
        arena.append(contentsOf: "renamed".utf8)
        XCTAssertEqual(snapshot.count, 8192)
        XCTAssertEqual(String(decoding: arena.suffix(7), as: UTF8.self), "renamed")
    }
    func testVariableUnicodeAppendsReserveTrimAndRepeatedViewsMatchByteArray() {
        var arena = HierarchyNameArena(), expected: [UInt8] = []
        var snapshots: [(HierarchyNameArena, [UInt8])] = []
        for i in 0..<1000 {
            let bytes = Array((i % 2 == 0 ? "文件-e\u{301}-\(i)" : String(repeating: "x", count: i % 100 + 1)).utf8)
            arena.append(contentsOf: bytes); expected.append(contentsOf: bytes)
            if i % 127 == 0 { snapshots.append((arena, expected)); arena.reserveCapacity(arena.count + 91) }
            if i % 73 == 0 { arena.trimCapacity() }
        }
        XCTAssertEqual(Array(arena), expected)
        for (snapshot, bytes) in snapshots { XCTAssertEqual(Array(snapshot), bytes) }
        arena.withUnsafeBufferPointer { XCTAssertEqual(Array($0), expected) }
        arena = HierarchyNameArena()
        XCTAssertEqual(arena.count, 0); XCTAssertEqual(arena.capacity, 0)
    }
}
