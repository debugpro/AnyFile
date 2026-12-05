import XCTest
import CryptoKit
import SearchCore
@testable import FileIndex

final class IdentityDeltaTests: XCTestCase {
    private let root = "/fixture"
    private func entry(_ inode: UInt64, directory: Bool = false, size: UInt64 = 10,
                       birth: Int64 = 100, generation: UInt32 = 1, links: UInt16 = 1,
                       observed: Bool = true) -> TreeEntry {
        let mode: UInt32 = directory ? 0o040755 : 0o100644
        let metadata = EntryMetadata(device: 1, inode: inode, size: size, modificationSeconds: 2,
                                     modificationNanoseconds: 3, mode: mode)
        let observation = observed ? EntryObservation(object: ObjectObservation(device: 1, inode: inode,
            birthSeconds: birth, birthNanoseconds: 4, generation: generation, type: mode & 0o170000), links: links) : nil
        return TreeEntry(kind: directory ? 1 : 3, metadata: metadata, observation: observation)
    }
    private func fixture(_ records: [(String, TreeEntry)]) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        let builder = SnapshotBuilder(), token = SnapshotToken(), now = Date()
        let scanned = ScannedIndex(root: root, startedAt: now, completedAt: now, coverage: ScanCoverage(),
            search: builder.finish(token: token), parents: [], metadata: [])
        var tree = IncrementalTree(scanned, storage: "/storage")
        for (path, entry) in records { tree.entries[root + "/" + path] = entry }
        try tree.entries.validateHierarchy()
        let pages = try PagedFileIndexSnapshot.build(tree)
        var ids = try EntryIdentities(pages: pages, entries: tree.entries); ids.setToken(token)
        return (tree, snapshot(tree, pages: pages, identities: ids, token: token))
    }
    private func snapshot(_ tree: IncrementalTree, pages: [FilePage], identities: EntryIdentities,
                          token: SnapshotToken) -> PagedFileIndexSnapshot {
        let date = Date()
        let manifest = IndexManifest(formatVersion: 2, token: token, root: root, startedAt: date, completedAt: date,
            entryCount: tree.entries.count, coverage: tree.coverage, segment: "fixture.emseg", segmentBytes: 40,
            normalization: "NFC-lowercase-NFC-v1")
        return PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: tree.entries.count,
                rebuiltSearchRows: tree.entries.count), identities: identities)
    }
    private func reference(_ data: Data, header: IdentityDeltaHeader, operations: Int, count: Int) -> DeltaReference {
        DeltaReference(file: "fixture.emdelta", bytes: data.count, parent: header.parent, token: header.token,
                       changeCount: operations, entryCount: count)
    }
    private func header(_ ids: EntryIdentities, nextID: UInt64? = nil) -> IdentityDeltaHeader {
        IdentityDeltaHeader(parent: ids.token!, token: SnapshotToken(generation: ids.token!.generation + 1),
            session: ids.session, priorNextID: ids.nextID, nextID: nextID ?? ids.nextID)
    }
    private func wire(_ header: IdentityDeltaHeader, operations: [(inout BinaryWriter) -> Void],
                      trailing: Bool = false) throws -> Data {
        var writer = BinaryWriter(); writer.bytes(try JSONEncoder().encode(header)); writer.integer(UInt64(operations.count))
        for operation in operations { operation(&writer) }
        if trailing { writer.integer(UInt8(99)) }
        return IdentityDelta.magic + Data(SHA256.hash(data: writer.data)) + writer.data
    }
    private func deletion(_ path: String, _ stable: UInt64) -> (inout BinaryWriter) -> Void {
        { output in output.bytes(Data(path.utf8)); output.integer(UInt8(0)); output.integer(stable) }
    }
    private func upsert(_ path: String, _ stable: UInt64, _ entry: TreeEntry) -> (inout BinaryWriter) -> Void {
        upsert(path, stable, 0, entry)
    }
    private func upsert(_ path: String, _ stable: UInt64, _ parent: UInt64,
                        _ entry: TreeEntry) -> (inout BinaryWriter) -> Void {
        { output in
            output.bytes(Data(path.utf8)); output.integer(UInt8(1)); output.integer(stable); output.integer(parent); output.integer(entry.kind)
            let m = entry.metadata
            output.integer(m.device); output.integer(m.inode); output.integer(m.size); output.integer(m.modificationSeconds)
            output.integer(m.modificationNanoseconds); output.integer(m.mode)
            output.integer(UInt8(entry.observation == nil ? 0 : 1))
            if let o = entry.observation {
                output.integer(o.object.birthSeconds); output.integer(o.object.birthNanoseconds)
                output.integer(o.object.generation); output.integer(o.links)
            }
        }
    }
    private func move(_ source: String, _ destination: String, _ stable: UInt64, _ parent: UInt64 = 0) -> (inout BinaryWriter) -> Void {
        { output in
            output.bytes(Data(source.utf8)); output.integer(UInt8(2)); output.bytes(Data(destination.utf8))
            output.integer(stable); output.integer(parent)
        }
    }
    private func assertSame(_ actual: IncrementalTree, _ ids: EntryIdentities,
                            _ expected: IncrementalTree, _ expectedIDs: EntryIdentities,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(actual.entries.count, expected.entries.count, file: file, line: line)
        XCTAssertEqual(ids.session, expectedIDs.session, file: file, line: line)
        XCTAssertEqual(ids.nextID, expectedIDs.nextID, file: file, line: line)
        for (path, entry) in expected.entries {
            XCTAssertTrue(observedEqual(actual.entries[path], entry), path, file: file, line: line)
            let id = expectedIDs.identity(at: path)
            XCTAssertNotNil(id, file: file, line: line)
            XCTAssertEqual(ids.identity(at: path), id, path, file: file, line: line)
            if let id { XCTAssertEqual(ids.path(for: id), path, file: file, line: line) }
        }
        XCTAssertEqual(try ids.diskNodes(root: root), try expectedIDs.diskNodes(root: root), file: file, line: line)
    }
    private func assertRejects(_ data: Data, header: IdentityDeltaHeader, operations: Int, count: Int,
                               tree: IncrementalTree, identities: EntryIdentities,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        var nextTree = tree, nextIDs = identities
        XCTAssertThrowsError(try IdentityDelta.apply(data, reference: reference(data, header: header, operations: operations, count: count),
            to: &nextTree, identities: &nextIDs), file: file, line: line)
        try assertSame(nextTree, nextIDs, tree, identities, file: file, line: line)
        XCTAssertEqual(nextIDs.token, identities.token, file: file, line: line)
    }
    private func roundTrip(_ old: IncrementalTree, _ previous: PagedFileIndexSnapshot,
                           _ changed: IncrementalTree, mapped: Bool = false) throws -> (IncrementalTree, EntryIdentities, EncodedDelta) {
        let changes = DeltaSegment.changes(from: old, to: changed)
        let expected = try previous.identities!.applying(changes, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let encoded = try IdentityDelta.encode(changes, previous: previous, identities: expected, token: token)
        let h = IdentityDeltaHeader(parent: previous.manifest.token, token: token, session: expected.session,
            priorNextID: previous.identities!.nextID, nextID: expected.nextID)
        let ref = reference(encoded.data, header: h, operations: encoded.operations, count: changed.entries.count)
        var actual = old, ids = previous.identities!
        if mapped {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("em-id-delta-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("tail.emdelta"); try encoded.data.write(to: path)
            let bytes = try ReadOnlyMapping(url: path, expectedBytes: encoded.data.count).bytes
            try FileManager.default.removeItem(at: path)
            XCTAssertTrue(bytes.isMapped)
            try IdentityDelta.apply(bytes, reference: ref, to: &actual, identities: &ids)
        } else { try IdentityDelta.apply(encoded.data, reference: ref, to: &actual, identities: &ids) }
        try assertSame(actual, ids, changed, expected)
        XCTAssertEqual(ids.token, token)
        return (actual, ids, encoded)
    }

    func testMetadataAndFullObservationsRoundTripFromRealMapping() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("b", entry(2)), ("nil", entry(3, observed: false))])
        var changed = old
        changed.entries[root + "/a"] = entry(1, size: 77, links: 2)
        changed.entries[root + "/b"] = entry(2, birth: 999, generation: 42)
        changed.entries[root + "/nil"] = entry(3, size: 66, observed: false)
        let (_, ids, _) = try roundTrip(old, snapshot, changed, mapped: true)
        XCTAssertEqual(ids.identity(at: root + "/a"), snapshot.identities!.identity(at: root + "/a"))
        XCTAssertNotEqual(ids.identity(at: root + "/b"), snapshot.identities!.identity(at: root + "/b"))
        XCTAssertNil(changed.entries[root + "/nil"]?.observation)
        XCTAssertEqual(old.entries[root + "/a"]?.metadata.size, 10)
        XCTAssertEqual(snapshot.identities!.record(at: root + "/a")?.observation?.links, 1)
    }
    func testDenseSizeBoundDoesNotOverestimateWireOrPreemptSubtreeCompression() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("b", entry(2)), ("dir", entry(3, directory: true)),
            ("dir/中文", entry(4))])
        for variant in 0..<4 {
            var next = old
            switch variant {
            case 0: next.entries[root + "/a"] = entry(1, size: 99)
            case 1: next.entries[root + "/new-中文"] = entry(8, observed: false)
            case 2: next.entries[root + "/b"] = nil
            default: next.entries[root + "/dir"] = entry(3, directory: true, size: 66)
            }
            let changes = DeltaSegment.changes(from: old, to: next)
            let ids = try snapshot.identities!.applying(changes, root: root, entries: next.entries)
            let wire = try IdentityDelta.encode(changes, previous: snapshot, identities: ids,
                token: SnapshotToken(generation: snapshot.manifest.token.generation + 1))
            XCTAssertLessThanOrEqual(try XCTUnwrap(IdentityDelta.uncompressedByteLowerBound(changes)), wire.data.count)
        }
        var moved = old
        try moved.entries.moveSubtree(from: root + "/dir", to: root + "/moved")
        let changes = DeltaSegment.changes(from: old, to: moved)
        XCTAssertNil(IdentityDelta.uncompressedByteLowerBound(changes), "A large move can still encode as one small operation")
        let ids = try snapshot.identities!.applying(changes, root: root, entries: moved.entries)
        let encoded = try IdentityDelta.encode(changes, previous: snapshot, identities: ids,
            token: SnapshotToken(generation: snapshot.manifest.token.generation + 1))
        XCTAssertEqual(encoded.moves, 1)
    }
    func testExplicitNilObservationReplacesObservedRecord() throws {
        let (old, snapshot) = try fixture([("a", entry(1))])
        var changed = old; changed.entries[root + "/a"] = entry(1, observed: false)
        let (actual, _, _) = try roundTrip(old, snapshot, changed)
        XCTAssertNil(actual.entries[root + "/a"]?.observation)
    }
    func testCompressedMoveWireKeepsSyntheticDeletionAndOriginalRecordsAcrossInputOrders() throws {
        let (old, snapshot) = try fixture([("old", entry(1, directory: true)),
            ("old/changed", entry(2)), ("old/drop", entry(3)), ("old/keep", entry(4)),
            ("old/reborn", entry(5)), ("old/\u{301}子", entry(6))])
        var changed = old
        try changed.entries.moveSubtree(from: root + "/old", to: root + "/new")
        changed.entries[root + "/new/changed"] = entry(2, size: 99)
        changed.entries[root + "/new/drop"] = nil
        changed.entries[root + "/new/reborn"] = entry(5, birth: 999)
        changed.entries[root + "/new/z-added"] = entry(7)
        let changes = DeltaSegment.changes(from: old, to: changed), prior = snapshot.identities!
        let ids = try prior.applying(changes, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: snapshot.manifest.token.generation + 1)
        let h = IdentityDeltaHeader(parent: snapshot.manifest.token, token: token, session: ids.session,
            priorNextID: prior.nextID, nextID: ids.nextID)
        let directoryID = try XCTUnwrap(prior.identity(at: root + "/old")).value
        let expected = try wire(h, operations: [
            move("old", "new", directoryID),
            upsert("new/changed", try XCTUnwrap(ids.identity(at: root + "/new/changed")).value, directoryID, entry(2, size: 99)),
            deletion("new/drop", try XCTUnwrap(prior.identity(at: root + "/old/drop")).value),
            upsert("new/reborn", try XCTUnwrap(ids.identity(at: root + "/new/reborn")).value, directoryID, entry(5, birth: 999)),
            upsert("new/z-added", try XCTUnwrap(ids.identity(at: root + "/new/z-added")).value, directoryID, entry(7))])
        func operations(_ data: Data) throws -> Data {
            // JSON object key order is deliberately not part of the wire contract.
            let payload = Data(data.dropFirst(40)); var input = BinaryReader(payload)
            let header = try JSONDecoder().decode(IdentityDeltaHeader.self, from: input.bytes())
            XCTAssertEqual(header.parent, h.parent); XCTAssertEqual(header.token, h.token)
            XCTAssertEqual(header.session, h.session); XCTAssertEqual(header.nextID, h.nextID)
            XCTAssertEqual(header.priorNextID, h.priorNextID)
            return Data(payload.dropFirst(input.position))
        }
        let expectedOperations = try operations(expected)
        func verify(_ batch: some DeltaBatch) throws {
            let encoded = try IdentityDelta.encode(batch, previous: snapshot, identities: ids, token: token)
            XCTAssertEqual(encoded.moves, 1); XCTAssertEqual(encoded.operations, 5)
            XCTAssertEqual(try operations(encoded.data), expectedOperations)
            var replay = old, restoredIDs = prior
            try IdentityDelta.apply(encoded.data,
                reference: reference(encoded.data, header: h, operations: 5, count: changed.entries.count),
                to: &replay, identities: &restoredIDs)
            try assertSame(replay, restoredIDs, changed, ids)
        }
        // Every original record takes ordinal zero once, including tombstones.
        for offset in changes.indices {
            let rotated = Array(changes[offset...]) + Array(changes[..<offset])
            for batch in [rotated, Array(rotated.reversed())] {
                try verify(batch)
                try verify(ReferencedDeltaBatch(sortedFullPaths: batch.map { root + "/" + $0.relativePath },
                    entries: changed.entries))
            }
        }
    }

    func testEncoderRejectsDuplicateCanonicalKeysAndInvalidPathsBeforeRecordLookup() throws {
        let (_, snapshot) = try fixture([("a", entry(1))])
        let ids = snapshot.identities!, token = SnapshotToken(generation: snapshot.manifest.token.generation + 1)
        let first = DeltaChange(relativePath: "a", entry: entry(1, size: 11))
        for batch in [[first, first],
            [DeltaChange(relativePath: "café", entry: nil), DeltaChange(relativePath: "cafe\u{301}", entry: nil)]] {
            XCTAssertThrowsError(try IdentityDelta.encode(batch, previous: snapshot, identities: ids, token: token))
            let borrowed = ReferencedDeltaBatch(sortedFullPaths: batch.map { root + "/" + $0.relativePath }, entries: ids.entryTable)
            XCTAssertThrowsError(try IdentityDelta.encode(borrowed, previous: snapshot, identities: ids, token: token))
        }
        for path in ["", "../escape", "a//b", "a/./b", "/absolute"] {
            XCTAssertThrowsError(try IdentityDelta.encode([first, DeltaChange(relativePath: path, entry: nil)],
                previous: snapshot, identities: ids, token: token))
            let borrowed = ReferencedDeltaBatch(sortedFullPaths: [root + "/a", root + "/" + path], entries: ids.entryTable)
            XCTAssertThrowsError(try IdentityDelta.encode(borrowed, previous: snapshot, identities: ids, token: token))
        }
        XCTAssertEqual(ids.identity(at: root + "/a"), snapshot.identity(at: 0))
    }

    func testRenameCycleClearsAllOldBindingsBeforeRebinding() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("b", entry(2))])
        var changed = old
        changed.entries[root + "/a"] = old.entries[root + "/b"]
        changed.entries[root + "/b"] = old.entries[root + "/a"]
        let (_, ids, _) = try roundTrip(old, snapshot, changed)
        XCTAssertEqual(ids.identity(at: root + "/a"), snapshot.identities!.identity(at: root + "/b"))
        XCTAssertEqual(ids.identity(at: root + "/b"), snapshot.identities!.identity(at: root + "/a"))
    }
    func testDeletionAndImmediateLocalSlotReuseDoNotResurrectOldID() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("keep", entry(2))])
        let oldLocal = old.entries.localNode(at: root + "/a")!, oldID = snapshot.identities!.identity(at: root + "/a")!
        var changed = old; changed.entries[root + "/a"] = nil; changed.entries[root + "/z"] = entry(3)
        XCTAssertEqual(changed.entries.localNode(at: root + "/z"), oldLocal)
        let (_, ids, _) = try roundTrip(old, snapshot, changed)
        XCTAssertFalse(ids.contains(oldID)); XCTAssertNil(ids.path(for: oldID))
        XCTAssertEqual(snapshot.identities!.path(for: oldID), root + "/a")
    }
    func testReplayAcceptsAuthoritativeLegacyMoveWithoutCorrelation() throws {
        let (old, snapshot) = try fixture([("a", entry(1, observed: false))])
        var tree = old, ids = snapshot.identities!
        let stable = ids.identity(at: root + "/a")!.value, h = header(ids)
        let data = try wire(h, operations: [upsert("z", stable, entry(1, observed: false)), deletion("a", stable)])
        try IdentityDelta.apply(data, reference: reference(data, header: h, operations: 2, count: 1), to: &tree, identities: &ids)
        XCTAssertEqual(ids.identity(at: root + "/z")?.value, stable)
        XCTAssertEqual(ids.nextID, snapshot.identities!.nextID)
        XCTAssertNil(tree.entries[root + "/a"])
    }
    func testCompressedDirectoryMovePreservesDescendantsAndChangedObservations() throws {
        var records = [("old", entry(1, directory: true))]
        for i in 0..<2000 { records.append(("old/file-\(i).txt", entry(UInt64(i + 2)))) }
        let (old, snapshot) = try fixture(records)
        var changed = old; try changed.entries.moveSubtree(from: root + "/old", to: root + "/new")
        // Birth/gen change is an identity change despite equal search metadata.
        changed.entries[root + "/new/file-0.txt"] = entry(2, birth: 777, generation: 9)
        changed.entries[root + "/new/file-1.txt"] = nil
        changed.entries[root + "/new/added.txt"] = entry(9999)
        let (actual, ids, encoded) = try roundTrip(old, snapshot, changed)
        XCTAssertEqual(encoded.moves, 1); XCTAssertEqual(encoded.operations, 4)
        XCTAssertLessThan(encoded.data.count, 2000)
        XCTAssertEqual(ids.identity(at: root + "/new/file-2.txt"), snapshot.identities!.identity(at: root + "/old/file-2.txt"))
        XCTAssertNotEqual(ids.identity(at: root + "/new/file-0.txt"), snapshot.identities!.identity(at: root + "/old/file-0.txt"))
        XCTAssertEqual(actual.entries[root + "/new/file-0.txt"]?.observation?.object.generation, 9)
        XCTAssertEqual(snapshot.count, 2001)
    }
    func testCompressedMoveDoesNotDropHardLinkIdentityChanges() throws {
        let (old, snapshot) = try fixture([("old", entry(1, directory: true)),
            ("old/a", entry(2, links: 2)), ("old/b", entry(2, links: 2))])
        var changed = old; try changed.entries.moveSubtree(from: root + "/old", to: root + "/new")
        let (_, ids, encoded) = try roundTrip(old, snapshot, changed)
        XCTAssertEqual(encoded.moves, 1); XCTAssertEqual(encoded.operations, 3)
        XCTAssertNotEqual(ids.identity(at: root + "/new/a"), snapshot.identities!.identity(at: root + "/old/a"))
    }
    func testUnicodeMovePrefixUsesUTF8Boundaries() throws {
        let source = "\u{301}old", destination = "\u{301}new", child = "\u{301}子.txt"
        let (old, snapshot) = try fixture([(source, entry(1, directory: true)), (source + "/" + child, entry(2))])
        var changed = old; try changed.entries.moveSubtree(from: root + "/" + source, to: root + "/" + destination)
        let (actual, _, encoded) = try roundTrip(old, snapshot, changed)
        XCTAssertEqual(encoded.moves, 1); XCTAssertEqual(encoded.operations, 1)
        XCTAssertNotNil(actual.entries[root + "/" + destination + "/" + child])
    }
    func testReplayRejectsCheckpointMismatchAndUnknownTokenAtomically() throws {
        let (old, snapshot) = try fixture([("a", entry(1))]), ids = snapshot.identities!
        let valid = header(ids)
        let headers = [
            IdentityDeltaHeader(parent: SnapshotToken(), token: valid.token, session: valid.session, priorNextID: valid.priorNextID, nextID: valid.nextID),
            IdentityDeltaHeader(parent: valid.parent, token: valid.token, session: UUID(), priorNextID: valid.priorNextID, nextID: valid.nextID),
            IdentityDeltaHeader(parent: valid.parent, token: valid.token, session: valid.session, priorNextID: valid.priorNextID + 1, nextID: valid.nextID + 1),
            IdentityDeltaHeader(parent: valid.parent, token: valid.token, session: valid.session, priorNextID: valid.priorNextID, nextID: valid.nextID - 1)
        ]
        for h in headers { try assertRejects(wire(h, operations: []), header: h, operations: 0, count: 1, tree: old, identities: ids) }
        let unknown = try ids.applying([], root: root, entries: old.entries)
        XCTAssertNil(unknown.token)
        try assertRejects(wire(valid, operations: []), header: valid, operations: 0, count: 1, tree: old, identities: unknown)
    }
    func testDuplicateStableAndWrongParentRollbackCandidateChanges() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("b", entry(2)), ("d", entry(3, directory: true))])
        let ids = snapshot.identities!, stable = ids.identity(at: root + "/a")!.value, h = header(ids)
        let duplicate = try wire(h, operations: [upsert("a", stable, entry(1, size: 77)), upsert("b", stable, entry(2))])
        try assertRejects(duplicate, header: h, operations: 2, count: 3, tree: old, identities: ids)
        let wrongParent = try wire(h, operations: [upsert("a", stable, ids.identity(at: root + "/d")!.value, entry(1, size: 77))])
        try assertRejects(wrongParent, header: h, operations: 1, count: 3, tree: old, identities: ids)
        let wrongDelete = try wire(h, operations: [upsert("a", stable, entry(1, size: 77)), deletion("b", stable)])
        try assertRejects(wrongDelete, header: h, operations: 2, count: 2, tree: old, identities: ids)
    }
    func testDeletedIdentityGapCannotBeReintroduced() throws {
        let (old, snapshot) = try fixture([("a", entry(1)), ("b", entry(2))])
        let deleted = snapshot.identities!.identity(at: root + "/a")!.value
        var changed = old; changed.entries[root + "/a"] = nil
        let (current, ids, _) = try roundTrip(old, snapshot, changed)
        let h = header(ids), data = try wire(h, operations: [upsert("c", deleted, entry(3))])
        try assertRejects(data, header: h, operations: 1, count: 2, tree: current, identities: ids)
    }
    func testSparseExtremeStableIDAndEmptyTransaction() throws {
        let (old, snapshot) = try fixture([])
        var tree = old, ids = snapshot.identities!
        let h = header(ids, nextID: .max)
        let data = try wire(h, operations: [upsert("max", UInt64.max - 1, entry(99))])
        try IdentityDelta.apply(data, reference: reference(data, header: h, operations: 1, count: 1), to: &tree, identities: &ids)
        XCTAssertEqual(ids.identity(at: root + "/max")?.value, UInt64.max - 1)
        XCTAssertEqual(ids.nextID, UInt64.max)
        let next = header(ids), empty = try wire(next, operations: [])
        try IdentityDelta.apply(empty, reference: reference(empty, header: next, operations: 0, count: 1), to: &tree, identities: &ids)
        XCTAssertEqual(ids.nextID, UInt64.max); XCTAssertEqual(ids.token, next.token)
    }
    func testMissingHierarchyAndInvalidMoveRollback() throws {
        let (old, snapshot) = try fixture([("d", entry(1, directory: true)), ("d/a", entry(2))])
        let ids = snapshot.identities!, dir = ids.identity(at: root + "/d")!.value, h = header(ids)
        try assertRejects(wire(h, operations: [deletion("d", dir)]), header: h, operations: 1, count: 1, tree: old, identities: ids)
        try assertRejects(wire(h, operations: [move("d", "d/a/new", dir)]), header: h, operations: 1, count: 2, tree: old, identities: ids)
        try assertRejects(wire(h, operations: [move("d", "new", dir, dir)]), header: h, operations: 1, count: 2, tree: old, identities: ids)
        try assertRejects(wire(h, operations: [upsert("d", dir, entry(1))]), header: h, operations: 1, count: 2, tree: old, identities: ids)
        let (nested, nestedSnapshot) = try fixture([("d", entry(1, directory: true)),
            ("d/sub", entry(2, directory: true)), ("d/sub/child", entry(3))])
        let nestedIDs = nestedSnapshot.identities!, nestedHeader = header(nestedIDs)
        try assertRejects(wire(nestedHeader, operations: [deletion("d", nestedIDs.identity(at: root + "/d")!.value),
            deletion("d/sub", nestedIDs.identity(at: root + "/d/sub")!.value)]), header: nestedHeader, operations: 2,
            count: 1, tree: nested, identities: nestedIDs)
        try assertRejects(wire(h, operations: [upsert("d", dir, entry(1, directory: true, size: 20)), move("d", "new", dir)]),
            header: h, operations: 2, count: 2, tree: old, identities: ids)
    }
    func testMalformedWireRecordsAndTrailingBytesNeverPublish() throws {
        let (old, snapshot) = try fixture([("a", entry(1))])
        let ids = snapshot.identities!, stable = ids.identity(at: root + "/a")!.value, h = header(ids)
        for path in ["", "/absolute", "..", "a/../b", "a//b", "nul\0name"] {
            try assertRejects(wire(h, operations: [deletion(path, stable)]), header: h, operations: 1, count: 0, tree: old, identities: ids)
        }
        try assertRejects(wire(h, operations: [deletion("a", stable), deletion("a", stable)]),
            header: h, operations: 2, count: 0, tree: old, identities: ids)
        try assertRejects(wire(h, operations: [], trailing: true), header: h, operations: 0, count: 1, tree: old, identities: ids)
        let invalidKind = TreeEntry(kind: 4, metadata: entry(1).metadata, observation: entry(1).observation)
        try assertRejects(wire(h, operations: [upsert("a", stable, invalidKind)]), header: h, operations: 1, count: 1, tree: old, identities: ids)
        let invalidNanos = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 1, size: 10,
            modificationSeconds: 2, modificationNanoseconds: 1_000_000_000, mode: 0o100644))
        try assertRejects(wire(h, operations: [upsert("a", stable, invalidNanos)]), header: h, operations: 1, count: 1, tree: old, identities: ids)
        let badBirth = TreeEntry(kind: 3, metadata: entry(1).metadata, observation: EntryObservation(object:
            ObjectObservation(device: 1, inode: 1, birthSeconds: 100, birthNanoseconds: -1, generation: 0, type: 0o100000), links: 1))
        try assertRejects(wire(h, operations: [upsert("a", stable, badBirth)]), header: h, operations: 1, count: 1, tree: old, identities: ids)
        var checksum = try wire(h, operations: [upsert("a", stable, entry(1, size: 99))]); checksum[8] ^= 1
        try assertRejects(checksum, header: h, operations: 1, count: 1, tree: old, identities: ids)
    }
}
