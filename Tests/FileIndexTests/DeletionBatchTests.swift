import XCTest
import Foundation
import Darwin
@testable import FileIndex

final class DeletionBatchTests: XCTestCase {
    func testSelectionIsBoundedDeterministicAndDoesNotSplitMixedWork() throws {
        let paths = Set((0..<300).map { "/fixture/item-\($0)" })
        let batch = try XCTUnwrap(deletionBatch(paths, missing: { _ in true }))
        XCTAssertEqual(batch.count, 128)
        XCTAssertTrue(batch.isSubset(of: paths))
        XCTAssertEqual(batch, deletionBatch(paths, missing: { _ in true }))
        XCTAssertNil(deletionBatch(paths, missing: { $0 != "/fixture/item-99" }))
        XCTAssertNil(deletionBatch(paths, maximum: 0, missing: { _ in true }))
    }
    func testAncestorScopesCoverChildrenWithoutRedundantBatches() {
        var paths = Set((0..<300).map { "/fixture/batch/item-\($0)" })
        paths.insert("/fixture/batch")
        XCTAssertNil(deletionBatch(paths, missing: { _ in true }))
    }
    func testOnlyMissingPathsQualifyIncludingDanglingSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-deletion-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("present")
        try Data().write(to: file)
        let link = dir.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: dir.appendingPathComponent("missing").path)
        XCTAssertFalse(isConfirmedMissing(dir.path))
        XCTAssertFalse(isConfirmedMissing(file.path))
        XCTAssertFalse(isConfirmedMissing(link.path))
        XCTAssertTrue(isConfirmedMissing(dir.appendingPathComponent("missing").path))
        XCTAssertTrue(isConfirmedMissing(file.appendingPathComponent("child").path))
        let blocked = dir.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(blocked.path, 0), 0)
        defer { _ = chmod(blocked.path, 0o700) }
        XCTAssertFalse(isConfirmedMissing(blocked.appendingPathComponent("child").path),
            "permission denied is not evidence of deletion")
    }
}
