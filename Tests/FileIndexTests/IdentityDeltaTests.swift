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
        var referenceTree = tree, referenceIDs = identities
        XCTAssertThrowsError(try IdentityDeltaArrayReference.apply(data,
            reference: reference(data, header: header, operations: operations, count: count),
            to: &referenceTree, identities: &referenceIDs), file: file, line: line)
        try assertSame(referenceTree, referenceIDs, tree, identities, file: file, line: line)
        var nextTree = tree, nextIDs = identities
        XCTAssertThrowsError(try IdentityDelta.apply(data, reference: reference(data, header: header, operations: operations, count: count),
            to: &nextTree, identities: &nextIDs), file: file, line: line)
        try assertSame(nextTree, nextIDs, tree, identities, file: file, line: line)
        XCTAssertEqual(nextIDs.token, identities.token, file: file, line: line)
    }
    private func assertEquivalentEncoding(_ actual: EncodedDelta, _ reference: EncodedDelta,
                                          file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(actual.operations, reference.operations, file: file, line: line)
        XCTAssertEqual(actual.moves, reference.moves, file: file, line: line)
        XCTAssertEqual(actual.data.prefix(8), reference.data.prefix(8), file: file, line: line)
        let a = Data(actual.data.dropFirst(40)), b = Data(reference.data.dropFirst(40))
        XCTAssertEqual(Data(actual.data[8..<40]), Data(SHA256.hash(data: a)), file: file, line: line)
        XCTAssertEqual(Data(reference.data[8..<40]), Data(SHA256.hash(data: b)), file: file, line: line)
        var left = BinaryReader(a), right = BinaryReader(b)
        let ah = try JSONDecoder().decode(IdentityDeltaHeader.self, from: left.bytes())
        let bh = try JSONDecoder().decode(IdentityDeltaHeader.self, from: right.bytes())
        XCTAssertEqual(ah.parent, bh.parent, file: file, line: line)
        XCTAssertEqual(ah.token, bh.token, file: file, line: line)
        XCTAssertEqual(ah.session, bh.session, file: file, line: line)
        XCTAssertEqual(ah.priorNextID, bh.priorNextID, file: file, line: line)
        XCTAssertEqual(ah.nextID, bh.nextID, file: file, line: line)
        // JSON key order need not be stable. Every operation byte after the
        // decoded header must remain exactly identical, including its count.
        XCTAssertEqual(Array(try left.takeBytes(left.remaining)),
            Array(try right.takeBytes(right.remaining)), file: file, line: line)
    }

    private func roundTrip(_ old: IncrementalTree, _ previous: PagedFileIndexSnapshot,
                           _ changed: IncrementalTree, mapped: Bool = false) throws -> (IncrementalTree, EntryIdentities, EncodedDelta) {
        let changes = DeltaSegment.changes(from: old, to: changed)
        let expected = try previous.identities!.applying(changes, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let encoded = try IdentityDelta.encode(changes, previous: previous, identities: expected, token: token)
        let original = try IdentityDeltaArrayReference.encode(changes, previous: previous, identities: expected, token: token)
        try assertEquivalentEncoding(encoded, original)
        let borrowed = DeltaSegment.batch(in: changed, paths: Set(changes.map { root + "/" + $0.relativePath }))
        let borrowedWire = try IdentityDelta.encode(borrowed, previous: previous, identities: expected, token: token)
        try assertEquivalentEncoding(borrowedWire, original)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let coordinateWire = try IdentityDelta.encode(coordinates, previous: previous, identities: expected, token: token)
        try assertEquivalentEncoding(coordinateWire, original)
        let reconciledWire = try IdentityDelta.encode(ReconciliationDeltaBatch.coordinates(coordinates),
            previous: previous, identities: expected, token: token)
        try assertEquivalentEncoding(reconciledWire, original)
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
        var originalTree = old, originalIDs = previous.identities!
        try IdentityDeltaArrayReference.apply(encoded.data, reference: ref, to: &originalTree, identities: &originalIDs)
        try assertSame(originalTree, originalIDs, changed, expected)
        try assertSame(actual, ids, changed, expected)
        XCTAssertEqual(ids.token, token)
        return (actual, ids, encoded)
    }


    /// Forwarding the proof is insufficient when a wrapper can reorder or
    /// substitute the batch's actual path and record accessors.
    private struct ForwardedProofBatch: DeltaBatch {
        let base: CoordinateDeltaBatch
        var startIndex: Int { base.startIndex }
        var endIndex: Int { base.endIndex }
        subscript(index: Int) -> DeltaChange { base[base.endIndex - 1 - index] }
        func verifiedLocalNodes(before: EntryTable, after: EntryTable) -> VerifiedLocalNodes? {
            base.verifiedLocalNodes(before: before, after: after)
        }
    }
    func testEncodingCoordinateProofRequiresConcreteBatchAndBothExactViews() throws {
        let (old, snapshot) = try fixture([("old", entry(1, directory: true)), ("old/é-中文", entry(2))])
        var changed = old
        try changed.entries.moveSubtree(from: root + "/old", to: root + "/new")
        let batch = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let prior = try XCTUnwrap(snapshot.identities)
        let ids = try prior.applying(batch, root: root, entries: changed.entries)
        XCTAssertNotNil(IdentityDelta.verifiedEncodingNodes(batch, previous: prior, identities: ids, root: root))
        XCTAssertNotNil(IdentityDelta.verifiedEncodingNodes(ReconciliationDeltaBatch.coordinates(batch),
            previous: prior, identities: ids, root: root))
        let forwarded = ForwardedProofBatch(base: batch)
        XCTAssertNotNil(forwarded.verifiedLocalNodes(before: old.entries, after: changed.entries))
        XCTAssertNil(IdentityDelta.verifiedEncodingNodes(forwarded, previous: prior, identities: ids, root: root))
        XCTAssertNil(IdentityDelta.verifiedEncodingNodes(batch, previous: prior, identities: ids, root: "/other"))
        var later = changed.entries
        later[root + "/new/é-中文"] = entry(2, size: 123)
        let stale = try ids.rebindingRecords(to: later)
        XCTAssertNil(IdentityDelta.verifiedEncodingNodes(batch, previous: prior, identities: stale, root: root))
        var older = old.entries
        older[root + "/old/é-中文"] = entry(2, size: 321)
        let foreignBefore = try prior.rebindingRecords(to: older)
        XCTAssertNil(IdentityDelta.verifiedEncodingNodes(batch, previous: foreignBefore, identities: ids, root: root))
        let token = SnapshotToken(generation: snapshot.manifest.token.generation + 1)
        let encoded = try IdentityDelta.encode(batch, previous: snapshot, identities: ids, token: token)
        let fallback = try IdentityDelta.encode(forwarded, previous: snapshot, identities: ids, token: token)
        try assertEquivalentEncoding(encoded, fallback)
        XCTAssertEqual(encoded.moves, 1)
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
        let coordinateBatch = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        try verify(coordinateBatch)
        try verify(ReconciliationDeltaBatch.coordinates(coordinateBatch))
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

extension IdentityDeltaTests {
    func testManyDisjointUnicodeMovesMatchArrayEncoderAndOriginalReplay() throws {
        let count = 768
        func name(_ index: Int) -> String {
            switch index % 4 {
            case 0: return "dir-\(index)"
            case 1: return "é-\(index)"
            case 2: return "\u{301}start-\(index)"
            default: return "报告😀-\(index)"
            }
        }
        var records: [(String, TreeEntry)] = [("outside", entry(999999))]
        for index in 0..<count {
            let folder = name(index), first = UInt64(index * 3 + 1)
            records.append((folder, entry(first, directory: true)))
            records.append((folder + "/leaf", entry(first + 1)))
            records.append((folder + "/remove-me", entry(first + 2)))
        }
        let (old, previous) = try fixture(records)
        var changed = old
        for index in 0..<count {
            let source = root + "/" + name(index), destination = root + "/__moved-\(index)"
            try changed.entries.moveSubtree(from: source, to: destination)
            if index % 11 == 0 { changed.entries[destination + "/remove-me"] = nil }
            if index % 7 == 0 {
                changed.entries[destination + "/leaf"] = entry(UInt64(index * 3 + 2), size: UInt64(100 + index))
            }
        }
        let (_, _, encoded) = try roundTrip(old, previous, changed, mapped: true)
        XCTAssertEqual(encoded.moves, count)
        XCTAssertGreaterThan(encoded.operations, count)
    }

    private func verifyOrderedWire(_ changes: some DeltaBatch, old: IncrementalTree,
                                   previous: PagedFileIndexSnapshot, changed: IncrementalTree,
                                   expected: EntryIdentities, token: SnapshotToken,
                                   referenceWire: EncodedDelta) throws {
        let originalEncode = try IdentityDelta.encode(changes, previous: previous, identities: expected, token: token)
        try assertEquivalentEncoding(originalEncode, referenceWire)
        var work: IdentityDelta.EncodingWork?
        let decision = try IdentityDelta.encodeOrCompact(changes, previous: previous, identities: expected,
            token: token, compactWhen: { _ in false }, inspect: { work = $0 })
        guard case let .delta(encoded) = decision else { return XCTFail("forced delta unexpectedly compacted") }
        try assertEquivalentEncoding(encoded, referenceWire)
        let streams = try IdentityDeltaEdits(changes, root: root).streamsOriginalPaths
        let shouldCount = changes.count >= 4096 &&
            CanonicalTreeMappedSource.hasStructuralChanges(changes, before: previous.identities!.entryTable,
                after: expected.entryTable, root: root) && streams
        XCTAssertEqual(work?.countedDecision, shouldCount)
        XCTAssertEqual(work?.ordinaryValidations, encoded.operations - encoded.moves)
        XCTAssertEqual(work?.plans, 1); XCTAssertEqual(work?.headerEncodings, 1)
        XCTAssertEqual(work?.payloads, 1); XCTAssertEqual(work?.checksums, 1)
        let compact = try IdentityDelta.encodeOrCompact(changes, previous: previous, identities: expected,
            token: token, compactWhen: { _ in true }, inspect: { work = $0 })
        guard case let .compaction(bytes, operations, moves) = compact else { return XCTFail("forced policy ignored") }
        XCTAssertEqual(bytes, referenceWire.data.count)
        XCTAssertEqual(operations, referenceWire.operations); XCTAssertEqual(moves, referenceWire.moves)
        XCTAssertEqual(work?.countedDecision, shouldCount)
        XCTAssertEqual(work?.ordinaryValidations, operations - moves)
        XCTAssertEqual(work?.payloads, shouldCount ? 0 : 1)
        XCTAssertEqual(work?.checksums, shouldCount ? 0 : 1)
        let h = IdentityDeltaHeader(parent: previous.manifest.token, token: token, session: expected.session,
            priorNextID: previous.identities!.nextID, nextID: expected.nextID)
        let ref = reference(encoded.data, header: h, operations: encoded.operations, count: changed.entries.count)
        var actual = old, ids = previous.identities!, original = old, originalIDs = previous.identities!
        try IdentityDelta.apply(encoded.data, reference: ref, to: &actual, identities: &ids)
        try IdentityDeltaArrayReference.apply(encoded.data, reference: ref, to: &original, identities: &originalIDs)
        try assertSame(actual, ids, changed, expected)
        try assertSame(original, originalIDs, changed, expected)
        XCTAssertEqual(ids.token, token); XCTAssertEqual(originalIDs.token, token)
    }

    func testPackedOrdinaryMixedMoveSyntheticDeletionMatchesFallbackWireAndBothReplays() throws {
        var records: [(String, TreeEntry)] = [
            ("foo", entry(1, directory: true)), ("foo/keep", entry(2)), ("foo/drop", entry(3)),
            ("foo/reborn", entry(4)), ("foo.txt", entry(5)), ("foo0", entry(6))]
        func name(_ row: Int) -> String { String(format: "data-%05d.txt", row) }
        for row in 0..<6144 { records.append((name(row), entry(UInt64(100 + row)))) }
        let (old, previous) = try fixture(records)
        var changed = old
        try changed.entries.moveSubtree(from: root + "/foo", to: root + "/报告😀")
        changed.entries[root + "/报告😀/drop"] = nil // synthesized deletion after compressed move
        changed.entries[root + "/报告😀/reborn"] = entry(4, birth: 999)
        changed.entries[root + "/报告😀/added"] = entry(90000, observed: false)
        for row in 0..<2048 {
            changed.entries[root + "/" + name(row)] = nil
            changed.entries[root + "/" + name(2048 + row)] = entry(UInt64(2148 + row), size: UInt64(row + 50))
            changed.entries[root + "/new-" + name(row)] = entry(UInt64(100000 + row), generation: 9)
        }
        let array = DeltaSegment.changes(from: old, to: changed)
        let expected = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let referenceWire = try IdentityDeltaArrayReference.encode(array, previous: previous, identities: expected, token: token)
        XCTAssertGreaterThanOrEqual(array.count, 4096)
        XCTAssertEqual(referenceWire.moves, 1)
        // 6144 ordinary edits plus synthetic drop, reborn and added remain;
        // this cannot pass by compressing every ordinary edit away.
        XCTAssertEqual(referenceWire.operations, 6148)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let reconciled = ReconciliationDeltaBatch.coordinates(coordinates)
        let fullPaths = array.map { root + "/" + $0.relativePath }
        let referenced = ReferencedDeltaBatch(sortedFullPaths: fullPaths, entries: changed.entries)
        let unordered = ReferencedDeltaBatch(sortedFullPaths: Array(fullPaths.reversed()), entries: changed.entries)
        let unknown = ForwardedProofBatch(base: coordinates)
        XCTAssertTrue(try IdentityDeltaEdits(coordinates, root: root).streamsOriginalPaths)
        XCTAssertTrue(try IdentityDeltaEdits(reconciled, root: root).streamsOriginalPaths)
        XCTAssertTrue(try IdentityDeltaEdits(referenced, root: root).streamsOriginalPaths)
        XCTAssertFalse(try IdentityDeltaEdits(unordered, root: root).streamsOriginalPaths)
        XCTAssertFalse(try IdentityDeltaEdits(unknown, root: root).streamsOriginalPaths)
        try verifyOrderedWire(coordinates, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(reconciled, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(referenced, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(unordered, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(unknown, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        // The source view and stable selection survive every candidate replay.
        XCTAssertTrue(observedEqual(previous.entry(atPath: root + "/foo/drop"), entry(3)))
        XCTAssertEqual(previous.path(for: previous.identities!.identity(at: root + "/foo/drop")!), root + "/foo/drop")
        XCTAssertNil(previous.entry(atPath: root + "/报告😀"))
    }

    func testPackedCanonicalAliasPathFallbackRetainsReferenceBytesObservationsAndIDs() throws {
        var records: [(String, TreeEntry)] = [("é.txt", entry(10000))]
        for row in 0..<4096 { records.append((String(format: "data-%05d", row), entry(UInt64(row + 1)))) }
        let (old, previous) = try fixture(records)
        var changed = old
        changed.entries[root + "/é.txt"] = nil
        changed.entries[root + "/e\u{301}.txt"] = entry(10001, birth: 500)
        for row in 0..<4096 {
            changed.entries[root + "/" + String(format: "data-%05d", row)] = entry(UInt64(row + 1), size: 800)
        }
        let touched = Set(old.entries.keys).union(changed.entries.keys)
        let array = DeltaSegment.reconciliationChanges(from: old, to: changed, touching: touched)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        XCTAssertTrue(coordinates.usesPathFallback)
        XCTAssertEqual(coordinates.count, 4097)
        XCTAssertTrue(try IdentityDeltaEdits(coordinates, root: root).streamsOriginalPaths)
        XCTAssertNil(IdentityDelta.verifiedEncodingNodes(coordinates, previous: previous.identities!,
            identities: previous.identities!, root: root), "sorted path proof cannot authorize coordinate identity proof")
        let expected = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let referenceWire = try IdentityDeltaArrayReference.encode(array, previous: previous, identities: expected, token: token)
        let referenced = ReferencedDeltaBatch(sortedFullPaths: array.map { root + "/" + $0.relativePath }, entries: changed.entries)
        let pathReconciled = ReconciliationDeltaBatch.paths(referenced)
        XCTAssertTrue(try IdentityDeltaEdits(pathReconciled, root: root).streamsOriginalPaths)
        try verifyOrderedWire(coordinates, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(ReconciliationDeltaBatch.coordinates(coordinates), old: old,
            previous: previous, changed: changed, expected: expected, token: token, referenceWire: referenceWire)
        try verifyOrderedWire(pathReconciled, old: old, previous: previous, changed: changed,
            expected: expected, token: token, referenceWire: referenceWire)
    }
}

extension IdentityDeltaTests {
    private func countingFixture() throws -> (IncrementalTree, PagedFileIndexSnapshot, IncrementalTree) {
        var records: [(String, TreeEntry)] = [("move", entry(90001, directory: true)),
            ("move/keep", entry(90002)), ("move/drop", entry(90003)),
            ("zz-delete", entry(90004)), ("zz-upsert", entry(90005))]
        for row in 0..<4096 {
            records.append((String(format: "row-%05d", row), entry(UInt64(row + 1), observed: row % 3 != 0)))
        }
        let (old, previous) = try fixture(records)
        var changed = old
        try changed.entries.moveSubtree(from: root + "/move", to: root + "/renamed")
        changed.entries[root + "/renamed/drop"] = nil
        changed.entries[root + "/zz-delete"] = nil
        changed.entries[root + "/zz-upsert"] = entry(90005, size: 999)
        for row in 0..<4096 {
            changed.entries[root + "/" + String(format: "row-%05d", row)] =
                entry(UInt64(row + 1), size: UInt64(500 + row), observed: row % 3 != 0)
        }
        return (old, previous, changed)
    }
    private func budgetManifest(_ previous: PagedFileIndexSnapshot, remaining: Int, accumulated: Int) -> IndexManifest {
        let old = previous.manifest
        let prior = accumulated == 0 ? [] : [DeltaReference(file: "prior.emdelta", bytes: accumulated,
            parent: old.token, token: old.token, changeCount: 0, entryCount: old.entryCount)]
        return IndexManifest(formatVersion: 6, token: old.token, root: old.root, startedAt: old.startedAt,
            completedAt: old.completedAt, entryCount: old.entryCount, coverage: old.coverage,
            segment: old.segment, segmentBytes: (remaining + accumulated) * 4,
            normalization: old.normalization, deltas: prior)
    }
    func testCountedMixedDecisionUsesExactStrictBudgetWithAndWithoutPriorBytes() throws {
        let (old, previous, changed) = try countingFixture()
        let array = DeltaSegment.changes(from: old, to: changed)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let ids = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let referenceWire = try IdentityDeltaArrayReference.encode(array, previous: previous, identities: ids, token: token)
        XCTAssertGreaterThan(referenceWire.data.count, 65_536)
        XCTAssertEqual(referenceWire.moves, 1)
        XCTAssertGreaterThan(referenceWire.operations, 4096)
        // The same actual payload sits one byte above, exactly at, or one byte
        // below the remaining budget. CompactionPolicy's comparison stays >.
        for accumulated in [0, 100003] {
            for offset in [-1, 0, 1] {
                let manifest = budgetManifest(previous, remaining: referenceWire.data.count + offset, accumulated: accumulated)
                var policyCalls = 0, seenSize: Int?, work: IdentityDelta.EncodingWork?
                let decision = try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: ids,
                    token: token, compactWhen: { bytes in
                        policyCalls += 1; seenSize = bytes
                        return CompactionPolicy.requiresCompaction(manifest, adding: bytes)
                    }, inspect: { work = $0 })
                XCTAssertEqual(policyCalls, 1); XCTAssertEqual(seenSize, referenceWire.data.count)
                XCTAssertEqual(work?.countedDecision, true)
                XCTAssertEqual(work?.ordinaryValidations, referenceWire.operations - referenceWire.moves)
                XCTAssertEqual(work?.plans, 1); XCTAssertEqual(work?.headerEncodings, 1)
                XCTAssertEqual(work?.payloads, offset < 0 ? 0 : 1)
                XCTAssertEqual(work?.checksums, offset < 0 ? 0 : 1)
                switch decision {
                case let .compaction(bytes, operations, moves):
                    XCTAssertEqual(offset, -1); XCTAssertEqual(bytes, referenceWire.data.count)
                    XCTAssertEqual(operations, referenceWire.operations); XCTAssertEqual(moves, referenceWire.moves)
                case let .delta(encoded):
                    XCTAssertGreaterThanOrEqual(offset, 0)
                    try assertEquivalentEncoding(encoded, referenceWire)
                    var replay = old, replayIDs = previous.identities!
                    let h = header(previous.identities!, nextID: ids.nextID)
                    let actualHeader = IdentityDeltaHeader(parent: h.parent, token: token, session: h.session,
                        priorNextID: h.priorNextID, nextID: h.nextID)
                    try IdentityDelta.apply(encoded.data, reference: reference(encoded.data, header: actualHeader,
                        operations: encoded.operations, count: changed.entries.count), to: &replay, identities: &replayIDs)
                    try assertSame(replay, replayIDs, changed, ids)
                }
            }
        }
        // A preserved pre-update identity still resolves in the captured view.
        let oldID = try XCTUnwrap(previous.identities!.identity(at: root + "/move/drop"))
        XCTAssertEqual(previous.path(for: oldID).map { Data($0.utf8) }, Data((root + "/move/drop").utf8))
        XCTAssertTrue(observedEqual(previous.entry(atPath: root + "/zz-upsert"), entry(90005)))
    }
    func testCountedCompactionRejectsUnboundLastUpsertAndDeletionAfterPolicySelected() throws {
        let (old, previous, changed) = try countingFixture()
        let array = DeltaSegment.changes(from: old, to: changed)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let ids = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        XCTAssertEqual(Data(coordinates.fullPath(at: coordinates.count - 1, root: root).utf8), Data((root + "/zz-upsert").utf8))
        var missingUpsert = ids
        let finalLocal = try XCTUnwrap(changed.entries.localNode(at: root + "/zz-upsert"))
        try missingUpsert.replayUnbind(local: finalLocal, expectedStable: try XCTUnwrap(ids.replayStable(at: finalLocal)))
        var policyCalls = 0, completed = false
        XCTAssertThrowsError(try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: missingUpsert,
            token: token, compactWhen: { bytes in
                XCTAssertGreaterThan(bytes, 65_536); policyCalls += 1; return true
            }, inspect: { _ in completed = true })) { error in
                guard let typedError = error as? SearchError, case let .invalidRequest(actualReason) = typedError else {
                    return XCTFail("Expected SearchError.invalidRequest; received \(String(describing: error))")
                }
                XCTAssertEqual(actualReason, "Index error: unbound encoded identity upsert. Rebuild with the index command if needed.")
            }
        XCTAssertEqual(policyCalls, 1); XCTAssertFalse(completed)
        XCTAssertEqual(ids.identity(at: root + "/zz-upsert"), previous.identities!.identity(at: root + "/zz-upsert"))
        // Previous bindings can be invalid independently of the immutable entry
        // coordinates. A late deletion must not disappear behind a size decision.
        var missingDelete = previous.identities!
        let removedLocal = try XCTUnwrap(old.entries.localNode(at: root + "/zz-delete"))
        try missingDelete.replayUnbind(local: removedLocal, expectedStable: try XCTUnwrap(missingDelete.replayStable(at: removedLocal)))
        let badPrevious = snapshot(old, pages: previous.pages, identities: missingDelete, token: previous.manifest.token)
        policyCalls = 0; completed = false
        XCTAssertThrowsError(try IdentityDelta.encodeOrCompact(coordinates, previous: badPrevious, identities: ids,
            token: token, compactWhen: { _ in policyCalls += 1; return true }, inspect: { _ in completed = true })) { error in
                guard let typedError = error as? SearchError, case let .invalidRequest(actualReason) = typedError else {
                    return XCTFail("Expected SearchError.invalidRequest; received \(String(describing: error))")
                }
                XCTAssertEqual(actualReason, "Index error: unbound encoded identity deletion. Rebuild with the index command if needed.")
            }
        XCTAssertEqual(policyCalls, 1); XCTAssertFalse(completed)
        XCTAssertNotNil(previous.identities!.identity(at: root + "/zz-delete"))
    }
    func testCountedLargeCompressedMoveKeepsSmallWireAndValidatesNoInventedOrdinaryRows() throws {
        var records: [(String, TreeEntry)] = [("move", entry(90000, directory: true))]
        for row in 0..<4096 { records.append((String(format: "move/child-%05d", row), entry(UInt64(row + 1)))) }
        let (old, previous) = try fixture(records)
        var changed = old
        try changed.entries.moveSubtree(from: root + "/move", to: root + "/renamed")
        let array = DeltaSegment.changes(from: old, to: changed)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let ids = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        let referenceWire = try IdentityDeltaArrayReference.encode(array, previous: previous, identities: ids, token: token)
        XCTAssertEqual(coordinates.count, 8194)
        XCTAssertNil(IdentityDelta.uncompressedByteLowerBound(coordinates))
        XCTAssertEqual(referenceWire.operations, 1); XCTAssertEqual(referenceWire.moves, 1)
        XCTAssertLessThan(referenceWire.data.count, 65_536)
        var work: IdentityDelta.EncodingWork?, policyCalls = 0
        let decision = try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: ids,
            token: token, compactWhen: { bytes in
                policyCalls += 1; XCTAssertEqual(bytes, referenceWire.data.count)
                return CompactionPolicy.requiresCompaction(previous.manifest, adding: bytes)
            }, inspect: { work = $0 })
        guard case let .delta(encoded) = decision else { return XCTFail("pre-compression input bytes must not trigger compaction") }
        XCTAssertEqual(policyCalls, 1); XCTAssertEqual(work?.countedDecision, true)
        XCTAssertEqual(work?.ordinaryValidations, 0); XCTAssertEqual(work?.payloads, 1); XCTAssertEqual(work?.checksums, 1)
        try assertEquivalentEncoding(encoded, referenceWire)
        try verifyOrderedWire(coordinates, old: old, previous: previous, changed: changed,
            expected: ids, token: token, referenceWire: referenceWire)
        // Existing segment-count and packed-transaction ceilings still override
        // a tiny wire size; the new decision must use the original policy.
        var hardSegments = budgetManifest(previous, remaining: 100000, accumulated: 0)
        let segment = DeltaReference(file: "prior.emdelta", bytes: 0, parent: previous.manifest.token,
            token: previous.manifest.token, changeCount: 0, entryCount: old.entries.count)
        hardSegments.deltas = [DeltaReference](repeating: segment,
            count: CompactionPolicy.segmentLimit(baseBytes: hardSegments.segmentBytes))
        var hardTransactions = budgetManifest(previous, remaining: 2_000_000, accumulated: 0)
        var packed = segment; packed.transactions = DeltaPack.transactionLimit
        hardTransactions.deltas = [packed]
        XCTAssertTrue(CompactionPolicy.packsDeltas(hardTransactions))
        for manifest in [hardSegments, hardTransactions] {
            let decision = try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: ids,
                token: token, compactWhen: { CompactionPolicy.requiresCompaction(manifest, adding: $0) },
                inspect: { work = $0 })
            guard case let .compaction(bytes, operations, moves) = decision else { return XCTFail("hard limit ignored") }
            XCTAssertEqual(bytes, referenceWire.data.count); XCTAssertEqual(operations, 1); XCTAssertEqual(moves, 1)
            XCTAssertEqual(work?.ordinaryValidations, 0); XCTAssertEqual(work?.payloads, 0); XCTAssertEqual(work?.checksums, 0)
        }
    }
    func testCountedAPILeavesSmallAndRecordOnlyBatchesOnExistingPayloadFallback() throws {
        var records: [(String, TreeEntry)] = []
        for row in 0..<4096 { records.append((String(format: "row-%05d", row), entry(UInt64(row + 1)))) }
        let (old, previous) = try fixture(records)
        for count in [1, 4096] {
            var changed = old
            for row in 0..<count {
                changed.entries[root + "/" + String(format: "row-%05d", row)] = entry(UInt64(row + 1), size: 800)
            }
            let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
            let array = DeltaSegment.changes(from: old, to: changed)
            let ids = try previous.identities!.applying(array, root: root, entries: changed.entries)
            let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
            let exact = try IdentityDeltaArrayReference.encode(array, previous: previous, identities: ids, token: token)
            var work: IdentityDelta.EncodingWork?
            let decision = try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: ids,
                token: token, compactWhen: { _ in true }, inspect: { work = $0 })
            guard case let .compaction(bytes, operations, moves) = decision else { return XCTFail("fallback must still apply the policy") }
            XCTAssertEqual(bytes, exact.data.count); XCTAssertEqual(operations, exact.operations); XCTAssertEqual(moves, exact.moves)
            XCTAssertEqual(work?.countedDecision, false); XCTAssertEqual(work?.payloads, 1); XCTAssertEqual(work?.checksums, 1)
            XCTAssertEqual(work?.ordinaryValidations, count)
        }
    }
}

extension IdentityDeltaTests {
    func testCountedAPIObservationMismatchAtLateSuffixFallsBackAndStillThrowsBeforePolicy() throws {
        let (old, previous, changed) = try countingFixture()
        let array = DeltaSegment.changes(from: old, to: changed)
        let coordinates = try CoordinateDeltaBatch(from: old.entries, to: changed.entries)
        let ids = try previous.identities!.applying(array, root: root, entries: changed.entries)
        let token = SnapshotToken(generation: previous.manifest.token.generation + 1)
        // Mismatched observations cannot be forged through a verified concrete
        // view: replacing its record view invalidates the proof and must use the
        // old encoder route, where the late observation check still applies.
        for absent in [false, true] {
            var wrongView = changed.entries
            wrongView[root + "/zz-upsert"] = entry(90005, size: 999, birth: 888, observed: !absent)
            let wrongIDs = try ids.rebindingRecords(to: wrongView)
            XCTAssertNil(IdentityDelta.verifiedEncodingNodes(coordinates, previous: previous.identities!,
                identities: wrongIDs, root: root))
            var policyCalls = 0, completed = false
            XCTAssertThrowsError(try IdentityDelta.encodeOrCompact(coordinates, previous: previous, identities: wrongIDs,
                token: token, compactWhen: { _ in policyCalls += 1; return true }, inspect: { _ in completed = true })) { error in
                    guard let typedError = error as? SearchError, case let .invalidRequest(actualReason) = typedError else {
                        return XCTFail("Expected SearchError.invalidRequest; received \(String(describing: error))")
                    }
                    XCTAssertEqual(actualReason, "Index error: unbound encoded identity upsert. Rebuild with the index command if needed.")
                }
            XCTAssertEqual(policyCalls, 0); XCTAssertFalse(completed)
            XCTAssertThrowsError(try IdentityDelta.encode(coordinates, previous: previous, identities: wrongIDs, token: token))
        }
        XCTAssertEqual(ids.identity(at: root + "/zz-upsert"), previous.identities!.identity(at: root + "/zz-upsert"))
    }
}
