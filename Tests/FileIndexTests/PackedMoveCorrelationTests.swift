import XCTest
import Foundation
@testable import FileIndex

final class PackedMoveCorrelationTests: XCTestCase {
    private let root = "/fixture"
    private func entry(_ inode: UInt64, directory: Bool = false) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: inode,
            modificationSeconds: 2000, modificationNanoseconds: 123, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 1000, birthNanoseconds: Int64(inode % 1000), generation: 2, type: mode & 0o170000),
                links: directory ? 2 : 1))
    }
    private func flat(_ count: Int) throws -> (EntryTable, [(UInt32, ObjectObservation)]) {
        var table = EntryTable(root: root), rows: [(UInt32, ObjectObservation)] = []
        for i in 0..<count {
            let path = root + "/file-\(i).txt", value = entry(UInt64(i + 1))
            table[path] = value
            rows.append((UInt32(try XCTUnwrap(table.localNode(at: path))), value.observation!.object))
        }
        return (table, rows)
    }
    private func hierarchy(_ count: Int) -> EntryTable {
        var table = EntryTable(root: root)
        table[root + "/old"] = entry(900000, directory: true)
        for i in 0..<count {
            let name = i == 127 ? "é-报告.txt" : String(format: "file-%05d.txt", i)
            table[root + "/old/" + name] = entry(UInt64(i + 1))
        }
        return table
    }
    private func identities(_ table: EntryTable) throws -> EntryIdentities {
        var nodes: [UInt64] = []
        table.forEachCanonicalID { nodes.append(UInt64($0)) }
        return try EntryIdentities(orderedNodes: nodes, entries: table)
    }
    private struct Forwarded: DeltaBatch {
        let value: CoordinateDeltaBatch
        var startIndex: Int { 0 }; var endIndex: Int { value.count }
        subscript(index: Int) -> DeltaChange { value[index] }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            value.verifiedLocalNodes(before: before, after: after)
        }
    }
    func testForcedHashCollisionsCompareCompleteObjectsOnBothStoredSides() throws {
        let (source, rows) = try flat(64)
        for removedFirst in [true, false] {
            let table = try PackedMoveCorrelations(source: source, storesRemoved: removedFirst,
                expectedCount: rows.count, hash: { _ in UInt64.max })
            if removedFirst {
                for row in rows { try table.recordRemoval(row.1, local: row.0) }
                for row in rows.reversed() { try table.recordAddition(row.1, local: row.0) }
            } else {
                for row in rows { try table.recordAddition(row.1, local: row.0) }
                for row in rows.reversed() { try table.recordRemoval(row.1, local: row.0 + 1000) }
            }
            for row in rows { XCTAssertEqual(table.uniqueRemovedLocal(for: row.1), removedFirst ? row.0 : row.0 + 1000) }
            let original = rows[0].1
            let different = ObjectObservation(device: original.device, inode: original.inode,
                birthSeconds: original.birthSeconds, birthNanoseconds: original.birthNanoseconds,
                generation: original.generation + 1, type: original.type)
            XCTAssertNil(table.uniqueRemovedLocal(for: different))
            XCTAssertLessThan(table.storageBytes, rows.count * MemoryLayout<ObjectObservation>.stride)
        }
    }
    func testDuplicateRemovalOrAdditionSaturatesAndNeverAssignsAmbiguousID() throws {
        let (source, rows) = try flat(2), row = rows[0]
        for removedFirst in [true, false] {
            for duplicateRemoval in [true, false] {
                let table = try PackedMoveCorrelations(source: source, storesRemoved: removedFirst, expectedCount: 2)
                if removedFirst {
                    try table.recordRemoval(row.1, local: row.0)
                    if duplicateRemoval { for _ in 0..<5 { try table.recordRemoval(row.1, local: row.0) } }
                    try table.recordAddition(row.1, local: row.0)
                    if !duplicateRemoval { for _ in 0..<5 { try table.recordAddition(row.1, local: row.0) } }
                } else {
                    try table.recordAddition(row.1, local: row.0)
                    if !duplicateRemoval { for _ in 0..<5 { try table.recordAddition(row.1, local: row.0) } }
                    try table.recordRemoval(row.1, local: row.0)
                    if duplicateRemoval { for _ in 0..<5 { try table.recordRemoval(row.1, local: row.0) } }
                }
                XCTAssertNil(table.uniqueRemovedLocal(for: row.1))
                XCTAssertNil(table.uniqueRemovedLocal(for: rows[1].1))
            }
        }
    }
    func testSourceCoordinatesCapacityAndCapturedViewAreValidated() throws {
        var (source, rows) = try flat(2)
        let table = try PackedMoveCorrelations(source: source, storesRemoved: true, expectedCount: 1)
        XCTAssertThrowsError(try PackedMoveCorrelations(source: source, storesRemoved: true, expectedCount: 0))
        XCTAssertThrowsError(try PackedMoveCorrelations(source: source, storesRemoved: true, expectedCount: Int.max))
        XCTAssertThrowsError(try table.recordRemoval(rows[0].1, local: 0))
        XCTAssertThrowsError(try table.recordRemoval(rows[0].1, local: rows[1].0))
        try table.recordRemoval(rows[0].1, local: rows[0].0)
        XCTAssertThrowsError(try table.recordRemoval(rows[1].1, local: rows[1].0))
        XCTAssertThrowsError(try table.recordRemoval(rows[0].1, local: rows[1].0))
        source[root + "/file-0.txt"] = entry(5000)
        try table.recordAddition(rows[0].1, local: rows[0].0)
        XCTAssertEqual(table.uniqueRemovedLocal(for: rows[0].1), rows[0].0)
        XCTAssertNil(table.uniqueRemovedLocal(for: entry(5000).observation!.object))
    }
    func testFactoryRequiresConcreteBatchExactViewsRootAndDenseIntersection() throws {
        let before = hierarchy(5000)
        var after = before; try after.moveSubtree(from: root + "/old", to: root + "/new")
        let changes = try CoordinateDeltaBatch(from: before, to: after)
        let verified = changes.verifiedLocalNodes(before: before, after: after)
        func make<B: DeltaBatch>(_ batch: B, root supplied: String, target: EntryTable,
                                 removed: Int = 5001, added: Int = 5001) throws -> PackedMoveCorrelations? {
            try PackedMoveCorrelations.make(changes: batch, root: supplied, before: before, after: target,
                verified: verified, removedCount: removed, addedCount: added)
        }
        XCTAssertNotNil(try make(changes, root: root, target: after))
        XCTAssertNil(try make(changes, root: "/wrong", target: after))
        XCTAssertNil(try make(changes, root: root, target: after, removed: 4095))
        XCTAssertNil(try make(changes, root: root, target: after, added: 0))
        XCTAssertNil(try make(Forwarded(value: changes), root: root, target: after))
        XCTAssertNil(try make(Array(changes), root: root, target: after))
        var stale = after; stale[root + "/new/file-00000.txt"] = entry(999999)
        XCTAssertNil(try make(changes, root: root, target: stale))
    }
    func testDenseMovesMatchIndependentArrayIdentityAssignmentsAndPinnedGeneration() throws {
        let before = hierarchy(5000), original = try identities(before)
        var after = before; try after.moveSubtree(from: root + "/old", to: root + "/new")
        let changes = try CoordinateDeltaBatch(from: before, to: after)
        let reference = try original.applying(Array(changes), root: root, entries: after)
        let packed = try original.applying(changes, root: root, entries: after)
        let production = try original.applying(ReconciliationDeltaBatch.coordinates(changes), root: root, entries: after)
        XCTAssertTrue(packed.usedPackedMoveCorrelations); XCTAssertTrue(production.usedPackedMoveCorrelations)
        XCTAssertFalse(reference.usedPackedMoveCorrelations)
        XCTAssertEqual(packed.nextID, reference.nextID)
        for (path, _) in after {
            let id = try XCTUnwrap(packed.identity(at: path))
            XCTAssertEqual(id, reference.identity(at: path)); XCTAssertEqual(id, production.identity(at: path))
            XCTAssertEqual(packed.path(for: id), path)
            let oldPath = root + "/old" + path.dropFirst((root + "/new").count)
            XCTAssertEqual(original.identity(at: oldPath), id)
            XCTAssertEqual(original.path(for: id), oldPath)
        }
    }
    func testSmallerAddedSideWithDeletesMatchesReferenceAndPureCreateSkipsTable() throws {
        let before = hierarchy(6000), original = try identities(before)
        var after = before; try after.moveSubtree(from: root + "/old", to: root + "/new")
        for i in 0..<500 where i != 127 { after[root + String(format: "/new/file-%05d.txt", i)] = nil }
        let changes = try CoordinateDeltaBatch(from: before, to: after)
        let packed = try original.applying(changes, root: root, entries: after)
        let reference = try original.applying(Array(changes), root: root, entries: after)
        XCTAssertTrue(packed.usedPackedMoveCorrelations); XCTAssertFalse(reference.usedPackedMoveCorrelations)
        XCTAssertEqual(packed.nextID, reference.nextID)
        let selected = try PackedMoveCorrelations.make(changes: changes, root: root, before: before, after: after,
            verified: changes.verifiedLocalNodes(before: before, after: after), removedCount: before.count, addedCount: after.count)
        XCTAssertEqual(selected?.storesRemoved, false)
        for (path, _) in after { XCTAssertEqual(packed.identity(at: path), reference.identity(at: path)) }
        var created = before
        for i in 0..<5000 { created[root + "/created-\(i).txt"] = entry(UInt64(1000000 + i)) }
        let creates = try CoordinateDeltaBatch(from: before, to: created)
        let result = try original.applying(creates, root: root, entries: created)
        XCTAssertFalse(result.usedPackedMoveCorrelations)
    }
}
