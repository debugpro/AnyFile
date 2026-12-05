import XCTest
import CryptoKit
import SearchCore
@testable import FileIndex

final class MappedEntryIdentitiesTests: XCTestCase {
    /// Identity columns are truly mapped and unlinked; tree/record inputs stay
    /// deliberately small so these tests exercise provenance and COW semantics.
    private func fixture() throws -> (EntryTable, MappedIdentityColumns) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("em-id-base-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = SnapshotToken(), session = UUID()
        var wire = BinaryWriter()
        for stable in [UInt64(90), 7, 50] { wire.integer(stable) }
        for row in [UInt32(1), 2, 0] { wire.integer(row) }
        let path = directory.appendingPathComponent("mapped-identities"); try wire.data.write(to: path)
        let bytes = try ReadOnlyMapping(url: path, expectedBytes: wire.data.count).bytes
        let identities = try MappedIdentityColumns(token: token, session: session, nextID: 100,
            stableIDs: ImmutableColumn<UInt64>(alignedLittleEndian: bytes.slice(0..<24)),
            rowsByStableID: ImmutableColumn<UInt32>(alignedLittleEndian: bytes.slice(24..<36)))
        var builder = SnapshotBuilder(), metadata = BinaryWriter(), observations = BinaryWriter()
        for (row, name) in ["d", "a", "z"].enumerated() {
            try builder.append(name: name, kind: row == 0 ? 1 : 3)
            metadata.integer(UInt64(1)); metadata.integer(UInt64(row + 1)); metadata.integer(UInt64(10))
            metadata.integer(Int64(20)); metadata.integer(UInt32(30)); metadata.integer(UInt32(row == 0 ? 0o040755 : 0o100644))
            observations.integer(Int64(100 + row)); observations.integer(UInt32(4)); observations.integer(UInt32(row + 1))
            observations.integer(UInt16(1)); observations.integer(UInt8(1))
            for _ in 0..<5 { observations.integer(UInt8(0)) }
        }
        let records = try MappedEntryRecords(metadata: ImmutableColumn(Array(metadata.data)), kinds: ImmutableColumn([1, 3, 3]),
            observations: ImmutableColumn(Array(observations.data)))
        let base = try MappedTreeBase(search: builder.finish(token: token), parents: ImmutableColumn([UInt32.max, 0, UInt32.max]),
            offsets: ImmutableColumn([0, 2, 3, 3, 3]), children: ImmutableColumn([0, 2, 1]),
            positions: ImmutableColumn([0, 2, 1]), unicodeParents: ImmutableColumn([0]), records: records)
        return (try EntryTable(root: "/fixture", base: base, records: records, identities: identities), identities)
    }
    private func emptyTree() -> IncrementalTree {
        let builder = SnapshotBuilder(), date = Date()
        return IncrementalTree(ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: builder.finish(), parents: [], metadata: []), storage: "/storage")
    }
    func testPristineMappedInitializationUsesExactBaseAndNoBindingPages() throws {
        let (entries, base) = try fixture(), ids = try EntryIdentities(base: base, entries: entries)
        XCTAssertTrue(base.isMapped); XCTAssertTrue(entries.mappedIdentityBase === base)
        XCTAssertEqual(ids.session, base.session); XCTAssertEqual(ids.token, base.token); XCTAssertEqual(ids.nextID, 100)
        XCTAssertEqual(ids.mappedIdentityRows, 3); XCTAssertEqual(ids.identityLocalPages, 0)
        XCTAssertEqual(ids.identityLocalOverlayBytes, 0); XCTAssertEqual(ids.identityReverseOverrides, 0)
        XCTAssertEqual(ids.identity(at: "/fixture/d")?.value, 90)
        XCTAssertEqual(ids.identity(at: "/fixture/d/a")?.value, 7)
        XCTAssertEqual(ids.identity(at: "/fixture/z")?.value, 50)
        XCTAssertEqual(ids.identity(atLocal: 2, lineage: entries.lineage)?.value, 7)
        XCTAssertEqual(ids.parentIdentity(atLocal: 2, lineage: entries.lineage)?.value, 90)
        XCTAssertNil(ids.parentIdentity(atLocal: 1, lineage: entries.lineage))
        XCTAssertNil(ids.identity(atLocal: 2, lineage: UUID()), "Foreign local coordinates cannot identify a row")
        XCTAssertNil(ids.parentIdentity(atLocal: 2, lineage: UUID()))
        XCTAssertNil(ids.identity(atLocal: UInt32.max, lineage: entries.lineage))
        XCTAssertEqual(try ids.diskNodes(root: "/fixture").map(\.id), [7, 50, 90])
        XCTAssertEqual(ids.record(at: "/fixture/d/a")?.observation?.object.birthSeconds, 101)
    }
    func testMappedInitializationRejectsOtherBaseOwnedTreeAndMutations() throws {
        let (entries, base) = try fixture()
        let identical = try MappedIdentityColumns(token: base.token, session: base.session, nextID: base.nextID,
            stableIDs: base.stableIDs, rowsByStableID: base.rowsByStableID)
        XCTAssertThrowsError(try EntryIdentities(base: identical, entries: entries))
        var owned = EntryTable(root: entries.root)
        for (path, value) in entries { owned[path] = value }
        XCTAssertThrowsError(try EntryIdentities(base: base, entries: owned))
        var moved = entries; try moved.moveSubtree(from: "/fixture/d", to: "/fixture/moved")
        XCTAssertThrowsError(try EntryIdentities(base: base, entries: moved))
        var modified = entries, entry = entries["/fixture/z"]!; entry.observation = nil; modified["/fixture/z"] = entry
        XCTAssertThrowsError(try EntryIdentities(base: base, entries: modified))
        var deleted = entries; deleted["/fixture/z"] = nil
        XCTAssertThrowsError(try EntryIdentities(base: base, entries: deleted))
    }
    func testMappedUpdatesAndCrossLineageRebindPreserveHeldIdentities() throws {
        let (entries, base) = try fixture(), ids = try EntryIdentities(base: base, entries: entries)
        var old = emptyTree(); old.entries = entries
        var changed = old; try changed.entries.moveSubtree(from: "/fixture/d", to: "/fixture/moved")
        changed.entries["/fixture/z"] = nil
        changed.entries["/fixture/added"] = entries["/fixture/z"]
        let changes = DeltaSegment.changes(from: old, to: changed)
        let updated = try ids.applying(changes, root: old.root, entries: changed.entries)
        XCTAssertEqual(updated.identity(at: "/fixture/moved/a")?.value, 7)
        XCTAssertEqual(updated.identity(at: "/fixture/added")?.value, 50)
        let movedLocal = try XCTUnwrap(changed.entries.localNode(at: "/fixture/moved/a"))
        XCTAssertEqual(updated.identity(atLocal: UInt32(movedLocal), lineage: changed.entries.lineage)?.value, 7)
        XCTAssertEqual(updated.parentIdentity(atLocal: UInt32(movedLocal), lineage: changed.entries.lineage)?.value, 90)
        XCTAssertEqual(ids.path(for: StableEntryID(session: ids.session, value: 7)), "/fixture/d/a")
        XCTAssertEqual(ids.path(for: StableEntryID(session: ids.session, value: 50)), "/fixture/z")
        var fresh = EntryTable(root: entries.root)
        for path in ["/fixture/added", "/fixture/moved/a", "/fixture/moved"] { fresh[path] = changed.entries[path] }
        XCTAssertNotEqual(fresh.lineage, entries.lineage)
        let rebound = try updated.applying([], root: old.root, entries: fresh)
        XCTAssertEqual(rebound.mappedIdentityRows, 0)
        XCTAssertEqual(try rebound.diskNodes(root: old.root), try updated.diskNodes(root: old.root))
        XCTAssertEqual(rebound.path(for: StableEntryID(session: ids.session, value: 7)), "/fixture/moved/a")
    }
    func testMappedDeltaMetadataRoundTripRestoresZeroIdentityOverrides() throws {
        let (entries, base) = try fixture(), oldIDs = try EntryIdentities(base: base, entries: entries)
        var old = emptyTree(); old.entries = entries
        let pages = try PagedFileIndexSnapshot.build(old), date = Date()
        let manifest = IndexManifest(formatVersion: 2, token: base.token, root: old.root, startedAt: date, completedAt: date,
            entryCount: 3, coverage: ScanCoverage(), segment: "base.emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: 3, rebuiltSearchRows: 3), identities: oldIDs)
        var replacement = old
        let previous = entries["/fixture/z"]!, item = previous.metadata
        replacement.entries["/fixture/z"] = TreeEntry(kind: previous.kind,
            metadata: EntryMetadata(device: item.device, inode: item.inode, size: 999, modificationSeconds: item.modificationSeconds,
                modificationNanoseconds: item.modificationNanoseconds, mode: item.mode), observation: previous.observation)
        let changes = DeltaSegment.changes(from: old, to: replacement)
        let expected = try oldIDs.applying(changes, root: old.root, entries: replacement.entries)
        let token = SnapshotToken(generation: base.token.generation + 1)
        let encoded = try IdentityDelta.encode(changes, previous: snapshot, identities: expected, token: token)
        let ref = DeltaReference(file: "tail.emdelta", bytes: encoded.data.count, parent: base.token, token: token,
            changeCount: encoded.operations, entryCount: replacement.entries.count)
        var actual = old, ids = oldIDs
        try IdentityDelta.apply(encoded.data, reference: ref, to: &actual, identities: &ids)
        XCTAssertEqual(ids.identityLocalPages, 0); XCTAssertEqual(ids.identityReverseOverrides, 0)
        XCTAssertEqual(ids.mappedIdentityRows, 3); XCTAssertEqual(ids.token, token)
        XCTAssertEqual(ids.identity(at: "/fixture/z")?.value, 50)
        XCTAssertEqual(actual.entries["/fixture/z"]?.metadata.size, 999)
        XCTAssertEqual(old.entries["/fixture/z"]?.metadata.size, 10)
        XCTAssertEqual(oldIDs.token, base.token)
        XCTAssertTrue(observedEqual(actual.entries["/fixture/z"], replacement.entries["/fixture/z"]))
    }
}
