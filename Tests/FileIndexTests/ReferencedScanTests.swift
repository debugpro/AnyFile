import XCTest
import SearchCore
@testable import FileIndex

final class ReferencedScanTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false, device: UInt64 = 1) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        return TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: device, inode: inode,
            size: inode, modificationSeconds: 12, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: device, inode: inode,
                birthSeconds: 4, birthNanoseconds: 5, generation: 6, type: mode & 0o170000), links: 1))
    }
    private func full(_ rows: [(String, UInt32, TreeEntry)]) throws -> ScannedIndex {
        var names = SnapshotBuilder()
        for r in rows { try names.append(name: r.0, kind: r.2.kind) }
        return ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: rows.map { $0.1 }, metadata: rows.map { $0.2.metadata },
            observations: rows.map { $0.2.observation! })
    }
    private func compact(_ scan: ScannedIndex, _ reference: EntryTable) throws -> ReferencedScan {
        var b = ReferencedScanBuilder(reference: reference)
        try DirectoryScan.full(scan).forEachRow { try b.append(name: $0, parent: $1, entry: $2) }
        return try b.finish(summary: DirectoryScan.full(scan).summary)
    }
    func testUnchangedRowsBorrowImmutableRecordsAndMergeIntoDifferentCoordinates() throws {
        let source = try full([("dir", .max, entry(1, directory: true)), ("é", 0, entry(2)),
            ("same", .max, entry(3)), ("\u{301}字", .max, entry(4))])
        var reference = IncrementalTree(source, storage: "/db")
        let borrowed = try compact(source, reference.entries)
        XCTAssertEqual(borrowed.changes.count, 0)
        // The scan must retain the source view even after deletion/reuse/updates.
        reference.entries["/fixture/same"] = nil
        reference.entries["/fixture/reused"] = entry(9)
        reference.entries["/fixture/dir/é"] = entry(10)
        var rows = 0
        try borrowed.forEachRow { name, parent, value in
            XCTAssertEqual(Array(name.utf8), Array(source.search.name(at: rows).utf8))
            XCTAssertEqual(parent, source.parents[rows]); XCTAssertEqual(value.metadata, source.metadata[rows])
            XCTAssertEqual(value.observation, source.observations![rows]); rows += 1
        }
        let newest = IncrementalTree(try full([("other", .max, entry(11)), ("dir", .max, entry(1, directory: true)),
            ("child", 1, entry(12))]), storage: "/db")
        let actual = try IncrementalTree(reconciling: .referenced(borrowed), previous: newest)
        let expected = try IncrementalTree(reconciling: source, previous: newest)
        XCTAssertEqual(actual.entries, expected.entries); XCTAssertEqual(actual.changedPaths, expected.changedPaths)
        XCTAssertEqual(actual.entries.lineage, newest.entries.lineage)
        try actual.entries.validateHierarchy()
        XCTAssertEqual(reference.entries["/fixture/dir/é"]?.metadata.inode, 10)
    }
    func testChangedParentsNewSubtreesRawUnicodeAndDevices() throws {
        let old = IncrementalTree(try full([("dir", .max, entry(1, directory: true)), ("same", 0, entry(2)),
            ("é", .max, entry(3)), ("remote", .max, entry(4, device: 2))]), storage: "/db")
        let source = try full([("dir", .max, entry(5, directory: true)), ("same", 0, entry(2)),
            ("e\u{301}", .max, entry(3)), ("remote", .max, entry(4, device: 2)),
            ("new", .max, entry(6, directory: true)), ("nested", 4, entry(7, directory: true)), ("file", 5, entry(8))])
        let scan = try compact(source, old.entries)
        XCTAssertEqual(scan.changes.map(\.row), [0, 2, 4, 5, 6])
        XCTAssertTrue(scan.changes[1].name.utf8.elementsEqual("e\u{301}".utf8))
        XCTAssertTrue(DirectoryScan.referenced(scan).containsDevice(otherThan: 1))
        let actual = try IncrementalTree(reconciling: .referenced(scan), previous: old)
        let expected = try IncrementalTree(reconciling: source, previous: old)
        XCTAssertEqual(actual.entries, expected.entries); XCTAssertEqual(actual.changedPaths, expected.changedPaths)
        try actual.entries.validateHierarchy()
        let empty = try compact(full([]), actual.entries)
        XCTAssertEqual(try IncrementalTree(reconciling: .referenced(empty), previous: actual).entries.count, 0)
        var malformed = ReferencedScanBuilder(reference: old.entries)
        XCTAssertThrowsError(try malformed.append(name: "a", parent: 0, entry: entry(1)))
        XCTAssertThrowsError(try malformed.append(name: "../a", parent: .max, entry: entry(1)))
        let duplicate = try compact(full([("a", .max, entry(1)), ("a", .max, entry(2))]), old.entries)
        XCTAssertThrowsError(try IncrementalTree(reconciling: .referenced(duplicate), previous: old))
    }
    func testRealTraversalParityExclusionsSymlinksLimitsAndDenseChanges() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root"), storage = root.appendingPathComponent("db")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try Data([1]).write(to: storage.appendingPathComponent("hidden"))
        for name in ["é", "e\u{301}-file", "\u{301}字.txt", "photo.PNG"] { try Data([1, 2]).write(to: root.appendingPathComponent(name)) }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: root.path)
        func fullScan(_ limit: Int = 100) throws -> ScannedIndex {
            try DirectoryIndexer.scan(root: root.path, excluding: storage.path, limit: limit, strict: false, token: SnapshotToken())
        }
        let first = try fullScan(), old = IncrementalTree(first, storage: storage.path)
        func check(_ limit: Int, reference: EntryTable) throws -> ReferencedScan {
            let scan = try DirectoryIndexer.referencedScan(root: root.path, excluding: storage.path, limit: limit,
                                                           strict: false, reference: reference)
            let expected = try fullScan(limit)
            let actual = try IncrementalTree(reconciling: .referenced(scan), previous: old)
            let full = try IncrementalTree(reconciling: expected, previous: old)
            XCTAssertEqual(actual.entries, full.entries); XCTAssertEqual(actual.coverage, full.coverage)
            XCTAssertEqual(actual.changedPaths, full.changedPaths)
            return scan
        }
        XCTAssertEqual(try check(100, reference: old.entries).changes.count, 0)
        let empty = EntryTable(root: old.root)
        XCTAssertEqual(try check(100, reference: empty).changes.count, first.search.count)
        XCTAssertTrue(try check(2, reference: old.entries).summary.coverage.reachedLimit)
        XCTAssertThrowsError(try DirectoryIndexer.referencedScan(root: root.path, excluding: storage.path,
            limit: 2, strict: true, reference: old.entries))
        try Data([1, 2, 3, 4]).write(to: root.appendingPathComponent("photo.PNG"))
        XCTAssertEqual(try check(100, reference: old.entries).changes.count, 1)
    }
}
