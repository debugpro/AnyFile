import XCTest
import SearchCore
@testable import FileIndex

final class SharedRecordTests: XCTestCase {
    private final class WeakPage { weak var value: EntryRecordPage?; init(_ page: EntryRecordPage?) { value = page } }
    private func entry(_ value: UInt64) -> TreeEntry {
        let m = EntryMetadata(device: UInt64.max, inode: 17, size: value,
            modificationSeconds: -Int64(value), modificationNanoseconds: 999_999_999, mode: 0o100644)
        return TreeEntry(kind: 3, metadata: m, observation: EntryObservation(object: ObjectObservation(device: m.device,
            inode: m.inode, birthSeconds: -99, birthNanoseconds: 999_999_999, generation: 42, type: 0o100000), links: 2))
    }
    private func fixture(_ count: Int) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var names = SnapshotBuilder(), metadata: [EntryMetadata] = []
        for row in 0..<count {
            try names.append(name: String(format: "file-%06d", row), kind: 3)
            metadata.append(entry(UInt64(row)).metadata)
        }
        let token = SnapshotToken(), date = Date()
        let scanned = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: names.finish(token: token), parents: [UInt32](repeating: .max, count: count), metadata: metadata)
        let tree = IncrementalTree(scanned, storage: "/storage")
        let manifest = IndexManifest(formatVersion: 1, token: token, root: tree.root, startedAt: date, completedAt: date,
            entryCount: count, coverage: ScanCoverage(), segment: "test.emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        return (tree, try PagedFileIndexSnapshot.initial(manifest: manifest, tree: tree))
    }
    private func assertShared(_ pages: [FilePage], with table: EntryTable, file: StaticString = #filePath, line: UInt = #line) {
        for page in pages {
            XCTAssertEqual(page.entries.ownedRecordCount, 0, file: file, line: line)
            XCTAssertEqual(page.entries.lineage, table.lineage, file: file, line: line)
            for (slot, number) in page.entries.pageNumbers.enumerated() {
                XCTAssertTrue(page.entries.recordPages[slot] === table.recordPage(number), file: file, line: line)
            }
        }
    }
    func testRecordStoreUniqueWritesCopiesAndReclamation() {
        var records = EntryRecordStore()
        records.set(entry(1), at: 1)
        let identity = ObjectIdentifier(records.page(0)!)
        records.set(entry(2), at: 1)
        XCTAssertEqual(identity, ObjectIdentifier(records.page(0)!), "unshared writes must not clone a page")
        let held = records
        records.set(entry(3), at: 1)
        XCTAssertNotEqual(identity, ObjectIdentifier(records.page(0)!))
        XCTAssertEqual(held.entry(1)?.metadata.size, 2)
        XCTAssertEqual(records.entry(1)?.metadata.size, 3)
        XCTAssertEqual(records.entry(1)?.observation, entry(3).observation)
        records.removePage(0)
        XCTAssertNil(records.page(0)); XCTAssertNotNil(held.page(0))
    }
    func testPageViewDoesNotRetainUnrelatedTreeRecords() throws {
        func view() throws -> (PageEntries, WeakPage) {
            var table = EntryTable()
            for row in 1...800 { table["/file-\(row)"] = entry(UInt64(row)) }
            let unrelated = WeakPage(table.recordPage(2))
            let view = try PageEntries(nodes: [1, 2], table: table)
            XCTAssertNotNil(unrelated.value)
            return (view, unrelated)
        }
        let (page, unrelated) = try view()
        XCTAssertNil(unrelated.value, "a tiny search view must not retain the entire tree's record directory")
        XCTAssertEqual(page[0].metadata.size, 1); XCTAssertEqual(page[1].metadata.size, 2)
    }
    func testRepeatedMetadataUpdatesRebindBothSidesOfSearchBoundaryAndReleaseOldPages() throws {
        var (tree, snapshot) = try fixture(8200)
        let held = snapshot, path = "/fixture/file-004096"
        let id = UInt32(try XCTUnwrap(tree.entries.localNode(at: path)))
        // Local node 4097 shares its 256-row record page with the preceding
        // search page's last row (node 4096). Neither view may pin stale pages.
        XCTAssertEqual(id, 4097)
        var obsolete: [WeakPage] = []
        for round in 1...50 {
            var next = tree
            next.entries[path] = entry(UInt64(round + 9000))
            let changes = DeltaSegment.changes(in: next, paths: [path])
            let candidate = try snapshot.applying(changes, root: tree.root, entries: next.entries)
            assertShared(candidate.pages, with: next.entries)
            let ids = try snapshot.identities!.applying(changes, root: tree.root, entries: next.entries)
            let nextSnapshot = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: candidate.pages,
                memoryUpdate: candidate.report, identities: ids)
            XCTAssertEqual(nextSnapshot.metadata(at: 4096).size, UInt64(round + 9000))
            XCTAssertEqual(nextSnapshot.metadata(at: 4095).size, 4095)
            XCTAssertEqual(held.metadata(at: 4096).size, 4096)
            if round > 1 { obsolete.append(WeakPage(tree.entries.recordPage(id >> 8))) }
            tree = next; snapshot = nextSnapshot
        }
        XCTAssertTrue(obsolete.allSatisfy { $0.value == nil }, "unchanged search pages must not accumulate old record generations")
        assertShared(snapshot.pages, with: tree.entries)
        XCTAssertEqual(held.metadata(at: 4096).size, 4096)
    }
    func testIdentityRestorationRebindsOnlyVerifiedRecordsAndKeepsProvisionalReader() throws {
        var (tree, provisional) = try fixture(600)
        let oldPages = provisional.pages, path = "/fixture/file-000257"
        let id = UInt32(try XCTUnwrap(tree.entries.localNode(at: path)))
        XCTAssertNil(provisional.pages[0].entries[257].observation)
        let before = tree.entries[path]!
        let observation = entry(1).observation!
        _ = try tree.entries.restoreIdentity(observation, at: path)
        let verified = try oldPages.map { try $0.rebinding(to: tree.entries) }
        assertShared(verified, with: tree.entries)
        XCTAssertEqual(verified[0].entries[257].observation, observation)
        XCTAssertNil(oldPages[0].entries[257].observation)
        XCTAssertEqual(verified[0].entries[257].metadata, before.metadata)
        XCTAssertTrue(verified[0].search === provisional.pages[0].search)
        XCTAssertFalse(oldPages[0].entries.recordPages[Int(id >> 8)] === tree.entries.recordPage(id >> 8))
    }
    func testFreshCoordinateSpaceAndRecycledSlotsNeverReadOldRecords() throws {
        let (tree, old) = try fixture(520)
        var replacement = tree, reordered = EntryTable(root: tree.root)
        for (path, value) in tree.entries.sorted(by: { $0.key > $1.key }) { reordered[path] = value }
        replacement.entries = reordered
        let rebound = try old.applying([], root: tree.root, entries: replacement.entries)
        assertShared(rebound.pages, with: replacement.entries)
        XCTAssertEqual(rebound.pages.flatMap(\.entries).map(\.metadata), old.pages.flatMap(\.entries).map(\.metadata))
        let path = "/fixture/file-000010", local = try XCTUnwrap(replacement.entries.localNode(at: path))
        replacement.entries[path] = nil; replacement.entries["/fixture/new"] = entry(99999)
        XCTAssertEqual(replacement.entries.localNode(at: "/fixture/new"), local)
        let changes = DeltaSegment.changes(from: tree, to: replacement)
        let changed = try old.applying(changes, root: tree.root, entries: replacement.entries)
        assertShared(changed.pages, with: replacement.entries)
        XCTAssertFalse(changed.pages.flatMap(\.paths).contains(path))
        let newPage = try XCTUnwrap(changed.pages.first { $0.paths.contains("/fixture/new") })
        let row = try XCTUnwrap(newPage.paths.firstIndex(of: "/fixture/new"))
        XCTAssertEqual(newPage.entries[row].metadata.size, 99999)
        XCTAssertEqual(old.metadata(at: 10).size, 10)
        var forged = tree
        forged.entries[path] = entry(7)
        XCTAssertThrowsError(try old.applying([DeltaChange(relativePath: "file-000010", entry: entry(8))],
            root: tree.root, entries: forged.entries))
        XCTAssertThrowsError(try old.applying([DeltaChange(relativePath: "new", entry: entry(8))],
            root: tree.root, entries: forged.entries))
        XCTAssertThrowsError(try old.applying([DeltaChange(relativePath: "file-000010", entry: nil)],
            root: tree.root, entries: forged.entries))
    }
}
