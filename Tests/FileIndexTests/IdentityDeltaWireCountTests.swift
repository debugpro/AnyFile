import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class IdentityDeltaWireCountTests: XCTestCase {
    private func entry(_ inode: UInt64, observed: Bool) -> TreeEntry {
        let metadata = EntryMetadata(device: 1, inode: inode, size: 7,
            modificationSeconds: 8, modificationNanoseconds: 9, mode: 0o100644)
        let observation = observed ? EntryObservation(object: ObjectObservation(device: 1, inode: inode,
            birthSeconds: 10, birthNanoseconds: 11, generation: 12, type: 0o100000), links: 1) : nil
        return TreeEntry(kind: 3, metadata: metadata, observation: observation)
    }
    private func expected<C: DeltaBatch>(_ edits: IdentityDeltaEdits<C>, changes: C, prefixBytes: Int) -> Int {
        var total = 0
        edits.forEachSorted { path, ordinal in
            let row = ordinal < 0 ? nil : changes.entry(at: ordinal)
            total += path.utf8.count - prefixBytes + (row.map { $0.observation == nil ? 67 : 89 } ?? 17)
        }
        return total
    }
    func testScalarUsesStoredUnicodeSpellingAcrossTombstonesSyntheticAliasesAndTailBits() throws {
        for root in ["/", "/fixture"] {
            let prefix = root == "/" ? "/" : root + "/"
            var paths = (0..<4096).map { prefix + String(format: "row-%05d", $0) }
            paths += [prefix + "a", prefix + "b", prefix + "é"]
            paths.sort(by: recoveryPathPrecedes)
            var entries = EntryTable(root: root)
            for (index, path) in paths.enumerated() where index % 4 != 0 {
                entries[path] = entry(UInt64(index + 1), observed: index % 3 != 0)
            }
            let changes = ReferencedDeltaBatch(sortedFullPaths: paths, entries: entries)
            let collision = Set([prefix + "a", prefix + "b", prefix + "é", prefix + "absent"])
            let edits = try IdentityDeltaEdits(changes, root: root, countWireBytes: true,
                hash: { collision.contains($0) ? 0 : UInt64(bitPattern: Int64($0.hashValue)) })
            XCTAssertTrue(edits.streamsOriginalPaths)
            XCTAssertEqual(edits.ordinaryWireByteCount, expected(edits, changes: changes, prefixBytes: prefix.utf8.count))
            for path in [prefix + "a", prefix + "b", prefix + "e\u{301}"] {
                XCTAssertNotNil(edits.removeValue(forKey: path))
                XCTAssertEqual(edits.ordinaryWireByteCount, expected(edits, changes: changes, prefixBytes: prefix.utf8.count))
            }
            // The original composed key is gone; synthesize the longer spelling
            // then remove via the shorter alias. The stored key must be charged.
            edits.insertSyntheticDeletion(at: prefix + "e\u{301}")
            XCTAssertEqual(edits.ordinaryWireByteCount, expected(edits, changes: changes, prefixBytes: prefix.utf8.count))
            XCTAssertEqual(edits.removeValue(forKey: prefix + "é"), -1)
            edits.insertSyntheticDeletion(at: prefix + "é")
            XCTAssertEqual(edits.removeValue(forKey: prefix + "e\u{301}"), -1)
            for index in [0, 63, 64, 127, 128, 4095, 4096, paths.count - 1] {
                edits.removeValue(forKey: paths[index])
                XCTAssertEqual(edits.ordinaryWireByteCount, expected(edits, changes: changes, prefixBytes: prefix.utf8.count))
            }
            XCTAssertNil(edits[prefix + "absent"])
            for path in edits.keys { edits.removeValue(forKey: path) }
            XCTAssertEqual(edits.ordinaryWireByteCount, 0); XCTAssertEqual(edits.count, 0)
        }
    }
    func testScalarIsDisabledForNormalSmallUnknownAndUnorderedConstruction() throws {
        let root = "/fixture", paths = (0..<4096).map { "/fixture/" + String(format: "row-%05d", $0) }
        let entries = EntryTable(root: root)
        let sorted = ReferencedDeltaBatch(sortedFullPaths: paths, entries: entries)
        XCTAssertNil(try IdentityDeltaEdits(sorted, root: root).ordinaryWireByteCount)
        let small = ReferencedDeltaBatch(sortedFullPaths: Array(paths.prefix(32)), entries: entries)
        XCTAssertNil(try IdentityDeltaEdits(small, root: root, countWireBytes: true).ordinaryWireByteCount)
        let unordered = ReferencedDeltaBatch(sortedFullPaths: Array(paths.reversed()), entries: entries)
        XCTAssertNil(try IdentityDeltaEdits(unordered, root: root, countWireBytes: true).ordinaryWireByteCount)
        let unknown = paths.map { DeltaChange(relativePath: String($0.dropFirst(root.count + 1)), entry: nil) }
        XCTAssertNil(try IdentityDeltaEdits(unknown, root: root, countWireBytes: true).ordinaryWireByteCount)
    }
    func testExactSizeOverflowAndNegativeInputsFailWithoutSaturating() throws {
        XCTAssertEqual(try IdentityDeltaWireSize.adding(Int.max - 1, 1), Int.max)
        XCTAssertThrowsError(try IdentityDeltaWireSize.adding(Int.max, 1))
        XCTAssertThrowsError(try IdentityDeltaWireSize.adding(-1, 0))
        XCTAssertThrowsError(try IdentityDeltaWireSize.adding(0, -1))
        XCTAssertThrowsError(try IdentityDeltaWireSize.ordinary(pathBytes: Int.max, entry: nil))
        XCTAssertThrowsError(try IdentityDeltaWireSize.ordinary(pathBytes: -1, entry: entry(1, observed: true)))
        XCTAssertEqual(try IdentityDeltaWireSize.ordinary(pathBytes: 1, entry: nil), 18)
        XCTAssertEqual(try IdentityDeltaWireSize.ordinary(pathBytes: 1, entry: entry(1, observed: false)), 68)
        XCTAssertEqual(try IdentityDeltaWireSize.ordinary(pathBytes: 1, entry: entry(1, observed: true)), 90)
    }
}
