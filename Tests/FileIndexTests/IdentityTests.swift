import XCTest
import Darwin
import SearchCore
@testable import FileIndex

final class IdentityTests: XCTestCase {
    func testCompactEntryRetainsMetadataObservationAndNilAcrossCopies() {
        XCTAssertLessThanOrEqual(MemoryLayout<TreeEntry>.stride, 64, "resident record memory budget")
        let metadata = EntryMetadata(device: UInt64.max, inode: UInt64.max - 1, size: UInt64.max,
            modificationSeconds: Int64.min, modificationNanoseconds: 999_999_999, mode: 0o100777)
        let observation = EntryObservation(object: ObjectObservation(device: metadata.device, inode: metadata.inode,
            birthSeconds: Int64.min, birthNanoseconds: 999_999_999, generation: UInt32.max, type: 0o100000), links: UInt16.max)
        var entry = TreeEntry(kind: UInt8.max, metadata: metadata, observation: observation)
        let held = entry
        XCTAssertEqual(entry.metadata, metadata); XCTAssertEqual(entry.observation, observation)
        entry.observation = nil
        XCTAssertNil(entry.observation); XCTAssertEqual(held.observation, observation)
        entry.observation = observation
        XCTAssertEqual(entry.observation, held.observation); XCTAssertEqual(entry.kind, UInt8.max)
    }
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-identity-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    func put(_ path: String, _ text: String = "content") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func scan() throws -> ScannedIndex {
        try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 10000, strict: true, token: SnapshotToken())
    }
    func initial(_ writer: IndexWriter) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        let tree = IncrementalTree(try scan(), storage: writer.storage)
        let saved = try writer.commit(tree.pack(token: writer.nextToken(), startedAt: Date()))
        return (tree, try PagedFileIndexSnapshot.initial(manifest: saved.manifest, tree: tree))
    }
    func identity(_ snapshot: PagedFileIndexSnapshot, _ path: String) throws -> StableEntryID {
        try XCTUnwrap(snapshot.identities?.identity(at: root.path + "/" + path))
    }
    func publish(_ writer: IndexWriter, _ snapshot: PagedFileIndexSnapshot, _ tree: inout IncrementalTree, paths: [String]) throws -> PagedFileIndexSnapshot {
        _ = try tree.refresh(paths: Set(paths.map { root.path + "/" + $0 }), limit: 10000)
        return try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
    }
    func testIdentitySurvivesRowShiftMetadataAndUnambiguousMove() throws {
        try put("middle.docx"); try put("directory/nested/文件.docx")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        let held = snapshot, middle = try identity(snapshot, "middle.docx")
        let directory = try identity(snapshot, "directory"), child = try identity(snapshot, "directory/nested/文件.docx")
        try put("aaa.txt"); try put("middle.docx", "longer content")
        snapshot = try publish(writer, snapshot, &tree, paths: ["aaa.txt", "middle.docx"])
        XCTAssertEqual(try identity(snapshot, "middle.docx"), middle)
        try FileManager.default.moveItem(at: root.appendingPathComponent("directory"), to: root.appendingPathComponent("moved"))
        snapshot = try publish(writer, snapshot, &tree, paths: ["directory", "moved"])
        XCTAssertEqual(try identity(snapshot, "moved"), directory)
        XCTAssertEqual(try identity(snapshot, "moved/nested/文件.docx"), child)
        XCTAssertEqual(snapshot.path(for: child), root.path + "/moved/nested/文件.docx")
        XCTAssertEqual(held.path(for: child), root.path + "/directory/nested/文件.docx")
        let row = try XCTUnwrap((0..<snapshot.count).first { snapshot.identity(at: $0) == child })
        XCTAssertEqual(snapshot.parentIdentity(at: row), try identity(snapshot, "moved/nested"))
        XCTAssertEqual(try store.load().metadata, try snapshot.materialized().metadata)
        // Full reconciliation uses the same observed changes and keeps stable selections.
        let next = IncrementalTree(try scan(), storage: writer.storage)
        XCTAssertTrue(DeltaSegment.changes(from: tree, to: next).isEmpty)
    }
    func testHardLinksReplacementDeletionAndSessionBoundary() throws {
        try put("first.txt")
        XCTAssertEqual(link(root.appendingPathComponent("first.txt").path, root.appendingPathComponent("alias.txt").path), 0)
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        let first = try identity(snapshot, "first.txt"), alias = try identity(snapshot, "alias.txt")
        XCTAssertNotEqual(first, alias)
        try FileManager.default.moveItem(at: root.appendingPathComponent("alias.txt"), to: root.appendingPathComponent("renamed.txt"))
        snapshot = try publish(writer, snapshot, &tree, paths: ["alias.txt", "renamed.txt"])
        XCTAssertNotEqual(try identity(snapshot, "renamed.txt"), alias, "Ambiguous hard-link moves get a new entry ID")
        XCTAssertEqual(try identity(snapshot, "first.txt"), first)
        XCTAssertNil(snapshot.path(for: alias))
        try put("replacement.txt")
        XCTAssertEqual(rename(root.appendingPathComponent("replacement.txt").path, root.appendingPathComponent("first.txt").path), 0)
        snapshot = try publish(writer, snapshot, &tree, paths: ["first.txt"])
        let replaced = try identity(snapshot, "first.txt")
        XCTAssertNotEqual(replaced, first)
        try FileManager.default.removeItem(at: root.appendingPathComponent("first.txt"))
        snapshot = try publish(writer, snapshot, &tree, paths: ["first.txt"])
        XCTAssertNil(snapshot.path(for: replaced))
        try put("first.txt")
        snapshot = try publish(writer, snapshot, &tree, paths: ["first.txt"])
        XCTAssertNotEqual(try identity(snapshot, "first.txt"), replaced)
        let restarted = try PagedFileIndexSnapshot.initial(manifest: snapshot.manifest, tree: tree)
        XCTAssertNotEqual(restarted.identitySession, snapshot.identitySession)
        XCTAssertNil(restarted.path(for: try identity(snapshot, "first.txt")))
    }
    func testBirthObservationPreventsInodeReuseAndFailedCandidateDoesNotPublishIdentity() throws {
        try put("file.txt")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        let path = root.path + "/file.txt", original = try identity(snapshot, "file.txt")
        let before = tree
        var entry = try XCTUnwrap(tree.entries[path]), info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        info.st_birthtimespec.tv_sec += 1
        entry.observation = EntryObservation(info)
        tree.entries[path] = entry
        let changes = DeltaSegment.changes(from: before, to: tree)
        XCTAssertEqual(changes.count, 1, "Identical metadata with a changed birth observation still updates identity")
        enum Failure: Error { case injected }
        XCTAssertThrowsError(try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer.nextToken()) {
            if $0 == .beforeCommit { throw Failure.injected }
        })
        XCTAssertEqual(snapshot.path(for: original), path)
        XCTAssertEqual(try store.status().token, snapshot.manifest.token)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer.nextToken())
        XCTAssertNotEqual(try identity(snapshot, "file.txt"), original)
        XCTAssertNil(snapshot.path(for: original))
    }
    func testCanonicalStartupReusesColumnsAndPreservesAllDiskRows() throws {
        for name in ["z/中文.txt", "a/cafe\u{301}.txt", "a/É.txt", "z/sub/a.png", "aaa.docx"] { try put(name) }
        let scanned = try scan(), canonical = try CanonicalScan(scanned)
        let tree = IncrementalTree(scanned, storage: store.directory.path)
        let reference = try tree.pack(token: scanned.search.token, startedAt: scanned.startedAt)
        XCTAssertEqual(canonical.scanned.search.archiveColumns(), reference.search.archiveColumns())
        XCTAssertEqual(canonical.scanned.parents, reference.parents)
        XCTAssertEqual(canonical.scanned.metadata, reference.metadata)
        let writer = try IndexWriter(directory: store.directory)
        let durable = try writer.commit(canonical.scanned), pages = try canonical.pages()
        let snapshot = PagedFileIndexSnapshot(manifest: durable.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: tree.entries.count, rebuiltSearchRows: tree.entries.count),
            identities: try EntryIdentities(pages: pages))
        XCTAssertEqual(try snapshot.materialized().search.archiveColumns(), reference.search.archiveColumns())
        XCTAssertEqual(try store.load().parents, reference.parents)
        for row in 0..<snapshot.count {
            XCTAssertEqual(snapshot.path(at: row), canonical.paths[row])
            XCTAssertEqual(snapshot.path(for: try XCTUnwrap(snapshot.identity(at: row))), canonical.paths[row])
        }
        var coordinates: [UInt64] = []
        let canonicalTree = IncrementalTree(canonical.scanned, storage: store.directory.path,
            onInsert: { local, _ in coordinates.append(local) })
        let fast = try EntryIdentities(orderedNodes: coordinates, entries: canonicalTree.entries)
        let referenceIDs = try EntryIdentities(pages: pages, entries: canonicalTree.entries)
        for path in canonical.paths {
            XCTAssertEqual(fast.identity(at: path)?.value, referenceIDs.identity(at: path)?.value)
            XCTAssertEqual(try fast.diskNode(at: path, root: root.path), try referenceIDs.diskNode(at: path, root: root.path))
        }
        XCTAssertEqual(try fast.diskNodes(root: root.path), try canonical.paths.compactMap { try referenceIDs.diskNode(at: $0, root: root.path) })
        XCTAssertThrowsError(try EntryIdentities(orderedNodes: Array(coordinates.dropLast()), entries: canonicalTree.entries))
        var wrong = coordinates; wrong[0] = 0
        XCTAssertThrowsError(try EntryIdentities(orderedNodes: wrong, entries: canonicalTree.entries))
        wrong = coordinates; wrong[1] = wrong[0]
        XCTAssertThrowsError(try EntryIdentities(orderedNodes: wrong, entries: canonicalTree.entries))
    }
    func testAdjacencyIsIndependentAcrossCopiesAndMatchesPrefixReference() throws {
        for name in ["tree/a/x", "tree/a/y", "tree/b/z", "tree-neighbor/keep", "other/keep"] { try put(name) }
        let tree = IncrementalTree(try scan(), storage: store.directory.path)
        var copy = tree.entries
        let prefix = root.path + "/tree"
        let expected = Set(tree.entries.keys.filter { inside($0, prefix) })
        XCTAssertEqual(Set(copy.subtree(at: prefix)), expected)
        for path in copy.subtree(at: prefix) { copy[path] = nil }
        XCTAssertTrue(copy.subtree(at: prefix).isEmpty)
        XCTAssertEqual(Set(tree.entries.subtree(at: prefix)), expected)
        XCTAssertNotNil(copy[root.path + "/tree-neighbor/keep"])
        // Child-first replay must also retain adjacency until its parent arrives.
        let leaf = try XCTUnwrap(tree.entries[root.path + "/tree/a/x"])
        copy[root.path + "/new/deep/file"] = leaf
        copy[root.path + "/new/deep"] = tree.entries[root.path + "/tree/a"]
        XCTAssertEqual(Set(copy.subtree(at: root.path + "/new")), [root.path + "/new/deep", root.path + "/new/deep/file"])
    }

    func testRecycledLocalSlotsNeverResurrectDeletedStableIDs() throws {
        try put("old.txt"); try put("keep.txt")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        let held = snapshot, old = try identity(snapshot, "old.txt"), keep = try identity(snapshot, "keep.txt")
        let oldLocal = try XCTUnwrap(tree.entries.localNode(at: root.path + "/old.txt"))
        let oldTree = tree
        let entry = try XCTUnwrap(tree.entries[root.path + "/old.txt"])
        tree.entries[root.path + "/old.txt"] = nil
        // Missing observations prohibit move correlation, even with an identical inode.
        tree.entries[root.path + "/new.txt"] = TreeEntry(kind: entry.kind, metadata: entry.metadata)
        XCTAssertEqual(tree.entries.localNode(at: root.path + "/new.txt"), oldLocal)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(from: oldTree, to: tree), token: writer.nextToken())
        XCTAssertNil(snapshot.path(for: old))
        XCTAssertNotEqual(try identity(snapshot, "new.txt"), old)
        XCTAssertEqual(try identity(snapshot, "keep.txt"), keep)
        XCTAssertEqual(held.path(for: old), root.path + "/old.txt")
    }

    func testFullReconciliationRebindsReorderedCoordinatesAndOldSelections() throws {
        try put("directory/file.txt"); try put("unchanged.txt"); try put("gone.txt")
        let writer = try IndexWriter(directory: store.directory)
        let (before, snapshot) = try initial(writer)
        let child = try identity(snapshot, "directory/file.txt"), unchanged = try identity(snapshot, "unchanged.txt")
        let gone = try identity(snapshot, "gone.txt")
        try FileManager.default.moveItem(at: root.appendingPathComponent("directory"), to: root.appendingPathComponent("moved"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.txt"))
        try put("new/deep/file.txt")
        var replacement = IncrementalTree(try scan(), storage: store.directory.path)
        // Force a different local ordering, independent of filesystem enumeration order.
        var reordered = EntryTable(root: root.path)
        for (path, entry) in replacement.entries.sorted(by: { $0.key > $1.key }) { reordered[path] = entry }
        replacement.entries = reordered
        XCTAssertNotEqual(before.entries.lineage, replacement.entries.lineage)
        let result = try writer.commitPaged(previous: snapshot, replacement: replacement,
            changes: DeltaSegment.changes(from: before, to: replacement), token: writer.nextToken())
        XCTAssertEqual(try identity(result, "moved/file.txt"), child)
        XCTAssertEqual(try identity(result, "unchanged.txt"), unchanged)
        XCTAssertNil(result.path(for: gone))
        XCTAssertEqual(snapshot.path(for: gone), root.path + "/gone.txt")
        XCTAssertEqual(snapshot.path(for: child), root.path + "/directory/file.txt")
        for row in 0..<result.count {
            XCTAssertEqual(result.path(for: try XCTUnwrap(result.identity(at: row))), result.path(at: row))
        }
    }

    func testLeadingCombiningScalarPathAndIdentityEdges() throws {
        let directory = "\u{301}目录", name = "\u{301}文件.txt"
        try put(directory + "/" + name)
        let scanned = try scan(), canonical = try CanonicalScan(scanned)
        let tree = IncrementalTree(canonical.scanned, storage: store.directory.path)
        let pages = try canonical.pages(), ids = try EntryIdentities(pages: pages, entries: tree.entries)
        let path = root.path + "/" + directory + "/" + name
        let id = try XCTUnwrap(ids.identity(at: path))
        XCTAssertEqual(ids.path(for: id), path)
        XCTAssertEqual(try ids.diskNode(at: path, root: root.path)?.name, name)
        var changed = tree.entries
        try changed.moveSubtree(from: root.path + "/" + directory, to: root.path + "/\u{302}moved")
        XCTAssertNotNil(changed[root.path + "/\u{302}moved/" + name])
        XCTAssertEqual(ids.path(for: id), path)
    }
}
