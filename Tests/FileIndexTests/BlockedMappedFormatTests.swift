import XCTest
import Foundation
import CryptoKit
import SearchCore
@testable import FileIndex

final class BlockedMappedFormatTests: XCTestCase {
    func testScopedCompositeWriterKeepsKindsRecordsAndUnicodeParentsInBothEncodings() throws {
        final class Counters { var legacyReads = 0; var visits = 0 }
        struct Scoped: MappedBaseSource {
            let base: Source
            let pages: [IndexSnapshot]
            let counters: Counters
            var count: Int { base.count }
            var token: SnapshotToken { base.token }
            var stableSession: UUID { base.stableSession }
            var nextStableID: UInt64 { base.nextStableID }
            var searchColumns: [SnapshotColumnViews] { counters.legacyReads += 1; return [] }
            func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws {
                counters.visits += 1
                for page in pages { try visit(page.columns) }
            }
            func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws { try base.forEachRecord(visit) }
        }
        let count = 259, records = try source(count).records
        var names = ["folder"], kinds: [UInt8] = [1]
        for row in 1..<count {
            let image = row % 3 == 0
            names.append(String(format: row < 200 ? "file%06d" : "图片%06d", row) + (image ? ".PNG" : ".txt"))
            kinds.append(image ? 4 : 3)
        }
        var straight = SnapshotBuilder(), even = SnapshotBuilder(), odd = SnapshotBuilder()
        for row in names.indices {
            try straight.append(name: names[row], kind: kinds[row])
            if row % 2 == 0 { try even.append(name: names[row], kind: kinds[row]) }
            else { try odd.append(name: names[row], kind: kinds[row]) }
        }
        let snapshot = straight.finish()
        let base = Source(count: count, searchColumns: [snapshot.columns], records: records)
        let mixed = try IndexSnapshot.composing(sources: [even.finish(), odd.finish()],
            addresses: names.indices.map { UInt32($0 % 2) << 16 | UInt32($0 / 2) }, kinds: kinds)
        let pages = try [mixed.slicing(rows: 0..<127), mixed.slicing(rows: 127..<count)]
        for encoding in [MappedBaseFormat.RecordEncoding.flat, .blocked] {
            let counters = Counters()
            let input = Scoped(base: base, pages: pages, counters: counters)
            let stage = try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding)
            let reference = try MappedBaseFormat.stage(source: base, directory: directory, encoding: encoding)
            XCTAssertEqual(try Data(contentsOf: stage.url), try Data(contentsOf: reference.url))
            let decoded = try decode(stage)
            XCTAssertEqual(counters.legacyReads, 0)
            XCTAssertEqual(counters.visits, 2)
            for row in names.indices {
                let entry = decoded.records.entry(at: row)
                XCTAssertEqual(decoded.paths.search.name(at: row), names[row])
                XCTAssertEqual(entry.kind, kinds[row])
                XCTAssertEqual(entry.metadata, records[row].metadata)
                XCTAssertEqual(entry.observation, records[row].observation)
            }
        }
    }

    private struct Source: MappedBaseSource {
        let count: Int, token = SnapshotToken(), stableSession = UUID()
        var nextStableID: UInt64 { UInt64(count + 1) }
        let searchColumns: [SnapshotColumnViews]
        let records: [MappedBaseRecord]
        var omitLast = false, failAfter: Int? = nil
        func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
            for record in records {
                if record.row == failAfter { throw Failure.injected }
                if omitLast && record.row == count - 1 { return }
                try visit(record)
            }
        }
    }
    private enum Failure: Error { case injected }
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp/em-blocked-format-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func source(_ count: Int) throws -> Source {
        var builder = SnapshotBuilder(), records: [MappedBaseRecord] = []
        for row in 0..<count {
            try builder.append(name: row == 0 ? "folder" : String(format: "file%06d.txt", row), kind: row == 0 ? 1 : 3)
            let metadata = EntryMetadata(device: 7, inode: UInt64(row + 10), size: UInt64(row * 31),
                modificationSeconds: Int64(row - 500), modificationNanoseconds: UInt32(row % 1000),
                mode: row == 0 ? 0o040755 : 0o100644)
            let observation: EntryObservation? = row % 7 == 0 ? nil : EntryObservation(object: .init(device: 7,
                inode: metadata.inode, birthSeconds: Int64(row - 100), birthNanoseconds: 456,
                generation: 0, type: metadata.mode & 0o170000), links: 1)
            records.append(.init(row: row, parent: row == 0 ? .max : 0, metadata: metadata,
                observation: observation, stableID: UInt64(row + 1)))
        }
        let snapshot = builder.finish(), split = min(count, 129)
        return Source(count: count, searchColumns: [try snapshot.slicing(rows: 0..<split).columns,
            try snapshot.slicing(rows: split..<count).columns], records: records)
    }
    private func decode(_ stage: StagedSegment) throws -> ValidatedMappedBase {
        try MappedBaseFormat.decode(ReadOnlyMapping(url: stage.url, expectedBytes: stage.byteCount).bytes)
    }
    func testLegacyAndBlockedFilesRetainExactRecordsAndMappingAcrossBlockBoundaries() throws {
        for count in [0, 1, 127, 128, 129, 1025] {
            let source = try source(count)
            var flat: StagedSegment? = try MappedBaseFormat.stage(source: source, directory: directory, encoding: .flat)
            var compressed: StagedSegment? = try MappedBaseFormat.stage(source: source, directory: directory)
            let old = try decode(flat!), new = try decode(compressed!)
            XCTAssertEqual(old.token, new.token); XCTAssertEqual(old.identities.session, new.identities.session)
            XCTAssertEqual(old.records.metadataBytes.count, count * 40)
            XCTAssertEqual(new.records.metadataBytes.count, 0, "No expanded metadata arena")
            XCTAssertTrue(new.records.isMapped)
            if count > 128 { XCTAssertLessThan(compressed!.byteCount, flat!.byteCount) }
            flat = nil; compressed = nil // mappings must survive unlink
            for row in 0..<count {
                let a = old.records.entry(at: row), b = new.records.entry(at: row)
                XCTAssertEqual(a.kind, b.kind); XCTAssertEqual(a.metadata, b.metadata)
                XCTAssertEqual(a.observation, b.observation)
                XCTAssertEqual(new.paths.parents[row], source.records[row].parent)
                XCTAssertEqual(new.identities.stableIDs[row], source.records[row].stableID)
            }
        }
    }
    func testBorrowedMetadataAndSparseDenseUpdatesPreserveHeldCompressedBase() throws {
        let source = try source(1025), stage = try MappedBaseFormat.stage(source: source, directory: directory)
        let base = try decode(stage).records
        var records = EntryRecordStore(base: base)
        let held = records
        XCTAssertEqual(records.mappedRowCount, source.count)
        XCTAssertEqual(records.storageBytes, 0)
        for id in UInt32(256)..<400 {
            let original = try XCTUnwrap(records.entry(id)), m = original.metadata
            let changed = TreeEntry(kind: original.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: m.size + 999, modificationSeconds: m.modificationSeconds,
                modificationNanoseconds: m.modificationNanoseconds, mode: m.mode))
            records.set(changed, at: id)
        }
        records.setObservation(nil, at: 500)
        for id in UInt32(1)...UInt32(source.count) {
            let before = try XCTUnwrap(held.entry(id)), after = try XCTUnwrap(records.entry(id))
            XCTAssertEqual(before.metadata, source.records[Int(id) - 1].metadata)
            XCTAssertEqual(before.observation, source.records[Int(id) - 1].observation)
            XCTAssertEqual(after.metadata.size, before.metadata.size + ((256..<400).contains(id) ? 999 : 0))
        }
        for number in UInt32(0)...4 {
            let page = try XCTUnwrap(records.page(number))
            page.withMetadata { at in
                for row in 0..<256 { XCTAssertEqual(at(row), page[row].metadata) }
            }
        }
        base.withMetadata { at in
            for row in (0..<source.count).reversed() { XCTAssertEqual(at(row), source.records[row].metadata) }
        }
    }
    func testNumericKeysKeepOverridesProjectionSentinelsAndHeldMappedPagesCorrect() throws {
        for encoding in [MappedBaseFormat.RecordEncoding.flat, .blocked] {
            let input = try source(1025)
            let stage = try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding)
            var records = EntryRecordStore(base: try decode(stage).records)
            let held = records
            for target in [8, 128, 129] {
                for row in 0..<target {
                    let id = UInt32(256 + row), old = try XCTUnwrap(records.entry(id)).metadata
                    records.set(TreeEntry(kind: row % 3 == 0 ? 1 : 3, metadata: EntryMetadata(device: old.device,
                        inode: old.inode, size: row % 2 == 0 ? .max : UInt64(row),
                        modificationSeconds: row % 2 == 0 ? .min : .max,
                        modificationNanoseconds: UInt32(row), mode: row % 3 == 0 ? 0o040755 : 0o100644)), at: id)
                }
                try assertKeys(records)
                try assertKeys(held)
            }
            records.remapDevices(try DeviceNumberTranslation([7: 11]))
            let previous = records
            let old = try XCTUnwrap(records.entry(65)).metadata
            records.set(TreeEntry(kind: 3, metadata: EntryMetadata(device: old.device, inode: old.inode,
                size: .max, modificationSeconds: .min, modificationNanoseconds: 999_999_999, mode: 0o100644)), at: 65)
            try assertKeys(records); try assertKeys(previous); try assertKeys(held)
            XCTAssertNotEqual(records.entry(65)?.metadata, previous.entry(65)?.metadata)
            for id in UInt32(1)...1025 { XCTAssertEqual(held.entry(id)?.metadata, input.records[Int(id) - 1].metadata) }
        }
    }
    private func assertKeys(_ records: EntryRecordStore) throws {
        for number in UInt32(0)...4 {
            let page = try XCTUnwrap(records.page(number))
            page.withSortKeys(SizeSortKey.self) { at in
                for row in (0..<256).reversed() {
                    let m = page.metadata(at: row)
                    XCTAssertEqual(at(row).value, m.isDirectory ? 0 : m.size)
                    XCTAssertEqual(page.sortKey(at: row, as: SizeSortKey.self), at(row))
                }
            }
            page.withSortKeys(ModificationKey.self) { at in
                for row in 0..<256 {
                    let m = page.metadata(at: row)
                    XCTAssertEqual(at(row).seconds, m.modificationSeconds)
                    XCTAssertEqual(at(row).nanoseconds, m.modificationNanoseconds)
                    XCTAssertEqual(page.sortKey(at: row, as: ModificationKey.self), at(row))
                }
            }
        }
    }

    private func put<T: FixedWidthInteger>(_ value: T, _ offset: Int, _ bytes: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes.replaceSubrange(offset..<offset + $0.count, with: $0) }
    }
    private func u64(_ bytes: Data, _ offset: Int) -> Int {
        bytes.withUnsafeBytes { Int(UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self))) }
    }
    func testNewFormatRejectsChecksummedCorruptCodecAndMismatchedOuterDescriptors() throws {
        let stage = try MappedBaseFormat.stage(source: source(129), directory: directory)
        let original = try Data(contentsOf: stage.url)
        let descriptor = 160 + 14 * 32, payload = u64(original, descriptor + 8)
        let firstBlock = payload + u64(original, payload + 64)
        let mutations: [(inout Data) -> Void] = [
            { self.put(UInt32(2), 8, &$0) },
            { self.put(UInt32(14), 32, &$0) },
            { self.put(UInt64(1), 160 + 9 * 32 + 16, &$0) },
            { self.put(UInt64.max, descriptor + 16, &$0) },
            { self.put(UInt64(payload + 1), descriptor + 8, &$0) },
            { $0[payload] ^= 1 },
            { self.put(UInt64.max, payload + 64, &$0) },
            { $0[firstBlock + 8] = 9 },
            { self.put(UInt64(1_000_000_000), firstBlock + 4 * 11, &$0) }
        ]
        for mutate in mutations {
            var bytes = original; mutate(&bytes)
            bytes.replaceSubrange(MappedBaseFormat.digestRange, with: repeatElement(UInt8(0), count: 32))
            bytes.replaceSubrange(MappedBaseFormat.digestRange, with: Array(SHA256.hash(data: bytes)))
            XCTAssertThrowsError(try MappedBaseFormat.decode(ImmutableColumn(Array(bytes))))
        }
        var damaged = original; damaged[payload + 16] ^= 1
        XCTAssertThrowsError(try MappedBaseFormat.decode(ImmutableColumn(Array(damaged))))
    }
    func testStreamingFailureDiscardsIncompleteStagingFile() throws {
        for encoding: MappedBaseFormat.RecordEncoding in [.flat, .blocked] {
            var input = try source(257); input.failAfter = 129
            XCTAssertThrowsError(try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding))
            input.failAfter = nil; input.omitLast = true
            XCTAssertThrowsError(try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding))
            let paths = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(paths.contains { $0.hasSuffix(".emstage") })
        }
    }
    func testStreamingCodecRejectsExtraAndMissingRowsBeforeHeaderPublication() throws {
        let entry = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 2, size: 3,
            modificationSeconds: 4, modificationNanoseconds: 5, mode: 0o100644))
        for produced in [127, 129] {
            var header = false
            XCTAssertThrowsError(try BlockedEntryRecords.encode(count: 128, forEachEntry: { visit in
                for _ in 0..<produced { try visit(entry) }
            }, emit: { offset, _ in if offset == 0 { header = true } }))
            XCTAssertFalse(header)
        }
    }
}
