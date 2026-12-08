import XCTest
import SearchCore
import BenchmarkSupport
@testable import FileIndex

final class PagedSnapshotTests: XCTestCase {
    func fixture(_ count: Int) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var builder = SnapshotBuilder(), metadata: [EntryMetadata] = []
        for i in 0..<count {
            try builder.append(name: String(format: "file-%06d.docx", i), kind: 3)
            metadata.append(EntryMetadata(device: 1, inode: UInt64(i + 1), size: 10, modificationSeconds: 1, modificationNanoseconds: 0, mode: 0o100644))
        }
        let token = SnapshotToken(), date = Date()
        let scanned = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: builder.finish(token: token), parents: [UInt32](repeating: .max, count: count), metadata: metadata)
        let tree = IncrementalTree(scanned, storage: "/storage")
        let manifest = IndexManifest(formatVersion: 1, token: token, root: scanned.root, startedAt: date, completedAt: date,
            entryCount: count, coverage: ScanCoverage(), segment: token.identity.uuidString + ".emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        return (tree, try PagedFileIndexSnapshot.initial(manifest: manifest, tree: tree))
    }
    func update(_ original: PagedFileIndexSnapshot, from old: IncrementalTree, to next: IncrementalTree) throws -> PagedFileIndexSnapshot {
        let changes = DeltaSegment.changes(from: old, to: next)
        let candidate = try original.applying(changes, root: next.root, entries: next.entries)
        let token = SnapshotToken(generation: original.manifest.token.generation + 1)
        let manifest = IndexManifest(formatVersion: 1, token: token, root: next.root, startedAt: Date(), completedAt: Date(), entryCount: next.entries.count,
            coverage: next.coverage, segment: token.identity.uuidString + ".emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        return PagedFileIndexSnapshot(manifest: manifest, pages: candidate.pages, memoryUpdate: candidate.report)
    }
    func assertMatches(_ snapshot: PagedFileIndexSnapshot, tree: IncrementalTree, file: StaticString = #filePath, line: UInt = #line) throws {
        let packed = try tree.pack(token: snapshot.manifest.token, startedAt: Date())
        let flat = try snapshot.materialized()
        XCTAssertEqual(flat.search.archiveColumns(), packed.search.archiveColumns(), file: file, line: line)
        XCTAssertEqual(flat.parents, packed.parents, file: file, line: line)
        XCTAssertEqual(flat.metadata, packed.metadata.materialized, file: file, line: line)
        // GUI row access must stay aligned through page splits, deletions and old snapshots.
        for row in 0..<snapshot.count {
            XCTAssertEqual(snapshot.metadata(at: row), packed.metadata[row], file: file, line: line)
        }
        for query in ["", "docx", "file-000", "中文", "unknown"] {
            let request = try SearchRequest(literal: query, topK: 100)
            let expected = ReferenceEngine.search(request, snapshot: packed.search)
            let result = try snapshot.query(request)
            XCTAssertEqual(result.allEntryIDs(), expected.ids, file: file, line: line)
            XCTAssertEqual(result.top, expected.top, file: file, line: line)
            for hit in result.top { XCTAssertEqual(snapshot.path(at: Int(hit.entryID - 1)), flat.path(at: Int(hit.entryID - 1))) }
        }
    }
    func testPackingLocatesSlashBeforeLeadingCombiningScalar() throws {
        let (_, original) = try fixture(1)
        let name = "\u{301}leading.txt"
        var builder = SnapshotBuilder()
        try builder.append(name: name, kind: 3)
        let page = FilePage(paths: ["/fixture/" + name], entries: original.pages[0].entries, search: builder.finish())
        let snapshot = PagedFileIndexSnapshot(manifest: original.manifest, pages: [page], memoryUpdate: original.memoryUpdate)
        let packed = try snapshot.materialized()
        XCTAssertEqual(packed.parents, [UInt32.max])
        XCTAssertEqual(packed.path(at: 0), "/fixture/" + name)
        XCTAssertEqual(packed.search.name(at: 0), name)
        XCTAssertEqual(packed.metadata, original.pages[0].entries.map(\.metadata))
    }
    func testMetadataChangeSharesSearchColumnsAndOldSnapshotSurvives() throws {
        let (old, original) = try fixture(10000)
        var next = old
        let path = "/fixture/file-005000.docx", item = next.entries[path]!.metadata
        next.entries[path] = TreeEntry(kind: 3, metadata: EntryMetadata(device: item.device, inode: item.inode, size: 999,
            modificationSeconds: 2, modificationNanoseconds: 0, mode: item.mode))
        let changed = try update(original, from: old, to: next)
        XCTAssertEqual(changed.memoryUpdate.reusedPages, 2)
        XCTAssertEqual(changed.memoryUpdate.rebuiltRows, 4096)
        XCTAssertEqual(changed.memoryUpdate.rebuiltSearchRows, 0)
        for i in original.pages.indices { XCTAssertTrue(original.pages[i].search === changed.pages[i].search) }
        XCTAssertEqual(old.entries[path]!.metadata.size, 10)
        try assertMatches(changed, tree: next)
        try assertMatches(original, tree: old)
    }
    func testPageBoundaryInsertsRenamesSplitsAndDeletesToEmpty() throws {
        let (old, original) = try fixture(9000)
        var next = old
        let value = old.entries["/fixture/file-000000.docx"]!
        for path in ["/fixture/aaa中文.docx", "/fixture/file-004095-new.docx", "/fixture/zzz.docx"] { next.entries[path] = value }
        next.entries["/fixture/file-004096.docx"] = nil
        let changed = try update(original, from: old, to: next)
        XCTAssertLessThan(changed.memoryUpdate.rebuiltSearchRows, 9003)
        try assertMatches(changed, tree: next)
        var small = next
        for path in next.entries.keys where !path.hasSuffix("zzz.docx") { small.entries[path] = nil }
        let collapsed = try update(changed, from: next, to: small)
        XCTAssertEqual(collapsed.pages.count, 1)
        try assertMatches(collapsed, tree: small)
        var empty = small; empty.entries["/fixture/zzz.docx"] = nil
        let cleared = try update(collapsed, from: small, to: empty)
        XCTAssertEqual(cleared.pages.count, 0)
        try assertMatches(cleared, tree: empty)
        let revived = try update(cleared, from: empty, to: old)
        try assertMatches(revived, tree: old)
    }
    func testShardedTableCopyAndIteratorExhaustion() throws {
        let (tree, _) = try fixture(1000)
        var copy = tree.entries
        for path in tree.entries.keys { copy[path] = nil }
        XCTAssertEqual(tree.entries.count, 1000); XCTAssertEqual(copy.count, 0)
        let iterator = copy.makeIterator()
        XCTAssertNil(iterator.next()); XCTAssertNil(iterator.next())
    }
    func testPagedCommitsCompactionAndRollbackPreserveDiskRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("em-pages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistentIndexStore(directory: directory), writer = try IndexWriter(directory: directory)
        let (initial, pages) = try fixture(256)
        let base = try writer.commit(initial.pack(token: writer.nextToken(), startedAt: Date()))
        var current = PagedFileIndexSnapshot(manifest: base.manifest, pages: pages.pages, memoryUpdate: pages.memoryUpdate, identities: pages.identities)
        let held = current, handle = try current.query(SearchRequest(literal: "docx"))
        var tree = initial
        let path = "/fixture/file-000100.docx", item = tree.entries[path]!.metadata
        enum Failure: Error { case injected }
        var trial = tree
        trial.entries[path] = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: item.inode, size: 999,
            modificationSeconds: 1, modificationNanoseconds: 0, mode: item.mode))
        XCTAssertThrowsError(try writer.commitPaged(previous: current, replacement: trial,
            changes: DeltaSegment.changes(from: tree, to: trial), token: writer.nextToken()) { if $0 == .beforeCommit { throw Failure.injected } })
        XCTAssertEqual(try store.load().manifest.token, current.manifest.token)
        for update in 1...34 {
            var next = tree
            next.entries[path] = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: item.inode, size: UInt64(update + 20),
                modificationSeconds: 1, modificationNanoseconds: 0, mode: item.mode))
            current = try writer.commitPaged(previous: current, replacement: next,
                changes: DeltaSegment.changes(from: tree, to: next), token: writer.nextToken())
            XCTAssertEqual(current.memoryUpdate.rebuiltSearchRows, 0)
            XCTAssertEqual(current.identity(at: 100), held.identity(at: 100))
            let loaded = try store.load(), flat = try current.materialized()
            XCTAssertEqual(flat.search.archiveColumns(), loaded.search.archiveColumns())
            XCTAssertEqual(flat.metadata, loaded.metadata)
            XCTAssertEqual(flat.parents, loaded.parents)
            XCTAssertEqual(current.manifest.token, loaded.manifest.token)
            if update == 33 { XCTAssertEqual(writer.lastWrite?.mode, "compaction") }
            tree = next
        }
        XCTAssertEqual(handle.snapshotToken, held.manifest.token)
        XCTAssertEqual(handle.totalCount, 256)
        XCTAssertEqual(try held.materialized().metadata[100].size, 10)
    }

    func testChangeJournalMatchesFullDifferenceForRealMutations() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("em-journal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base.appendingPathComponent("old/nested"), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: base.appendingPathComponent("old/nested/中文.txt"))
        let scanned = try DirectoryIndexer.scan(root: base.path, excluding: "/not-index", limit: 100, strict: true, token: SnapshotToken())
        var current = IncrementalTree(scanned, storage: "/not-index")
        let root = scanned.root
        for paths in [["old/nested/中文.txt"], ["old", "new"], ["new"]] {
            let before = current
            if paths.count == 2 { try FileManager.default.moveItem(atPath: root + "/old", toPath: root + "/new") }
            else if paths[0] == "new" { try FileManager.default.removeItem(atPath: root + "/new") }
            else { try Data("longer content".utf8).write(to: URL(fileURLWithPath: root + "/" + paths[0])) }
            _ = try current.refresh(paths: Set(paths.map { root + "/" + $0 }), limit: 100)
            let journal = DeltaSegment.changes(in: current, paths: current.changedPaths)
            let full = DeltaSegment.changes(from: before, to: current)
            XCTAssertEqual(journal.map(\.relativePath), full.map(\.relativePath))
            for (a, b) in zip(journal, full) { XCTAssertEqual(a.entry, b.entry) }
        }
        _ = try current.refresh(paths: [root + "/new"], limit: 100)
        XCTAssertTrue(current.changedPaths.isEmpty)
    }
}
