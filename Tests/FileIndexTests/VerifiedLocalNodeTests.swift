import XCTest
import Foundation
@testable import FileIndex

final class VerifiedLocalNodeTests: XCTestCase {
    private func entry(_ inode: UInt64, size: UInt64 = 1, directory: Bool = false) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 100, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: 1))
    }
    private func fixture() -> EntryTable {
        var table = EntryTable(root: "/fixture")
        table["/fixture/dir"] = entry(1, directory: true)
        table["/fixture/dir/a"] = entry(2)
        table["/fixture/dir/b"] = entry(3)
        table["/fixture/é.txt"] = entry(4)
        return table
    }
    func testCopiesAndIndependentSameCountEditsHaveDifferentViews() throws {
        let source = fixture()
        let copy = source
        XCTAssertTrue(source.sameStorageView(as: copy))
        var first = source, second = source
        first["/fixture/dir/a"] = entry(2, size: 10)
        second["/fixture/dir/a"] = entry(2, size: 11)
        XCTAssertEqual(first.lineage, second.lineage)
        XCTAssertEqual(first.count, second.count)
        XCTAssertFalse(first.sameStorageView(as: source))
        XCTAssertFalse(second.sameStorageView(as: source))
        XCTAssertFalse(first.sameStorageView(as: second))
        second["/fixture/dir/a"] = entry(2, size: 10)
        XCTAssertEqual(first, second)
        XCTAssertFalse(first.sameStorageView(as: second), "equal values do not certify shared mutation history")
    }
    func testEverySemanticMutationInvalidatesCapturedViewIncludingVirtualParents() throws {
        let source = fixture()
        let mutations: [(inout EntryTable) throws -> Void] = [
            { $0["/fixture/dir/a"] = self.entry(2, size: 99) },
            { $0["/fixture/dir/a"] = nil },
            { _ = $0.insert(name: "virtual", entry: nil, parent: 0) },
            { table in _ = table.reconcile(name: "a", entry: self.entry(2, size: 77),
                parent: UInt32(table.localNode(at: "/fixture/dir")!)) },
            { table in table.remove(atNode: UInt32(table.localNode(at: "/fixture/dir/b")!)) },
            { try $0.moveSubtree(from: "/fixture/dir", to: "/fixture/moved") },
            { table in _ = try table.restoreObservation(nil,
                nodeID: UInt32(table.localNode(at: "/fixture/dir/a")!)) }
        ]
        for mutate in mutations {
            var changed = source
            try mutate(&changed)
            XCTAssertFalse(source.sameStorageView(as: changed))
            XCTAssertEqual(source["/fixture/dir/a"]?.metadata.size, 1)
        }
        let translated = try source.remappingDevices(DeviceNumberTranslation([1: 7]))
        XCTAssertFalse(source.sameStorageView(as: translated))
        XCTAssertEqual(translated["/fixture/dir/a"]?.metadata.device, 7)
        var invalid = source
        let bad = EntryObservation(object: ObjectObservation(device: 9, inode: 2,
            birthSeconds: 100, birthNanoseconds: 4, generation: 5, type: 0o100000), links: 1)
        XCTAssertThrowsError(try invalid.restoreObservation(bad,
            nodeID: UInt32(invalid.localNode(at: "/fixture/dir/a")!)))
        XCTAssertTrue(source.sameStorageView(as: invalid), "validation failure precedes mutation")
    }
    func testFullWidthLocalPairsPreserveHighBitsAndRejectSentinels() throws {
        XCTAssertEqual(MemoryLayout<LocalNodePair>.stride, 8)
        let coordinates: [UInt32] = [0, 1, .max - 1]
        for old in coordinates {
            for new in coordinates where old != 0 || new != 0 {
                let pair = try LocalNodePair(before: old, after: new)
                XCTAssertEqual(pair.before, old); XCTAssertEqual(pair.after, new)
            }
        }
        XCTAssertThrowsError(try LocalNodePair(before: 0, after: 0))
        XCTAssertThrowsError(try LocalNodePair(before: .max, after: 1))
        XCTAssertThrowsError(try LocalNodePair(before: 1, after: .max))
    }
    func testWitnessBindsBothGenerationsAndSeparatesDeletedFromRecycledSlot() throws {
        let old = fixture()
        var new = old
        new["/fixture/dir/a"] = entry(2, size: 99)
        new["/fixture/dir/b"] = nil
        new["/fixture/dir/c"] = entry(90)
        let batch = try CoordinateDeltaBatch(from: old, to: new)
        let witness = try XCTUnwrap(batch.verifiedLocalNodes(before: old, after: new))
        XCTAssertTrue(witness.matches(before: old, after: new))
        XCTAssertEqual(witness.count, batch.count)
        for i in batch.indices {
            let path = batch.fullPath(at: i, root: old.root)
            XCTAssertEqual(UInt64(witness.before(at: i)), old.localNode(at: path) ?? 0)
            XCTAssertEqual(UInt64(witness.after(at: i)), new.localNode(at: path) ?? 0)
        }
        var mutatedBefore = old, mutatedAfter = new
        mutatedBefore["/fixture/dir/a"] = entry(2, size: 88)
        mutatedAfter["/fixture/dir/a"] = entry(2, size: 87)
        XCTAssertNil(batch.verifiedLocalNodes(before: mutatedBefore, after: new))
        XCTAssertNil(batch.verifiedLocalNodes(before: old, after: mutatedAfter))
        XCTAssertFalse(witness.matches(before: mutatedBefore, after: new))
        XCTAssertFalse(witness.matches(before: old, after: mutatedAfter))
        XCTAssertTrue(witness.matches(before: old, after: new))
    }
    func testCanonicalSpellingFallbackDoesNotIssueCoordinateWitness() throws {
        let old = fixture()
        var new = old
        new["/fixture/é.txt"] = nil
        new["/fixture/e\u{301}.txt"] = entry(99)
        let batch = try CoordinateDeltaBatch(from: old, to: new)
        XCTAssertTrue(batch.usesPathFallback)
        XCTAssertNil(batch.verifiedLocalNodes(before: old, after: new))
    }
}
