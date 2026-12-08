import XCTest
import CryptoKit
import SearchCore
@testable import FileIndex

final class TreeDeltaTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-tree-" + UUID().uuidString)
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
    func verify() throws {
        let loaded = try store.load(), fresh = try IncrementalTree(scan(), storage: store.directory.path).pack(token: loaded.manifest.token, startedAt: Date())
        XCTAssertEqual(loaded.search.archiveColumns(), fresh.search.archiveColumns())
        XCTAssertEqual(loaded.metadata, fresh.metadata.materialized); XCTAssertEqual(loaded.parents, fresh.parents)
        let direct = try store.loadTree()
        let pages = try checkedRecoveryPages(direct.tree, columns: direct.columns).pages
        let paged = try PagedFileIndexSnapshot(manifest: direct.manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: direct.tree.entries.count,
                rebuiltSearchRows: direct.tree.entries.count)).materialized()
        XCTAssertEqual(paged.manifest.token, loaded.manifest.token)
        XCTAssertEqual(paged.search.archiveColumns(), fresh.search.archiveColumns())
        XCTAssertEqual(paged.metadata, fresh.metadata.materialized); XCTAssertEqual(paged.parents, fresh.parents)
    }
    func checkedRecoveryPages(_ tree: IncrementalTree, columns: RecoverySearchColumns) throws -> (pages: [FilePage], report: SearchColumnReuseReport) {
        let result = try PagedFileIndexSnapshot.restoring(tree, columns: columns)
        let reference = try PagedFileIndexSnapshot.build(tree)
        // Compare original AND normalized bytes directly; materialized() normalizes again.
        XCTAssertEqual(result.pages.map { $0.search.archiveColumns() }, reference.map { $0.search.archiveColumns() })
        XCTAssertEqual(result.pages.flatMap(\.paths), reference.flatMap(\.paths))
        XCTAssertEqual(result.pages.flatMap(\.entries), reference.flatMap(\.entries))
        XCTAssertEqual(result.report.copiedRows + result.report.normalizedRows, tree.entries.count)
        return (result.pages, result.report)
    }
    func testRecoveryPathOrderMatchesIndependentUTF8Order() {
        let names = ["", "/", "a", "a-", "a/z", "a0", "a.", "中文", "é", "e\u{301}", "Σ", "ς", "🙂", "A", "a\n"]
        for a in names {
            for b in names {
                XCTAssertEqual(recoveryPathPrecedes(a, b), a.utf8.lexicographicallyPrecedes(b.utf8))
                XCTAssertEqual(recoveryPathEqual(a, b), a.utf8.elementsEqual(b.utf8))
            }
        }
        let prefix = String(repeating: "/长路径-segment", count: 80)
        let paths: [String] = (0..<600).map { (i: Int) in
            let name = names[(i * 13) % names.count]
            return "\(prefix)/\(name)/\(600 - i)"
        }
        XCTAssertEqual(paths.sorted(by: recoveryPathPrecedes).map { Array($0.utf8) },
                       paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { Array($0.utf8) })
    }
    func testRecoveryColumnsAcrossPagesMovesAndTypeChanges() throws {
        for i in 0..<4100 { try put(String(format: "old/nested/Café-中文-%05d.txt", i)) }
        try put("old/type.txt")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("moved"))
        try put("moved/nested/Café-中文-00000.txt", "changed metadata")
        try FileManager.default.removeItem(at: root.appendingPathComponent("moved/nested/Café-中文-00001.txt"))
        try put("moved/new.txt")
        try FileManager.default.removeItem(at: root.appendingPathComponent("moved/type.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.path + "/moved/type.txt", withDestinationPath: "new.txt")
        _ = try tree.refresh(paths: [root.path + "/old", root.path + "/moved"], limit: 10000)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        var loaded = try store.loadTree()
        let first = try checkedRecoveryPages(loaded.tree, columns: loaded.columns)
        XCTAssertGreaterThan(first.pages.count, 1)
        XCTAssertEqual(first.report.normalizedRows, 2) // renamed root and new file only
        XCTAssertEqual(loaded.tree.entries[root.path + "/moved/type.txt"]?.kind, 2)
        try verify()
        // Deleting/recreating a node must not accidentally borrow a different old row.
        let path = root.path + "/moved/nested/Café-中文-00002.txt"
        let entry = loaded.tree.entries[path]!
        loaded.tree.entries[path] = nil; loaded.tree.entries[path] = entry
        XCTAssertEqual(try checkedRecoveryPages(loaded.tree, columns: loaded.columns).report.normalizedRows, 3)
        // A second move back may safely reuse the original root name again.
        try FileManager.default.moveItem(at: root.appendingPathComponent("moved"), to: root.appendingPathComponent("old"))
        _ = try tree.refresh(paths: [root.path + "/old", root.path + "/moved"], limit: 10000)
        _ = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        let back = try store.loadTree()
        XCTAssertEqual(try checkedRecoveryPages(back.tree, columns: back.columns).report.normalizedRows, 1)
        try verify()
    }
    func testRecoveryPagesDoNotRetainBaseColumns() throws {
        try put("old/中文.txt")
        let writer = try IndexWriter(directory: store.directory)
        _ = try writer.commit(scan())
        weak var source: IndexSnapshot?
        var pages: [FilePage] = []
        do {
            let loaded = try store.loadTree()
            source = loaded.columns.source
            pages = try checkedRecoveryPages(loaded.tree, columns: loaded.columns).pages
        }
        XCTAssertNil(source)
        XCTAssertEqual(pages.flatMap(\.paths).count, 2)
    }
    func testDirectTreeRestoreEmptyAndUnsortedBase() throws {
        let writer = try IndexWriter(directory: store.directory)
        _ = try writer.commit(scan())
        let empty = try store.loadTree()
        XCTAssertTrue(try checkedRecoveryPages(empty.tree, columns: empty.columns).pages.isEmpty)
        // Scan order need not be path order. Pages must match the canonical full pack.
        for name in ["z/中文.txt", "a/image.png", "a/nested/é", "a-neighbor/file"] { try put(name) }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: "a")
        let saved = try writer.commit(scan())
        let direct = try store.loadTree()
        let reuse = try checkedRecoveryPages(direct.tree, columns: direct.columns).report
        XCTAssertEqual(reuse.normalizedRows, 0); XCTAssertEqual(reuse.copiedRows, saved.search.count)
        let expected = try IncrementalTree(scan(), storage: writer.storage).pack(token: saved.manifest.token, startedAt: Date())
        let actual = try PagedFileIndexSnapshot.initial(manifest: direct.manifest, tree: direct.tree).materialized()
        XCTAssertEqual(actual.search.archiveColumns(), expected.search.archiveColumns())
        XCTAssertEqual(actual.parents, expected.parents); XCTAssertEqual(actual.metadata, expected.metadata.materialized)
    }
    func testDirectTreeRestoreRejectsIncompleteHierarchy() throws {
        try put("file")
        let writer = try IndexWriter(directory: store.directory), scanned = try scan()
        let original = try writer.commit(scanned), token = try writer.nextToken()
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        for path in ["missing/child", "file/child"] {
            let data = try DeltaSegment.encode([DeltaChange(relativePath: path, entry: TreeEntry(kind: 3, metadata: scanned.metadata[0]))],
                parent: original.manifest.token, token: token)
            let reference = DeltaReference(file: token.identity.uuidString + ".emdelta", bytes: data.count,
                parent: original.manifest.token, token: token, changeCount: 1, entryCount: 2)
            try data.write(to: store.directory.appendingPathComponent(reference.file))
            let m = original.manifest
            try database.replace(IndexManifest(formatVersion: 2, token: token, root: m.root, startedAt: m.startedAt,
                completedAt: m.completedAt, entryCount: 2, coverage: m.coverage, segment: m.segment,
                segmentBytes: m.segmentBytes, normalization: m.normalization,
                base: BaseSegmentReference(token: m.token, entryCount: m.entryCount), deltas: [reference]))
            XCTAssertThrowsError(try store.loadTree())
            XCTAssertThrowsError(try store.load())
        }
    }
    func testDirectTreeReaderLeaseAndOwnedTreeSurviveReclamation() throws {
        try put("old/file")
        let writer = try IndexWriter(directory: store.directory)
        let original = try writer.commit(scan())
        try put("new/file")
        let held = try store.loadTree { manifest in
            XCTAssertEqual(manifest.token, original.manifest.token)
            _ = try writer.commit(self.scan())
            XCTAssertTrue(writer.lastWrite!.reclamation.deferred)
            XCTAssertTrue(FileManager.default.fileExists(atPath: self.store.directory.appendingPathComponent(manifest.segment).path))
        }
        XCTAssertEqual(writer.collectGarbage().removedFiles, 1)
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("offline"))
        XCTAssertEqual(held.tree.entries.count, 2)
        XCTAssertNotNil(held.tree.entries[root.path + "/old/file"])
        XCTAssertNil(held.tree.entries[root.path + "/new/file"])
        XCTAssertEqual(try checkedRecoveryPages(held.tree, columns: held.columns).pages.flatMap(\.paths).count, 2)
        XCTAssertEqual(try store.loadTree().tree.entries.count, 4)
    }
    func testNodeMovesPreserveCopiesIteratorsAndRejectInvalidEdges() throws {
        try put("old/nested/中文.txt"); try put("keep/file")
        let tree = IncrementalTree(try scan(), storage: store.directory.path)
        var copy = tree.entries
        let iterator = copy.makeIterator()
        try copy.moveSubtree(from: root.path + "/old", to: root.path + "/moved")
        XCTAssertNotNil(copy[root.path + "/moved/nested/中文.txt"])
        XCTAssertNil(copy[root.path + "/old"])
        XCTAssertNotNil(tree.entries[root.path + "/old/nested/中文.txt"])
        var oldPaths = Set<String>()
        while let row = iterator.next() { oldPaths.insert(row.key) }
        XCTAssertEqual(oldPaths, Set(tree.entries.keys))
        for (source, destination) in [("moved", "moved/nested/cycle"), ("moved", "keep"),
                                      ("moved", "missing/child"), ("keep/file", "file-moved")] {
            XCTAssertThrowsError(try copy.moveSubtree(from: root.path + "/" + source, to: root.path + "/" + destination))
        }
        let held = copy
        for path in copy.subtree(at: root.path + "/moved") { copy[path] = nil }
        XCTAssertEqual(copy.count, 2)
        XCTAssertEqual(held.count, tree.entries.count)
        XCTAssertTrue(copy.subtree(at: root.path + "/moved").isEmpty)
        let leaf = tree.entries[root.path + "/keep/file"]!
        copy[root.path + "/placeholder/child/file"] = leaf
        XCTAssertNil(copy[root.path + "/placeholder"])
        copy[root.path + "/placeholder/child/file"] = nil
        XCTAssertTrue(copy.subtree(at: root.path + "/placeholder").isEmpty)
    }
    func testSubtreeDeltaWithNestedEditsDeletionCreationAndLegacyTail() throws {
        for name in ["old/nested/a", "old/nested/b", "old/deleted", "old-neighbor/keep"] { try put(name) }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/old/link", withDestinationPath: "nested/a")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        let held = snapshot
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("renamed"))
        try put("renamed/nested/b", "changed content is longer")
        try put("renamed/new", "created during move")
        try FileManager.default.removeItem(at: root.appendingPathComponent("renamed/deleted"))
        _ = try tree.refresh(paths: [root.path + "/old", root.path + "/renamed"], limit: 10000)
        XCTAssertEqual(tree.relocatedSubtrees, 1)
        let changes = DeltaSegment.changes(in: tree, paths: tree.changedPaths)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree, changes: changes, token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 1)
        XCTAssertLessThan(writer.lastWrite!.encodedOperations!, changes.count)
        let first = try XCTUnwrap(snapshot.manifest.deltas?.last)
        XCTAssertEqual(try Data(contentsOf: store.directory.appendingPathComponent(first.file)).prefix(8), SubtreeDelta.magic)
        XCTAssertNotNil(held.entry(atPath: root.path + "/old/nested/a"))
        XCTAssertNil(held.entry(atPath: root.path + "/renamed/nested/a"))
        try verify()
        try put("renamed/nested/a", "ordinary metadata update")
        _ = try tree.refresh(paths: [root.path + "/renamed/nested/a"], limit: 10000)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        let last = try XCTUnwrap(snapshot.manifest.deltas?.last)
        XCTAssertEqual(try Data(contentsOf: store.directory.appendingPathComponent(last.file)).prefix(8), DeltaSegment.magic)
        try verify()
    }
    func testDirectorySwapAndNewParentUseExactFallback() throws {
        try put("a/one"); try put("b/two")
        let writer = try IndexWriter(directory: store.directory)
        var (tree, snapshot) = try initial(writer)
        try FileManager.default.moveItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("temporary"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("b"), to: root.appendingPathComponent("a"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("temporary"), to: root.appendingPathComponent("b"))
        _ = try tree.refresh(paths: [root.path + "/a", root.path + "/b"], limit: 10000)
        snapshot = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 0); try verify()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("new-parent"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("new-parent/a"))
        _ = try tree.refresh(paths: [root.path + "/a", root.path + "/new-parent"], limit: 10000)
        _ = try writer.commitPaged(previous: snapshot, replacement: tree,
            changes: DeltaSegment.changes(in: tree, paths: tree.changedPaths), token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.subtreeMoves, 0); try verify()
    }
    func testMoveDecoderRejectsInvalidPlansAndDamagedPayloads() throws {
        try put("old/nested/file"); try put("occupied/file")
        let writer = try IndexWriter(directory: store.directory), (tree, snapshot) = try initial(writer)
        let token = SnapshotToken(generation: snapshot.manifest.token.generation + 1)
        func encode(_ moves: [(String, String)], ordinaryFirst: Bool = false, legacy: Bool = false) throws -> (Data, DeltaReference) {
            var payload = BinaryWriter()
            payload.bytes(try JSONEncoder().encode(DeltaHeader(parent: snapshot.manifest.token, token: token)))
            payload.integer(UInt64(moves.count + (ordinaryFirst ? 1 : 0)))
            if ordinaryFirst { DeltaSegment.append(DeltaChange(relativePath: "occupied/file", entry: tree.entries[root.path + "/occupied/file"]), to: &payload) }
            for (source, destination) in moves {
                payload.bytes(Data(source.utf8)); payload.integer(UInt8(2)); payload.bytes(Data(destination.utf8))
            }
            let data = (legacy ? DeltaSegment.magic : SubtreeDelta.magic) + Data(SHA256.hash(data: payload.data)) + payload.data
            return (data, DeltaReference(file: token.identity.uuidString + ".emdelta", bytes: data.count,
                parent: snapshot.manifest.token, token: token, changeCount: moves.count + (ordinaryFirst ? 1 : 0), entryCount: tree.entries.count))
        }
        let invalid = [[("old", "old/nested/cycle")], [("old", "occupied")], [("old", "absent/child")],
                       [("old/nested/file", "file")], [("missing", "new")], [("old", "../escape")],
                       [("old", "renamed"), ("renamed/nested", "other")]]
        for moves in invalid {
            let (data, reference) = try encode(moves); var candidate = tree
            XCTAssertThrowsError(try DeltaSegment.apply(data, reference: reference, to: &candidate))
        }
        for (ordinary, legacy) in [(true, false), (false, true)] {
            let (data, reference) = try encode([("old", "renamed")], ordinaryFirst: ordinary, legacy: legacy)
            var candidate = tree
            XCTAssertThrowsError(try DeltaSegment.apply(data, reference: reference, to: &candidate))
        }
        var (data, reference) = try encode([("old", "renamed")])
        var candidate = tree
        try DeltaSegment.apply(data, reference: reference, to: &candidate)
        XCTAssertNotNil(candidate.entries[root.path + "/renamed/nested/file"])
        XCTAssertNotNil(tree.entries[root.path + "/old/nested/file"])
        data[data.count - 1] ^= 1
        XCTAssertThrowsError(try DeltaSegment.apply(data, reference: reference, to: &candidate))
    }
}
