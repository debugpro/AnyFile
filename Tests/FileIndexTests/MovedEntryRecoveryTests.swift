import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class MovedEntryRecoveryTests: XCTestCase {
    var base: URL!, root: URL!, storage: URL!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-move-resolve-" + UUID().uuidString)
        root = base.appendingPathComponent("source"); storage = base.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func put(_ relative: String) throws {
        let file = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("data".utf8).write(to: file)
    }
    private func scan() throws -> IncrementalTree {
        IncrementalTree(try DirectoryIndexer.scan(root: root.path, excluding: storage.path,
            limit: 1000, strict: true, token: SnapshotToken()), storage: storage.path)
    }
    func testSourceOnlyDirectoryAndFileEventsPreserveIdentityWithoutWaitingForDestination() throws {
        try put("folder/nested/keep.txt"); try put("single.txt"); try put("stable/other.txt")
        var tree = try scan()
        let held = tree
        let identities = try EntryIdentities(pages: PagedFileIndexSnapshot.build(tree), entries: tree.entries)
        let childID = try XCTUnwrap(identities.identity(at: root.path + "/folder/nested/keep.txt"))
        let fileID = try XCTUnwrap(identities.identity(at: root.path + "/single.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("single.txt"), to: root.appendingPathComponent("moved.txt"))
        _ = try tree.refresh(paths: [root.path + "/folder", root.path + "/single.txt"], limit: 1000)
        let updated = try identities.applying(DeltaSegment.changes(in: tree, paths: tree.changedPaths),
            root: root.path, entries: tree.entries)
        XCTAssertEqual(tree.entries, try scan().entries)
        XCTAssertEqual(updated.path(for: childID), root.path + "/renamed/nested/keep.txt")
        XCTAssertEqual(updated.path(for: fileID), root.path + "/moved.txt")
        XCTAssertEqual(tree.relocatedSubtrees, 1)
        XCTAssertNotNil(held.entries[root.path + "/folder/nested/keep.txt"])
        XCTAssertNil(held.entries[root.path + "/renamed"])
        // The later destination notification must be idempotent.
        _ = try tree.refresh(paths: [root.path + "/renamed", root.path + "/moved.txt"], limit: 1000)
        XCTAssertTrue(tree.changedPaths.isEmpty)
    }
    func testDestinationUnderNewParentsAndDeletedObjects() throws {
        try put("old/child.txt"); try put("deleted/child.txt")
        var tree = try scan()
        let identities = try EntryIdentities(pages: PagedFileIndexSnapshot.build(tree), entries: tree.entries)
        let child = try XCTUnwrap(identities.identity(at: root.path + "/old/child.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("new/deeper"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("new/deeper/moved"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("deleted"))
        _ = try tree.refresh(paths: [root.path + "/old", root.path + "/deleted"], limit: 1000)
        let updated = try identities.applying(DeltaSegment.changes(in: tree, paths: tree.changedPaths),
            root: root.path, entries: tree.entries)
        XCTAssertEqual(updated.path(for: child), root.path + "/new/deeper/moved/child.txt")
        XCTAssertEqual(tree.entries, try scan().entries)
    }
    func testObjectMismatchAndHardLinksCannotBeCorrelatedByInodeAlone() throws {
        try put("original.txt"); try put("linked.txt")
        try FileManager.default.linkItem(at: root.appendingPathComponent("linked.txt"), to: root.appendingPathComponent("alias.txt"))
        var tree = try scan()
        let source = root.path + "/original.txt", original = try XCTUnwrap(tree.entries[source])
        let observation = try XCTUnwrap(original.observation), o = observation.object
        tree.entries[source] = TreeEntry(kind: original.kind, metadata: original.metadata,
            observation: EntryObservation(object: ObjectObservation(device: o.device, inode: o.inode,
                birthSeconds: o.birthSeconds + 1, birthNanoseconds: o.birthNanoseconds,
                generation: o.generation, type: o.type), links: observation.links))
        let linked = try XCTUnwrap(tree.entries[root.path + "/linked.txt"]?.observation)
        XCTAssertFalse(linked.canCorrelateMove)
        XCTAssertNil(MovedEntryResolver.path(for: linked, missingPath: root.path + "/linked.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("original.txt"), to: root.appendingPathComponent("new.txt"))
        _ = try tree.refresh(paths: [source], limit: 1000)
        XCTAssertNil(tree.entries[source])
        XCTAssertNil(tree.entries[root.path + "/new.txt"], "Mismatched birth observation must not infer a move")
    }
    func testResolvedDestinationOutsideScopeOrInsideStorageIsNotIndexed() throws {
        storage = root.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try put("outside/child.txt"); try put("internal/child.txt")
        var tree = try scan()
        try FileManager.default.moveItem(at: root.appendingPathComponent("outside"), to: base.appendingPathComponent("outside"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("internal"), to: storage.appendingPathComponent("internal"))
        _ = try tree.refresh(paths: [root.path + "/outside", root.path + "/internal"], limit: 1000)
        XCTAssertEqual(tree.entries.count, 0)
        XCTAssertEqual(tree.entries, try scan().entries)
    }
}
