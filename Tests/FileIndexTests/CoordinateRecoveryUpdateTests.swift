import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class CoordinateRecoveryUpdateTests: XCTestCase {
    private final class Counter { var subscripts = 0; var paths = 0 }
    private struct CountedBatch: DeltaBatch {
        let base: CoordinateDeltaBatch
        let counter: Counter
        var startIndex: Int { 0 }
        var endIndex: Int { base.count }
        subscript(row: Int) -> DeltaChange { counter.subscripts += 1; return base[row] }
        func fullPath(at row: Int, root: String) -> String { counter.paths += 1; return base.fullPath(at: row, root: root) }
        func entry(at row: Int) -> TreeEntry? { base.entry(at: row) }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    private struct Row: Equatable {
        let id: UInt64, parent: UInt64
        let name: Data
        let observation: EntryObservation?
    }
    private struct Mutations: Equatable { var removed: [UInt64] = []; var rows: [Row] = [] }
    private func capture(_ update: RecoveryUpdate) throws -> Mutations {
        var value = Mutations()
        try update.forEachMutation { mutation in
            switch mutation {
            case .remove(let id): value.removed.append(id)
            case .upsert(let node): value.rows.append(Row(id: node.id, parent: node.parent,
                name: Data(node.name.utf8), observation: node.observation))
            }
        }
        value.removed.sort(); value.rows.sort { $0.id < $1.id }
        return value
    }
    private func entry(_ inode: UInt64, size: UInt64 = 1, directory: Bool = false,
                       birth: Int64 = 100, links: UInt16 = 1) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode,
            size: size, modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: birth, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: links))
    }
    private func fixture() throws -> (EntryTable, EntryIdentities) {
        var table = EntryTable(root: "/fixture")
        table["/fixture/a.txt"] = entry(1); table["/fixture/b.txt"] = entry(2)
        table["/fixture/dir"] = entry(3, directory: true)
        table["/fixture/dir/文件.txt"] = entry(4); table["/fixture/z.txt"] = entry(5)
        let locals = try table.keys.sorted(by: recoveryPathPrecedes).map { try XCTUnwrap(table.localNode(at: $0)) }
        return (table, try EntryIdentities(orderedNodes: locals, entries: table))
    }
    private func position(root: String = "/fixture") -> RecoveryPosition {
        RecoveryPosition(binding: RootBinding(root: root, device: 1, volumeUUID: "fixture", journalUUID: "fixture",
            mount: "/", relativeRoot: "fixture", object: ObjectObservation(device: 1, inode: 999,
                birthSeconds: 100, birthNanoseconds: 0, generation: 0, type: 0o040000)),
            eventID: 123, lastFullScan: Date(timeIntervalSince1970: 1000))
    }
    private func updates(_ old: EntryTable, _ new: EntryTable, _ previous: EntryIdentities,
                         ids supplied: EntryIdentities? = nil, entries suppliedEntries: EntryTable? = nil,
                         position suppliedPosition: RecoveryPosition? = nil) throws -> (RecoveryUpdate, Mutations, EntryIdentities, Counter) {
        let coordinate = try CoordinateDeltaBatch(from: old, to: new)
        let counter = Counter(), counted = CountedBatch(base: coordinate, counter: counter)
        var ids = try supplied ?? previous.applying(coordinate, root: old.root, entries: new)
        let token = SnapshotToken(generation: 1); ids.setToken(token)
        let actual = try RecoveryUpdate.delta(token: token, changes: counted, previous: previous,
            identities: ids, entries: suppliedEntries ?? new, position: suppliedPosition ?? position())
        let expected = try RecoveryUpdate.delta(token: token, changes: Array(coordinate), previous: previous,
            identities: ids, entries: suppliedEntries ?? new, position: suppliedPosition ?? position())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(actual.state), try encoder.encode(expected.state))
        let reference = try capture(expected)
        XCTAssertEqual(try capture(actual), reference)
        return (actual, reference, ids, counter)
    }
    func testMetadataOnlyRecoveryUsesNoDeltaPathsAndProducesNoIdentityEdits() throws {
        let (old, ids) = try fixture()
        var new = old
        new["/fixture/a.txt"] = entry(1, size: 99)
        new["/fixture/dir/文件.txt"] = entry(4, size: 101)
        let (_, result, updated, counter) = try updates(old, new, ids)
        XCTAssertTrue(result.rows.isEmpty); XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(counter.subscripts, 0); XCTAssertEqual(counter.paths, 0)
        XCTAssertEqual(updated.nextID, ids.nextID)
        XCTAssertEqual(updated.entryTable["/fixture/a.txt"]?.metadata.size, 99)
        XCTAssertEqual(ids.entryTable["/fixture/a.txt"]?.metadata.size, 1)
    }
    func testBirthAndLinkChangesPersistAndVisitorErrorsPropagate() throws {
        let (old, ids) = try fixture()
        var new = old
        new["/fixture/a.txt"] = entry(1, birth: 101)
        new["/fixture/b.txt"] = entry(2, links: 2)
        let (stream, result, updated, counter) = try updates(old, new, ids)
        let oldA = try XCTUnwrap(ids.identity(at: "/fixture/a.txt")), newA = try XCTUnwrap(updated.identity(at: "/fixture/a.txt"))
        let b = try XCTUnwrap(ids.identity(at: "/fixture/b.txt"))
        XCTAssertEqual(result.removed, [oldA.value])
        XCTAssertEqual(result.rows.first { $0.id == newA.value }?.observation?.object.birthSeconds, 101)
        XCTAssertEqual(result.rows.first { $0.id == b.value }?.observation?.links, 2)
        XCTAssertEqual(updated.identity(at: "/fixture/b.txt"), b)
        XCTAssertEqual(counter.subscripts, 0)
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try stream.forEachMutation { _ in throw Failure.injected })
        new["/fixture/a.txt"] = entry(900)
        XCTAssertEqual(try capture(stream), result, "returned recovery stream pins its immutable views")
    }
    func testDirectoryReplacementRebindsUnchangedChildren() throws {
        let (old, ids) = try fixture()
        var new = old
        new["/fixture/dir"] = entry(3, directory: true, birth: 101)
        let (_, result, updated, _) = try updates(old, new, ids)
        let oldDir = try XCTUnwrap(ids.identity(at: "/fixture/dir"))
        let dir = try XCTUnwrap(updated.identity(at: "/fixture/dir")), child = try XCTUnwrap(updated.identity(at: "/fixture/dir/文件.txt"))
        XCTAssertNotEqual(oldDir, dir); XCTAssertEqual(child, ids.identity(at: "/fixture/dir/文件.txt"))
        XCTAssertEqual(result.removed, [oldDir.value])
        XCTAssertEqual(result.rows.first { $0.id == child.value }?.parent, dir.value)
        XCTAssertEqual(result.rows.count, 2)
    }
    func testMovesReplacementsAndRecycledSlotsMatchOriginalStream() throws {
        let (old, ids) = try fixture()
        var new = old
        new["/fixture/a.txt"] = nil; new["/fixture/a.txt"] = entry(10)
        new["/fixture/z.txt"] = entry(99)
        try new.moveSubtree(from: "/fixture/dir", to: "/fixture/移动-e\u{301}")
        let (_, result, updated, counter) = try updates(old, new, ids)
        XCTAssertEqual(updated.identity(at: "/fixture/移动-e\u{301}"), ids.identity(at: "/fixture/dir"))
        XCTAssertEqual(updated.identity(at: "/fixture/移动-e\u{301}/文件.txt"), ids.identity(at: "/fixture/dir/文件.txt"))
        XCTAssertEqual(Set(result.removed), Set([try XCTUnwrap(ids.identity(at: "/fixture/a.txt")).value,
                                               try XCTUnwrap(ids.identity(at: "/fixture/z.txt")).value]))
        XCTAssertEqual(counter.subscripts, 0)
        XCTAssertNotEqual(updated.identity(at: "/fixture/a.txt"), ids.identity(at: "/fixture/a.txt"))
    }
    func testForeignReplacementAndRootFallBackToOriginalPathRoute() throws {
        let (old, ids) = try fixture()
        var new = old
        new["/fixture/a.txt"] = entry(1, size: 99)
        var otherView = new
        otherView["/fixture/b.txt"] = entry(2, size: 101)
        let (_, _, _, staleCounter) = try updates(old, new, ids, entries: otherView)
        XCTAssertGreaterThan(staleCounter.subscripts, 0)
        let (_, _, _, rootCounter) = try updates(old, new, ids, position: position(root: "/other"))
        XCTAssertGreaterThan(rootCounter.subscripts, 0)
        let coordinate = try CoordinateDeltaBatch(from: old, to: new)
        let laterIDs = try ids.applying(coordinate, root: old.root, entries: otherView)
        let (_, _, _, laterCounter) = try updates(old, new, ids, ids: laterIDs, entries: otherView)
        XCTAssertGreaterThan(laterCounter.subscripts, 0)
    }
}
