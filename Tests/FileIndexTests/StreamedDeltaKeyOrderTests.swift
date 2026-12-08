import XCTest
import Foundation
@testable import FileIndex

final class StreamedDeltaKeyOrderTests: XCTestCase {
    private func join(_ root: String, _ name: String) -> String { (root == "/" ? "/" : root + "/") + name }
    private func paths(root: String, count: Int) -> [String] {
        let edge = ["a", "b", "foo", "foo.txt", "foo/child", "foo0", "é", "报告😀", "\u{301}start"]
        return (edge + (0..<(count - edge.count)).map { String(format: "item-%06d", $0) })
            .map { join(root, $0) }.sorted(by: recoveryPathPrecedes)
    }
    private func batch(_ paths: [String], root: String) -> ReferencedDeltaBatch {
        ReferencedDeltaBatch(sortedFullPaths: paths, entries: EntryTable(root: root))
    }
    private func assertOrder<C: DeltaBatch>(_ edits: IdentityDeltaEdits<C>, expected: [String: Int],
                                           file: StaticString = #filePath, line: UInt = #line) {
        var output: [String] = [], ordinals: [Int] = []
        edits.forEachSorted { output.append($0); ordinals.append($1) }
        let keys = expected.keys.sorted(by: recoveryPathPrecedes)
        // Swift String equality intentionally folds canonical aliases. Check
        // bytes as well, so replacement spelling and persistence order matter.
        XCTAssertEqual(output.map { Data($0.utf8) }, keys.map { Data($0.utf8) }, file: file, line: line)
        XCTAssertEqual(ordinals, keys.map { expected[$0]! }, file: file, line: line)
        XCTAssertEqual(output.count, edits.count, file: file, line: line)
    }

    func testPackedOrderMergesSyntheticPathsAndCanonicalReplacementAfterCollisions() throws {
        for root in ["/", "/fixture"] {
            let ordered = paths(root: root, count: 4097)
            let collide = Set([join(root, "a"), join(root, "b"), join(root, "é"), join(root, "absent")])
            let edits = try IdentityDeltaEdits(batch(ordered, root: root), root: root,
                hash: { collide.contains($0) ? 0 : UInt64(bitPattern: Int64($0.hashValue)) })
            XCTAssertTrue(edits.usesPackedStorage); XCTAssertTrue(edits.streamsOriginalPaths)
            XCTAssertEqual(edits.orderedBitmapBytes, 8 * ((ordered.count + 63) / 64))
            var reference = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element, $0.offset) })
            // Remove a collision-chain head and middle, retaining the final
            // canonical alias lookup through tombstones.
            for name in ["a", "b"] {
                let path = join(root, name)
                XCTAssertEqual(edits.removeValue(forKey: path), reference.removeValue(forKey: path))
            }
            let composed = join(root, "é"), decomposed = join(root, "e\u{301}")
            XCTAssertEqual(edits[decomposed], reference[composed])
            XCTAssertEqual(edits.removeValue(forKey: decomposed), reference.removeValue(forKey: composed))
            edits.insertSyntheticDeletion(at: decomposed); reference[decomposed] = -1
            // Both ends and the interior of the stream, including prefix peers.
            for name in ["!first", "foo-bridge", "item-000001.x", "🧪last"] {
                let path = join(root, name); edits.insertSyntheticDeletion(at: path); reference[path] = -1
            }
            for index in [63, 64, 127, 128, 4095, 4096] {
                let path = ordered[index]
                XCTAssertEqual(edits.removeValue(forKey: path), reference.removeValue(forKey: path))
            }
            assertOrder(edits, expected: reference)
            XCTAssertNil(edits[join(root, "absent")])
        }
    }

    func testStrictRawOrderDoesNotReplaceCanonicalDuplicateRejection() throws {
        let root = "/fixture"
        var ordered = paths(root: root, count: 4096)
        ordered.append(join(root, "e\u{301}")); ordered.sort(by: recoveryPathPrecedes)
        XCTAssertTrue(zip(ordered, ordered.dropFirst()).allSatisfy { recoveryPathPrecedes($0.0, $0.1) })
        XCTAssertThrowsError(try IdentityDeltaEdits(batch(ordered, root: root), root: root))
        let invalid = paths(root: root, count: 4096) + [join(root, "../escape")]
        XCTAssertThrowsError(try IdentityDeltaEdits(batch(invalid, root: root), root: root))
    }

    private struct Unknown: DeltaBatch {
        let base: ReferencedDeltaBatch
        var startIndex: Int { 0 }; var endIndex: Int { base.count }
        subscript(index: Int) -> DeltaChange { base[index] }
    }
    func testSmallUnknownAndUnorderedConcreteInputsKeepSortedFallbackAndOriginalOrdinals() throws {
        let root = "/fixture", ordered = paths(root: "/fixture", count: 4097)
        let smallPaths = Array(ordered.prefix(32)), small = try IdentityDeltaEdits(batch(smallPaths, root: root), root: root)
        XCTAssertFalse(small.streamsOriginalPaths); XCTAssertEqual(small.orderedBitmapBytes, 0)
        assertOrder(small, expected: Dictionary(uniqueKeysWithValues: smallPaths.enumerated().map { ($0.element, $0.offset) }))
        let unknown = try IdentityDeltaEdits(Unknown(base: batch(ordered, root: root)), root: root)
        XCTAssertFalse(unknown.usesPackedStorage); XCTAssertFalse(unknown.streamsOriginalPaths)
        assertOrder(unknown, expected: Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element, $0.offset) }))
        for unordered in [Array(ordered.reversed()), Array(ordered.dropFirst()) + [ordered[0]]] {
            let edits = try IdentityDeltaEdits(batch(unordered, root: root), root: root)
            XCTAssertTrue(edits.usesPackedStorage); XCTAssertFalse(edits.streamsOriginalPaths)
            XCTAssertEqual(edits.orderedBitmapBytes, 0)
            var reference = Dictionary(uniqueKeysWithValues: unordered.enumerated().map { ($0.element, $0.offset) })
            let first = unordered[0]
            XCTAssertEqual(edits.removeValue(forKey: first), 0); reference.removeValue(forKey: first)
            edits.insertSyntheticDeletion(at: first); reference[first] = -1
            assertOrder(edits, expected: reference)
        }
    }

    func testBitmapTailEmptyMembershipThrowAndRetryPreserveExactOrder() throws {
        enum Stop: Error { case requested }
        let root = "/fixture"
        for count in [4096, 4097, 4160, 4161] {
            let ordered = paths(root: root, count: count)
            let edits = try IdentityDeltaEdits(batch(ordered, root: root), root: root)
            var reference = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element, $0.offset) })
            // Keep the last real bit while removing all other ordinals. Padding
            // bits may never be visited, and zero is a real record ordinal.
            for path in ordered.dropLast() { edits.removeValue(forKey: path); reference.removeValue(forKey: path) }
            var attempts = 0
            XCTAssertThrowsError(try edits.forEachSorted { _, ordinal in
                XCTAssertEqual(ordinal, count - 1); attempts += 1; throw Stop.requested
            })
            XCTAssertEqual(attempts, 1); assertOrder(edits, expected: reference)
            XCTAssertEqual(edits.removeValue(forKey: ordered.last!), count - 1)
            reference.removeAll(); assertOrder(edits, expected: reference)
            let final = join(root, "final")
            edits.insertSyntheticDeletion(at: final); reference[final] = -1
            assertOrder(edits, expected: reference)
            XCTAssertEqual(edits.removeValue(forKey: final), -1)
            assertOrder(edits, expected: [:])
        }
    }
}
