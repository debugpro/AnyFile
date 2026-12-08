import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class VerifiedPageUpdateTests: XCTestCase {
    private func entry(_ inode: UInt64, size: UInt64 = 1, kind: UInt8 = 3) -> TreeEntry {
        let mode: UInt32 = kind == 1 ? 0o040755 : kind == 2 ? 0o120777 : 0o100644
        return TreeEntry(kind: kind, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 100, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: 1))
    }
    private func fixture() throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var names = SnapshotBuilder(), records: [TreeEntry] = [], parents: [UInt32] = []
        func append(_ name: String, _ value: TreeEntry, parent: UInt32 = .max) throws {
            try names.append(name: name, kind: value.kind); records.append(value); parents.append(parent)
        }
        for group in 0..<4 {
            let parent = UInt32(records.count)
            try append("group-\(group)", entry(UInt64(group + 1), kind: 1))
            for i in stride(from: group, to: 8200, by: 4) {
                try append("file-\(i).txt", entry(UInt64(i + 100)), parent: parent)
            }
        }
        try append("é.txt", entry(90000)); try append("\u{301}leading.txt", entry(90001))
        let token = SnapshotToken(), date = Date()
        let scan = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: names.finish(token: token), parents: parents, metadata: records.map(\.metadata),
            observations: records.map { $0.observation! })
        let tree = IncrementalTree(scan, storage: "/storage")
        let manifest = IndexManifest(formatVersion: 1, token: token, root: scan.root, startedAt: date,
            completedAt: date, entryCount: records.count, coverage: ScanCoverage(),
            segment: token.identity.uuidString + ".emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        return (tree, try PagedFileIndexSnapshot.initial(manifest: manifest, tree: tree))
    }
    private func reference(_ old: IncrementalTree, _ new: IncrementalTree) -> [DeltaChange] {
        DeltaSegment.reconciliationChanges(from: old, to: new, touching: Set(old.entries.keys).union(new.entries.keys))
    }
    private func same(_ actual: [FilePage], _ expected: [FilePage],
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (left, right) in zip(actual, expected) {
            XCTAssertEqual(left.paths.count, right.paths.count, file: file, line: line)
            for row in 0..<min(left.paths.count, right.paths.count) {
                XCTAssertEqual(Data(left.paths[row].utf8), Data(right.paths[row].utf8), file: file, line: line)
                XCTAssertEqual(Data(left.search.name(at: row).utf8), Data(right.search.name(at: row).utf8), file: file, line: line)
                XCTAssertEqual(left.search.kind(at: row), right.search.kind(at: row), file: file, line: line)
                XCTAssertTrue(observedEqual(left.entries[row], right.entries[row]), file: file, line: line)
            }
        }
    }
    func testMetadataAndKindChangesMatchIndependentArrayAndKeepHeldPages() throws {
        let (old, held) = try fixture()
        let heldFlat = try held.materialized()
        var changed = old
        for i in stride(from: 0, to: 8200, by: 3) {
            changed.entries["/fixture/group-\(i % 4)/file-\(i).txt"] = entry(UInt64(i + 100), size: 99)
        }
        var coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        XCTAssertNotNil(coordinate.verifiedLocalNodes(before: try XCTUnwrap(held.identities).entryTable, after: changed.entries))
        let updated = try held.applying(coordinate, root: old.root, entries: changed.entries)
        let expected = try held.applying(reference(old, changed), root: old.root, entries: changed.entries)
        same(updated.pages, expected.pages)
        XCTAssertEqual(updated.report.rebuiltSearchRows, 0)
        changed.entries["/fixture/group-1/file-1.txt"] = entry(101, kind: 2)
        coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let kinds = try held.applying(coordinate, root: old.root, entries: changed.entries)
        same(kinds.pages, try held.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
        XCTAssertGreaterThan(kinds.report.rebuiltSearchRows, 0)
        XCTAssertEqual(try held.materialized().metadata, heldFlat.metadata)
        XCTAssertEqual(try held.materialized().search.archiveColumns(), heldFlat.search.archiveColumns())
    }
    func testCreatesDeletesSubtreeMovesAndReusedSlotsMatchArrayAcrossPageBoundaries() throws {
        let (old, held) = try fixture()
        var changed = old
        for i in stride(from: 0, to: 8200, by: 17) {
            changed.entries["/fixture/group-\(i % 4)/file-\(i).txt"] = nil
        }
        for i in 0..<500 { changed.entries["/fixture/group-0/new-\(i)-🧑‍💻.txt"] = entry(UInt64(100000 + i)) }
        try changed.entries.moveSubtree(from: "/fixture/group-2", to: "/fixture/移动-e\u{301}")
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let actual = try held.applying(ReconciliationDeltaBatch.coordinates(coordinate), root: old.root, entries: changed.entries)
        same(actual.pages, try held.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
        XCTAssertEqual(actual.pages.reduce(0) { $0 + $1.paths.count }, changed.entries.count)
        XCTAssertNotNil(old.entries["/fixture/group-2/file-2.txt"])
        XCTAssertNil(changed.entries["/fixture/group-2/file-2.txt"])
        XCTAssertEqual(held.count, old.entries.count)
    }
    func testStaleReplacementCannotSkipDurableRecordValidation() throws {
        let (old, held) = try fixture()
        var changed = old
        changed.entries["/fixture/group-0/file-0.txt"] = entry(100, size: 99)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        var stale = changed
        stale.entries["/fixture/group-0/file-0.txt"] = entry(100, size: 101)
        XCTAssertNil(coordinate.verifiedLocalNodes(before: old.entries, after: stale.entries))
        XCTAssertThrowsError(try held.applying(coordinate, root: old.root, entries: stale.entries))
        XCTAssertThrowsError(try held.applying(reference(old, changed), root: old.root, entries: stale.entries))
        XCTAssertEqual(held.pages.reduce(0) { $0 + $1.paths.count }, old.entries.count)
    }
    func testMissingIdentitiesAndStaleBeforeViewsKeepPathFallback() throws {
        let (old, held) = try fixture()
        var changed = old
        changed.entries["/fixture/group-0/file-0.txt"] = entry(100, size: 99)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let noIDs = PagedFileIndexSnapshot(manifest: held.manifest, pages: held.pages, memoryUpdate: held.memoryUpdate)
        same(try noIDs.applying(coordinate, root: old.root, entries: changed.entries).pages,
             try noIDs.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
        var earlier = old
        earlier.entries["/fixture/group-1/file-1.txt"] = entry(101, size: 55)
        let earlierSnapshot = try PagedFileIndexSnapshot.initial(manifest: held.manifest, tree: earlier)
        XCTAssertNil(coordinate.verifiedLocalNodes(before: try XCTUnwrap(earlierSnapshot.identities).entryTable, after: changed.entries))
        same(try earlierSnapshot.applying(coordinate, root: old.root, entries: changed.entries).pages,
             try earlierSnapshot.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
    }
    func testCanonicalSpellingAliasesKeepExactArrayPathSemantics() throws {
        let (old, held) = try fixture()
        var changed = old
        changed.entries["/fixture/é.txt"] = nil
        changed.entries["/fixture/e\u{301}.txt"] = entry(90002, size: 99)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        XCTAssertTrue(coordinate.usesPathFallback)
        same(try held.applying(coordinate, root: old.root, entries: changed.entries).pages,
             try held.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
    }
    private struct AlternateEntryBatch: DeltaBatch {
        let base: CoordinateDeltaBatch
        let replacement: TreeEntry?
        var startIndex: Int { 0 }
        var endIndex: Int { base.count }
        subscript(row: Int) -> DeltaChange { DeltaChange(relativePath: base[row].relativePath, entry: entry(at: row)) }
        func entry(at row: Int) -> TreeEntry? { row == 0 ? replacement : base.entry(at: row) }
        func fullPath(at row: Int, root: String) -> String { base.fullPath(at: row, root: root) }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    func testForwardedWitnessStillValidatesActualRecordAndObservation() throws {
        let (old, held) = try fixture()
        var changed = old
        changed.entries["/fixture/group-0/file-0.txt"] = entry(100, size: 99)
        let coordinate = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        XCTAssertEqual(coordinate.count, 1)
        var observationOnly = entry(100, size: 99)
        observationOnly.observation = EntryObservation(object: ObjectObservation(device: 1, inode: 100,
            birthSeconds: 101, birthNanoseconds: 4, generation: 5, type: 0o100000), links: 1)
        let replacements: [TreeEntry?] = [entry(100, size: 101), entry(99999, size: 99), observationOnly, nil]
        for replacement in replacements {
            let batch = AlternateEntryBatch(base: coordinate, replacement: replacement)
            XCTAssertNotNil(batch.verifiedLocalNodes(before: old.entries, after: changed.entries))
            XCTAssertThrowsError(try held.applying(batch, root: old.root, entries: changed.entries))
        }
        same(try held.applying(coordinate, root: old.root, entries: changed.entries).pages,
             try held.applying(reference(old, changed), root: old.root, entries: changed.entries).pages)
    }
}
