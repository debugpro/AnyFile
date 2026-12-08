import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class StableBindingFastPathTests: XCTestCase {
    private func entry(_ inode: UInt64, size: UInt64 = 1, kind: UInt8 = 3,
                       birth: Int64 = 100, observed: Bool = true) -> TreeEntry {
        let mode: UInt32 = kind == 1 ? 0o040755 : kind == 2 ? 0o120777 : 0o100644
        let observation = observed ? EntryObservation(object: ObjectObservation(device: 1, inode: inode,
            birthSeconds: birth, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: 1) : nil
        return TreeEntry(kind: kind, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode), observation: observation)
    }
    private func fixture(observed: Bool = true) throws -> (EntryTable, EntryIdentities) {
        var table = EntryTable(root: "/fixture")
        table["/fixture/a.txt"] = entry(1, observed: observed)
        table["/fixture/b.txt"] = entry(2, observed: observed)
        table["/fixture/dir"] = entry(3, kind: 1, observed: observed)
        table["/fixture/dir/文件.txt"] = entry(4, observed: observed)
        table["/fixture/z.txt"] = entry(5, observed: observed)
        let locals = try table.keys.sorted(by: recoveryPathPrecedes).map { try XCTUnwrap(table.localNode(at: $0)) }
        var ids = try EntryIdentities(orderedNodes: locals, entries: table)
        ids.setToken(SnapshotToken())
        return (table, ids)
    }
    private func same(_ actual: EntryIdentities, _ expected: EntryIdentities, table: EntryTable) {
        XCTAssertEqual(actual.session, expected.session); XCTAssertEqual(actual.nextID, expected.nextID)
        XCTAssertNil(actual.token)
        XCTAssertTrue(actual.entryTable.sameStorageView(as: table))
        for path in table.keys {
            let id = expected.identity(at: path)
            XCTAssertEqual(actual.identity(at: path), id, path)
            if let id { XCTAssertEqual(actual.path(for: id).map { Data($0.utf8) }, expected.path(for: id).map { Data($0.utf8) }) }
            XCTAssertTrue(observedEqual(actual.entryTable[path], table[path]))
        }
    }
    func testRecordOnlyChangesKeepEveryIdentityAndInvalidateToken() throws {
        let (old, ids) = try fixture()
        var changed = old
        changed["/fixture/a.txt"] = entry(1, size: 99)
        changed["/fixture/b.txt"] = entry(2, size: 101)
        changed["/fixture/dir/文件.txt"] = entry(4, size: 102)
        let coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        XCTAssertNotNil(coordinate.verifiedLocalNodes(before: ids.entryTable, after: changed))
        let actual = try ids.applying(coordinate, root: old.root, entries: changed)
        same(actual, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        XCTAssertEqual(actual.nextID, ids.nextID)
        for path in old.keys { XCTAssertEqual(actual.identity(at: path), ids.identity(at: path)) }
        XCTAssertNotNil(ids.token)
        XCTAssertEqual(ids.entryTable["/fixture/a.txt"]?.metadata.size, 1)
    }
    func testLateObjectReplacementRetainsCheckedPrefixAndGetsFreshIdentity() throws {
        let (old, ids) = try fixture()
        var changed = old
        changed["/fixture/a.txt"] = entry(1, size: 99)
        changed["/fixture/b.txt"] = entry(2, size: 101)
        changed["/fixture/dir/文件.txt"] = entry(4, size: 102)
        changed["/fixture/z.txt"] = entry(5, birth: 101)
        let coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        let actual = try ids.applying(coordinate, root: old.root, entries: changed)
        same(actual, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        for path in ["/fixture/a.txt", "/fixture/b.txt", "/fixture/dir/文件.txt"] {
            XCTAssertEqual(actual.identity(at: path), ids.identity(at: path))
        }
        XCTAssertNotEqual(actual.identity(at: "/fixture/z.txt"), ids.identity(at: "/fixture/z.txt"))
        XCTAssertNil(actual.path(for: try XCTUnwrap(ids.identity(at: "/fixture/z.txt"))))
        XCTAssertEqual(actual.nextID, ids.nextID + 1)
    }
    func testRecycledCoordinateSwapRebindsEvenWhenObjectsAtPathsAreUnchanged() throws {
        let (old, ids) = try fixture()
        var changed = old
        changed["/fixture/a.txt"] = nil; changed["/fixture/b.txt"] = nil
        changed["/fixture/a.txt"] = old["/fixture/a.txt"]
        changed["/fixture/b.txt"] = old["/fixture/b.txt"]
        XCTAssertNotEqual(old.localNode(at: "/fixture/a.txt"), changed.localNode(at: "/fixture/a.txt"))
        XCTAssertNotEqual(old.localNode(at: "/fixture/b.txt"), changed.localNode(at: "/fixture/b.txt"))
        let coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        XCTAssertEqual(coordinate.count, 2)
        let actual = try ids.applying(coordinate, root: old.root, entries: changed)
        same(actual, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        for path in old.keys { XCTAssertEqual(actual.identity(at: path), ids.identity(at: path)) }
        XCTAssertEqual(actual.nextID, ids.nextID)
    }
    func testUnobservedLegacyObjectsKeepOriginalSameObjectRules() throws {
        let (old, ids) = try fixture(observed: false)
        var changed = old
        changed["/fixture/a.txt"] = entry(1, size: 99, observed: false)
        var coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        let stable = try ids.applying(coordinate, root: old.root, entries: changed)
        same(stable, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        XCTAssertEqual(stable.identity(at: "/fixture/a.txt"), ids.identity(at: "/fixture/a.txt"))
        changed["/fixture/b.txt"] = entry(2, kind: 2, observed: false)
        coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        let replaced = try ids.applying(coordinate, root: old.root, entries: changed)
        same(replaced, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        XCTAssertNotEqual(replaced.identity(at: "/fixture/b.txt"), ids.identity(at: "/fixture/b.txt"))
        XCTAssertEqual(replaced.nextID, ids.nextID + 1)
    }
    func testEmptyChangesStillAttachReplacementViewAndInvalidateToken() throws {
        let (old, ids) = try fixture()
        var changed = old
        _ = changed.insert(name: "unindexed", entry: nil, parent: 0)
        XCTAssertFalse(old.sameStorageView(as: changed))
        let coordinate = try CoordinateDeltaBatch(from: old, to: changed)
        XCTAssertTrue(coordinate.isEmpty)
        let actual = try ids.applying(coordinate, root: old.root, entries: changed)
        same(actual, try ids.applying(Array(coordinate), root: old.root, entries: changed), table: changed)
        XCTAssertEqual(actual.nextID, ids.nextID)
        XCTAssertNotNil(ids.token)
    }
}
