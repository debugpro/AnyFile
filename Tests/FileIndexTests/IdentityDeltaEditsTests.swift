import XCTest
import Foundation
@testable import FileIndex

final class IdentityDeltaEditsTests: XCTestCase {
    private let root = "/fixture"
    private func paths() -> [String] {
        ["/fixture/a", "/fixture/b", "/fixture/é"] + (0..<5000).map { "/fixture/long-parent/报告-\($0).txt" }
    }
    private func batch(_ paths: [String]) -> ReferencedDeltaBatch {
        ReferencedDeltaBatch(sortedFullPaths: paths, entries: EntryTable(root: root))
    }
    private func forcedHash(_ path: String) -> UInt64 {
        ["/fixture/a", "/fixture/b", "/fixture/é", "/fixture/e\u{301}", "/fixture/absent"].contains(path)
            ? 0 : UInt64(bitPattern: Int64(path.hashValue))
    }
    func testPackedMembershipRemovalTombstonesAndSyntheticDeletionsMatchDictionary() throws {
        let paths = paths(), edits = try IdentityDeltaEdits(batch(paths), root: root, hash: forcedHash)
        XCTAssertTrue(edits.usesPackedStorage)
        XCTAssertLessThan(edits.packedStorageBytes, paths.count * 24)
        var reference = Dictionary(uniqueKeysWithValues: paths.enumerated().map { ($0.element, $0.offset) })
        for i in paths.indices { XCTAssertEqual(edits[paths[i]], reference[paths[i]]) }
        XCTAssertNil(edits[root + "/absent"])
        XCTAssertEqual(edits.removeValue(forKey: root + "/a"), reference.removeValue(forKey: root + "/a"))
        XCTAssertEqual(edits[root + "/b"], reference[root + "/b"], "removal must not break a collision chain")
        XCTAssertEqual(edits[root + "/e\u{301}"], reference[root + "/e\u{301}"])
        for i in stride(from: 1, to: paths.count, by: 3) {
            XCTAssertEqual(edits.removeValue(forKey: paths[i]), reference.removeValue(forKey: paths[i]))
            XCTAssertNil(edits[paths[i]])
            edits.insertSyntheticDeletion(at: paths[i]); reference[paths[i]] = -1
        }
        for i in 0..<100 {
            let path = root + "/new/synthetic-\(i)"
            edits.insertSyntheticDeletion(at: path); reference[path] = -1
        }
        XCTAssertEqual(edits.count, reference.count)
        XCTAssertEqual(Set(edits.keys), Set(reference.keys))
        for (path, value) in reference { XCTAssertEqual(edits[path], value) }
        for path in reference.keys { XCTAssertEqual(edits.removeValue(forKey: path), reference[path]) }
        XCTAssertEqual(edits.count, 0); XCTAssertTrue(edits.keys.isEmpty)
    }
    func testCanonicalDuplicateInvalidPathAndOrdinalZeroRemainChecked() throws {
        var paths = paths()
        paths.append(root + "/e\u{301}")
        XCTAssertThrowsError(try IdentityDeltaEdits(batch(paths), root: root, hash: forcedHash))
        paths = self.paths(); paths.append(root + "/../escape")
        XCTAssertThrowsError(try IdentityDeltaEdits(batch(paths), root: root))
        let valid = try IdentityDeltaEdits(batch(self.paths()), root: root)
        XCTAssertEqual(valid[root + "/a"], 0)
        XCTAssertEqual(valid.removeValue(forKey: root + "/a"), 0)
        XCTAssertNil(valid[root + "/a"])
    }
    func testSmallAndUnknownBatchUseDictionarySnapshot() throws {
        let small = try IdentityDeltaEdits(batch(Array(paths().prefix(12))), root: root)
        XCTAssertFalse(small.usesPackedStorage)
        let originalPaths = paths()
        let array = originalPaths.map { DeltaChange(relativePath: String($0.dropFirst(root.count + 1)), entry: nil) }
        let unknown = try IdentityDeltaEdits(array, root: root)
        XCTAssertFalse(unknown.usesPackedStorage)
        XCTAssertEqual(unknown.count, array.count)
        for i in array.indices { XCTAssertEqual(unknown[originalPaths[i]], i) }
    }
}
