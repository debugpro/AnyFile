import XCTest
import SearchCore
@testable import FileIndex

final class ReconciliationTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false, size: UInt64 = 1, links: UInt16 = 1) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        let metadata = EntryMetadata(device: 1, inode: inode, size: size, modificationSeconds: 12,
                                     modificationNanoseconds: 123, mode: mode)
        return TreeEntry(kind: directory ? 1 : 3, metadata: metadata, observation: EntryObservation(
            object: ObjectObservation(device: 1, inode: inode, birthSeconds: 123,
                birthNanoseconds: 456, generation: 1, type: mode & 0o170000), links: links))
    }
    private func scan(_ rows: [(String, UInt32, TreeEntry)], coverage: ScanCoverage = ScanCoverage()) throws -> ScannedIndex {
        var builder = SnapshotBuilder()
        for row in rows { try builder.append(name: row.0, kind: row.2.kind) }
        return ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: coverage,
            search: builder.finish(), parents: rows.map { $0.1 }, metadata: rows.map { $0.2.metadata },
            observations: rows.map { $0.2.observation! })
    }
    private func changes(_ next: IncrementalTree, _ old: IncrementalTree) -> [DeltaChange] {
        DeltaSegment.changes(in: next, paths: next.changedPaths)
    }
    func testUnchangedAndSparseSweepsKeepMappedRecordsCoordinatesAndOldQueries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let rows = (0..<8300).map { (String(format: "file-%06d", $0), UInt32.max, entry(UInt64($0 + 1))) }
        let scanned = try scan(rows)
        _ = try writer.commit(scanned)
        var loaded = try PersistentIndexStore(directory: directory).loadTree()
        for i in rows.indices { _ = try loaded.tree.entries.restoreIdentity(rows[i].2.observation, name: rows[i].0, parent: 0) }
        let old = loaded.tree
        let held = try PagedFileIndexSnapshot.initial(manifest: loaded.manifest, tree: old)
        let same = try IncrementalTree(reconciling: scanned, previous: old)
        XCTAssertTrue(same.changedPaths.isEmpty)
        XCTAssertEqual(same.entries.lineage, old.entries.lineage)
        XCTAssertEqual(same.entries.mappedRecordRows, rows.count)
        for page in 0...32 { XCTAssertTrue(same.entries.recordPage(UInt32(page)) === old.entries.recordPage(UInt32(page))) }
        var updated = rows
        updated[4095].2 = entry(4096, size: 99)
        let next = try IncrementalTree(reconciling: scan(updated), previous: old)
        XCTAssertEqual(next.changedPaths, ["/fixture/file-004095"])
        XCTAssertEqual(next.entries.mappedRecordRows, rows.count - 1)
        let delta = changes(next, old)
        let pages = try held.applying(delta, root: old.root, entries: next.entries).pages
        let ids = try held.identities!.applying(delta, root: old.root, entries: next.entries)
        XCTAssertEqual(ids.identity(at: "/fixture/file-004095"), held.identities!.identity(at: "/fixture/file-004095"))
        XCTAssertEqual(pages.flatMap { $0.entries }.map { $0.metadata }, updated.map { $0.2.metadata })
        XCTAssertEqual(held.metadata(at: 4095).size, 1)
        XCTAssertEqual(old.entries.mappedRecordRows, rows.count)
    }
    func testMixedSweepMatchesFreshTreeDeltaAndPreservesMoveAndHardLinkIdentities() throws {
        let root: UInt32 = .max
        let before = try scan([("old", root, entry(1, directory: true)), ("child", 0, entry(2)),
            ("gone", 0, entry(3)), ("file-to-dir", root, entry(4)),
            ("dir-to-file", root, entry(5, directory: true)), ("nested", 4, entry(6)),
            ("hard-a", root, entry(7, links: 2)), ("hard-b", root, entry(7, links: 2)),
            ("\u{301}字", root, entry(8)), ("replace", root, entry(9))])
        let old = IncrementalTree(before, storage: "/db")
        let manifest = IndexManifest(formatVersion: 1, token: before.search.token, root: old.root,
            startedAt: Date(), completedAt: Date(), entryCount: old.entries.count, coverage: ScanCoverage(),
            segment: "test", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        let held = try PagedFileIndexSnapshot.initial(manifest: manifest, tree: old)
        let after = try scan([("new", root, entry(1, directory: true)), ("child", 0, entry(2, size: 2)),
            ("file-to-dir", root, entry(10, directory: true)), ("leaf", 2, entry(11)),
            ("dir-to-file", root, entry(12)), ("hard-b", root, entry(7, links: 2)),
            ("hard-c", root, entry(7, links: 2)), ("\u{301}字", root, entry(8, size: 99)), ("replace", root, entry(13))])
        let fresh = IncrementalTree(after, storage: "/db")
        let next = try IncrementalTree(reconciling: after, previous: old)
        try next.entries.validateHierarchy()
        XCTAssertEqual(next.entries, fresh.entries)
        let delta = changes(next, old), reference = DeltaSegment.changes(from: old, to: fresh)
        XCTAssertEqual(delta.map(\.relativePath), reference.map(\.relativePath))
        XCTAssertEqual(delta.map(\.entry), reference.map(\.entry))
        XCTAssertTrue(delta.contains { $0.relativePath.utf8.elementsEqual("\u{301}字".utf8) })
        let ids = try held.identities!.applying(delta, root: old.root, entries: next.entries)
        XCTAssertEqual(ids.identity(at: "/fixture/new/child"), held.identities!.identity(at: "/fixture/old/child"))
        XCTAssertEqual(ids.identity(at: "/fixture/hard-b"), held.identities!.identity(at: "/fixture/hard-b"))
        XCTAssertNotEqual(ids.identity(at: "/fixture/hard-c"), held.identities!.identity(at: "/fixture/hard-a"))
        XCTAssertNotEqual(ids.identity(at: "/fixture/replace"), held.identities!.identity(at: "/fixture/replace"))
        let pages = try held.applying(delta, root: old.root, entries: next.entries).pages
        XCTAssertEqual(pages.flatMap { Array($0.paths) }, fresh.entries.keys.sorted(by: recoveryPathPrecedes))
        XCTAssertNotNil(old.entries["/fixture/old/gone"])
        let empty = try IncrementalTree(reconciling: scan([]), previous: next)
        XCTAssertEqual(empty.entries.count, 0); XCTAssertEqual(empty.changedPaths.count, next.entries.count)
        try empty.entries.validateHierarchy()
    }
    func testScanValidationCoverageAndCanonicalEquivalentNames() throws {
        let root: UInt32 = .max
        var old = IncrementalTree(try scan([("é", root, entry(1, directory: true)), ("child", 0, entry(2)),
            ("removed", root, entry(3))]), storage: "/db")
        old.entries["/fixture/removed"] = nil // a recycled local coordinate is not a scan row
        var coverage = ScanCoverage(); coverage.reachedLimit = true
        let after = try scan([("e\u{301}", root, entry(1, directory: true)), ("added", 0, entry(4))], coverage: coverage)
        let next = try IncrementalTree(reconciling: after, previous: old)
        XCTAssertEqual(next.coverage, coverage)
        XCTAssertEqual(next.entries.localNode(at: "/fixture/é"), old.entries.localNode(at: "/fixture/é"))
        XCTAssertTrue(next.entries.keys.allSatisfy { $0.utf8.starts(with: "/fixture/é".utf8) })
        XCTAssertNil(next.entries["/fixture/é/child"])
        try next.entries.validateHierarchy()
        for rows: [(String, UInt32, TreeEntry)] in [
            [("a", 0, entry(1))], [("a", root, entry(1)), ("child", 0, entry(2))],
            [("a", root, entry(1)), ("a", root, entry(1))], [("../bad", root, entry(1))]
        ] { XCTAssertThrowsError(try IncrementalTree(reconciling: scan(rows), previous: old)) }
        XCTAssertNotNil(old.entries["/fixture/é/child"])
    }

    func testReplayRestoresSameObjectsAtRecycledCoordinatesWithoutChangingSelections() throws {
        let rows: [(String, UInt32, TreeEntry)] = [("dir", .max, entry(1, directory: true)),
            ("child", 0, entry(2)), ("sibling", .max, entry(3)), ("changed", .max, entry(4))]
        let scanned = try scan(rows), old = IncrementalTree(scanned, storage: "/db")
        let manifest = IndexManifest(formatVersion: 1, token: scanned.search.token, root: old.root,
            startedAt: Date(), completedAt: Date(), entryCount: old.entries.count, coverage: ScanCoverage(),
            segment: "test", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        let held = try PagedFileIndexSnapshot.initial(manifest: manifest, tree: old)
        // A stale sweep misses entries already in the latest live tree. Replaying
        // intervening events restores the exact same objects, but recycles slots.
        var next = try IncrementalTree(reconciling: scan([("changed", .max, entry(4, size: 9))]), previous: old)
        let touched = next.changedPaths
        for path in ["/fixture/dir", "/fixture/dir/child", "/fixture/sibling"] {
            next.entries[path] = old.entries[path]
        }
        XCTAssertEqual(next.entries.lineage, old.entries.lineage)
        XCTAssertNotEqual(next.entries.localNode(at: "/fixture/dir"), old.entries.localNode(at: "/fixture/dir"))
        try next.entries.validateHierarchy()
        let delta = DeltaSegment.reconciliationChanges(from: old, to: next, touching: touched)
        let ids = try held.identities!.applying(delta, root: old.root, entries: next.entries)
        let pages = try held.applying(delta, root: old.root, entries: next.entries).pages
        for path in old.entries.keys {
            let identity = try XCTUnwrap(held.identities!.identity(at: path))
            XCTAssertEqual(ids.identity(at: path), identity, path)
            XCTAssertEqual(ids.path(for: identity), path)
            XCTAssertEqual(held.path(for: identity), path, "old selection remains readable")
            XCTAssertEqual(try ids.diskNode(at: path, root: old.root), try held.identities!.diskNode(at: path, root: old.root))
        }
        XCTAssertEqual(pages.flatMap { Array($0.paths) }, old.entries.keys.sorted(by: recoveryPathPrecedes))
        for page in pages {
            for row in page.paths.indices { XCTAssertEqual(page.entries[row], next.entries[page.paths[row]]) }
        }
        // A subsequent ordinary edit must not encounter a missing identity parent.
        var edited = next
        edited.entries["/fixture/dir/new"] = entry(5)
        let later = DeltaSegment.changes(from: next, to: edited)
        let updated = try ids.applying(later, root: old.root, entries: edited.entries)
        XCTAssertNotNil(try updated.diskNode(at: "/fixture/dir/new", root: old.root))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let binding = RootBinding(root: old.root, device: 1, volumeUUID: "fixture", journalUUID: "fixture",
            mount: "/", relativeRoot: "fixture", object: rows[0].2.observation!.object)
        let position = RecoveryPosition(binding: binding, eventID: 123, lastFullScan: Date())
        _ = try writer.commit(CanonicalScan(scanned).scanned, recovery: .full(token: scanned.search.token,
            pages: held.pages, identities: held.identities!, position: position))
        let published = try writer.commitPaged(previous: held, replacement: next, changes: delta,
            token: writer.nextToken(), position: position)
        // Commit a later child creation, then reload both search rows and durable IDs.
        let final = try writer.commitPaged(previous: published, replacement: edited, changes: later,
            token: writer.nextToken(), position: position)
        var loaded = try PersistentIndexStore(directory: directory).loadTree()
        let restored = try writer.restoreIdentities(state: XCTUnwrap(writer.recoveryHeader()), tree: &loaded.tree)
        XCTAssertEqual(loaded.tree.entries, edited.entries)
        for path in edited.entries.keys {
            XCTAssertEqual(restored.identity(at: path), final.identities!.identity(at: path))
        }
    }
}
