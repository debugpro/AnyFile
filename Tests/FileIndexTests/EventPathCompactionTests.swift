import XCTest
@testable import FileIndex

final class EventPathCompactionTests: XCTestCase {
    func testNestedBurstKeepsEveryPathCoveredWithinBudget() throws {
        let paths = Set((0..<9000).map { "/root/batch/dir-\($0 / 100)/item-\($0)" })
        let scopes = try XCTUnwrap(compactEventPaths(paths, root: "/root"))
        XCTAssertLessThanOrEqual(scopes.count, 4096)
        XCTAssertFalse(scopes.contains("/root"))
        for path in paths { XCTAssertTrue(scopes.contains { path == $0 || path.hasPrefix($0 + "/") }) }
    }
    func testRootLevelOverflowStillRequiresFullRepair() {
        XCTAssertNil(compactEventPaths(Set((0..<5000).map { "/root/item-\($0)" }), root: "/root"))
    }
    func testSmallBatchPreservesExactScopesAndComponentBoundaries() {
        let paths: Set<String> = ["/root/a/file", "/root/ab/file"]
        XCTAssertEqual(compactEventPaths(paths, root: "/root"), paths)
    }
}
