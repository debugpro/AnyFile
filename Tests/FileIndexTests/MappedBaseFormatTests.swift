import XCTest
import Foundation
import CryptoKit
import SearchCore
@testable import FileIndex

final class MappedBaseFormatTests: XCTestCase {
    private struct Source: MappedBaseSource {
        let count: Int
        let token: SnapshotToken
        let stableSession: UUID
        let nextStableID: UInt64
        let searchColumns: [SnapshotColumnViews]
        var records: [MappedBaseRecord]
        func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
            for record in records { try visit(record) }
        }
    }
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mapped-format-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func source(names: [String] = ["a", "a.txt", "child", "z", "中文", "文件.txt"],
                        parents: [UInt32] = [.max, .max, 0, .max, .max, 4],
                        ids: [UInt64] = [9, 4, 12, 2, 15, 6]) throws -> Source {
        let token = SnapshotToken(generation: 7), session = UUID()
        var builder = SnapshotBuilder(), records: [MappedBaseRecord] = []
        for row in names.indices {
            let directory = parents.contains(UInt32(row))
            try builder.append(name: names[row], kind: directory ? 1 : 3)
            let metadata = EntryMetadata(device: 1, inode: UInt64(row + 100), size: UInt64(row * 7),
                modificationSeconds: -12 + Int64(row), modificationNanoseconds: 123,
                mode: directory ? 0o040755 : 0o100644)
            let observation = row == 1 ? nil : EntryObservation(object: ObjectObservation(device: metadata.device,
                inode: metadata.inode, birthSeconds: Int64(row + 1), birthNanoseconds: 456,
                generation: 3, type: metadata.mode & 0o170000), links: directory ? 2 : 1)
            records.append(MappedBaseRecord(row: row, parent: parents[row], metadata: metadata,
                                           observation: observation, stableID: ids[row]))
        }
        let snapshot = builder.finish(token: token), split = min(2, names.count)
        // Absolute arena offsets in later slices must be rebased by the writer.
        let columns = [try snapshot.slicing(rows: 0..<split).columns,
                       try snapshot.slicing(rows: split..<names.count).columns]
        return Source(count: names.count, token: token, stableSession: session,
                      nextStableID: (ids.max() ?? 0) + 10, searchColumns: columns, records: records)
    }
    private func encoded(_ source: Source? = nil, encoding: MappedBaseFormat.RecordEncoding = .flat) throws -> Data {
        let input = try source ?? self.source()
        let file = try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding)
        return try Data(contentsOf: file.url) // tiny corruption fixtures only
    }
    private func mapped(_ data: Data) throws -> ValidatedMappedBase {
        let url = directory.appendingPathComponent(UUID().uuidString + ".emseg")
        try data.write(to: url)
        let owner = try ReadOnlyMapping(url: url, expectedBytes: data.count)
        let decoded = try MappedBaseFormat.decode(owner.bytes)
        try FileManager.default.removeItem(at: url)
        return decoded // all columns must retain the already-open, unlinked inode
    }
    private func integer<T: FixedWidthInteger>(_ value: T, at offset: Int, in data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.replaceSubrange(offset..<offset + $0.count, with: $0) }
    }
    private func offset(_ section: MappedBaseFormat.Section, in data: Data) -> Int {
        let location = MappedBaseFormat.headerBytes + (Int(section.rawValue) - 1) * MappedBaseFormat.descriptorBytes + 8
        return data.withUnsafeBytes { Int(UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: location, as: UInt64.self))) }
    }
    private func resign(_ data: inout Data) {
        data.replaceSubrange(MappedBaseFormat.digestRange, with: repeatElement(UInt8(0), count: 32))
        let digest = Array(SHA256.hash(data: data))
        data.replaceSubrange(MappedBaseFormat.digestRange, with: digest)
    }
    private func rejects(_ mutate: (inout Data) -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
        var bytes = try encoded(); mutate(&bytes); resign(&bytes)
        XCTAssertThrowsError(try mapped(bytes), file: file, line: line)
    }

    func testSectionChecksumRejectsCorruptionInEveryPayloadColumn() throws {
        for encoding in [MappedBaseFormat.RecordEncoding.flat, .blocked] {
            let original = try encoded(encoding: encoding)
            for section in MappedBaseFormat.sections(encoding) {
                // The blocked format deliberately has empty flat-record columns.
                if encoding == .blocked && (section == .metadata || section == .observations) { continue }
                var broken = original
                let position = offset(section, in: broken)
                broken[position] ^= 1
                XCTAssertThrowsError(try mapped(broken)) { error in
                    XCTAssertTrue(String(describing: error).contains("mapped base checksum mismatch"),
                        "Unhashed or prematurely parsed section: \(section), \(error)")
                }
            }
        }
    }

    func testSearchColumnsReleaseFullInputMappingAndSurviveUnlink() throws {
        for encoding in [MappedBaseFormat.RecordEncoding.flat, .blocked] {
            let input = try source()
            let file = try MappedBaseFormat.stage(source: input, directory: directory, encoding: encoding)
            weak var originalMapping: ReadOnlyMapping?
            var retainedSearch: IndexSnapshot?
            do {
                let mapping = try ReadOnlyMapping(url: file.url, expectedBytes: file.byteCount)
                originalMapping = mapping
                let base = try MappedBaseFormat.decode(mapping.bytes)
                retainedSearch = base.paths.search
                try FileManager.default.removeItem(at: file.url)
                withExtendedLifetime(mapping) { XCTAssertNotNil(originalMapping) }
            }
            XCTAssertNil(originalMapping, "Name-only views must not pin the full input mapping")
            XCTAssertEqual(retainedSearch?.count, input.count)
            XCTAssertEqual(retainedSearch?.name(at: 4), "中文")
            XCTAssertEqual(retainedSearch?.name(at: 5), "文件.txt")
            retainedSearch = nil
        }
    }

    func testMappedRoundTripKeepsSharedColumnsStableIDsObservationsAndCanonicalOrder() throws {
        let input = try source(), bytes = try encoded(input), result = try mapped(bytes)
        XCTAssertEqual(result.token, input.token)
        XCTAssertEqual(result.identities.session, input.stableSession)
        XCTAssertEqual(result.identities.nextID, input.nextStableID)
        XCTAssertEqual(result.count, input.count)
        XCTAssertTrue(result.paths.search.hasMappedNames)
        XCTAssertTrue(result.paths.parents.isMapped)
        XCTAssertTrue(result.identities.isMapped)
        XCTAssertEqual(Array(result.identities.rowsByStableID), [3, 1, 5, 0, 2, 4])
        for row in 0..<input.count {
            XCTAssertEqual(result.records.entry(at: row).metadata, input.records[row].metadata)
            XCTAssertEqual(result.records.entry(at: row).observation, input.records[row].observation)
            XCTAssertEqual(result.paths.parents[row], input.records[row].parent)
            XCTAssertEqual(result.identities.stableIDs[row], input.records[row].stableID)
        }
        // The third row is a/child; a.txt correctly precedes its slash byte.
        XCTAssertEqual(result.paths.search.name(at: 1), "a.txt")
        XCTAssertEqual(result.paths.search.name(at: 2), "child")
    }

    func testEmptyBaseHasValidSentinelColumns() throws {
        let result = try mapped(encoded(source(names: [], parents: [], ids: [])))
        XCTAssertEqual(result.count, 0)
        XCTAssertEqual(result.identities.count, 0)
        XCTAssertEqual(result.paths.parents.count, 0)
    }

    func testMappedWriterConsumesScopedCompositeColumnsWithoutWholeIndexCollection() throws {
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
        let names = ["a", "a.txt", "child", "z", "中文", "文件.txt"]
        let input = try source(names: names)
        var even = SnapshotBuilder(), odd = SnapshotBuilder()
        let kinds: [UInt8] = [1, 3, 3, 3, 1, 3]
        for row in names.indices {
            if row % 2 == 0 { try even.append(name: names[row], kind: kinds[row]) }
            else { try odd.append(name: names[row], kind: kinds[row]) }
        }
        let mixed = try IndexSnapshot.composing(sources: [even.finish(), odd.finish()],
            addresses: names.indices.map { UInt32($0 % 2) << 16 | UInt32($0 / 2) }, kinds: kinds)
        for encoding in [MappedBaseFormat.RecordEncoding.flat, .blocked] {
            let counters = Counters()
            let scoped = Scoped(base: input, pages: [try mixed.slicing(rows: 0..<2), try mixed.slicing(rows: 2..<names.count)], counters: counters)
            let file = try MappedBaseFormat.stage(source: scoped, directory: directory, encoding: encoding)
            XCTAssertEqual(try Data(contentsOf: file.url), try encoded(input, encoding: encoding))
            XCTAssertEqual(counters.legacyReads, 0, "Mapped writing must not collect every materialized page")
            XCTAssertEqual(counters.visits, 2, "Size validation and output each request scoped page columns")
        }
    }

    func testRejectsTruncationHeaderChangesAndChecksumDamage() throws {
        let bytes = try encoded()
        for count in [0, 7, 40, 159, 607, bytes.count - 1] {
            XCTAssertThrowsError(try MappedBaseFormat.decode(ImmutableColumn(Array(bytes.prefix(count)))))
        }
        var damaged = bytes
        damaged[offset(.originalBytes, in: damaged)] ^= 1
        XCTAssertThrowsError(try mapped(damaged))
        try rejects { self.integer(UInt32(3), at: 8, in: &$0) }
        try rejects { self.integer(UInt32(1), at: 52, in: &$0) }
        try rejects { $0[144] = 1 }
        try rejects { self.integer(UInt64.max, at: 24, in: &$0) }
        try rejects { self.integer(UInt64(0), at: 96, in: &$0) }
        try rejects { data in data.append(0); self.integer(UInt64(data.count), at: 16, in: &data) }
    }

    func testRejectsUnalignedOverlappingWrongCountAndOverflowingSections() throws {
        let field = MappedBaseFormat.headerBytes + (Int(MappedBaseFormat.Section.parents.rawValue) - 1) * 32
        try rejects { data in self.integer(UInt64(self.offset(.parents, in: data) + 1), at: field + 8, in: &data) }
        try rejects { data in self.integer(UInt64(self.offset(.kinds, in: data)), at: field + 8, in: &data) }
        try rejects { self.integer(UInt64.max, at: field + 16, in: &$0) }
        try rejects { self.integer(UInt32(8), at: field + 4, in: &$0) }
        XCTAssertThrowsError(try MappedBaseFormat.layout(rows: Int(UInt32.max), names: 0, keys: 1))
        XCTAssertThrowsError(try MappedBaseFormat.layout(rows: 0, names: Int(UInt32.max) + 1, keys: 1))
    }

    func testRejectsParentCSRAndUnicodeBitsetCorruption() throws {
        try rejects { data in self.integer(UInt32(5), at: self.offset(.parents, in: data) + 8, in: &data) }
        try rejects { data in self.integer(UInt32(1), at: self.offset(.parents, in: data) + 8, in: &data) }
        try rejects { data in self.integer(UInt32(99), at: self.offset(.children, in: data), in: &data) }
        try rejects { data in self.integer(UInt32(0), at: self.offset(.positions, in: data) + 4, in: &data) }
        try rejects { data in data[self.offset(.unicodeParents, in: data)] = 0 }
        try rejects { data in data[self.offset(.unicodeParents, in: data)] |= 0x80 }
    }

    func testRejectsStableIDAndPermutationCorruption() throws {
        try rejects { data in self.integer(UInt64(0), at: self.offset(.stableIDs, in: data), in: &data) }
        try rejects { data in self.integer(UInt64(4), at: self.offset(.stableIDs, in: data), in: &data) }
        try rejects { data in self.integer(UInt32(3), at: self.offset(.identityRows, in: data) + 4, in: &data) }
        try rejects { data in self.integer(UInt32.max, at: self.offset(.identityRows, in: data), in: &data) }
        try rejects { self.integer(UInt64(12), at: 96, in: &$0) }
    }

    func testRejectsMalformedMetadataAndColdObservations() throws {
        try rejects { data in self.integer(UInt32(1_000_000_000), at: self.offset(.metadata, in: data) + 32, in: &data) }
        try rejects { data in self.integer(UInt32(1_000_000_000), at: self.offset(.observations, in: data) + 8, in: &data) }
        try rejects { data in data[self.offset(.observations, in: data) + 18] = 2 }
        try rejects { data in data[self.offset(.observations, in: data) + 19] = 1 }
        // Row 1 is absent: its entire 24-byte observation must remain zero.
        try rejects { data in data[self.offset(.observations, in: data) + 24] = 1 }
    }

    func testRejectsNoncanonicalRowsAndCanonicallyEquivalentSiblingNames() throws {
        let unordered = try source(names: ["z", "a"], parents: [.max, .max], ids: [1, 2])
        XCTAssertThrowsError(try mapped(encoded(unordered)))
        // Byte order is valid but e+acute and precomposed e-acute are the same name.
        let duplicate = try source(names: ["e\u{301}", "f", "é"], parents: [.max, .max, .max], ids: [1, 2, 3])
        XCTAssertThrowsError(try mapped(encoded(duplicate)))
    }
    func testSharedNameProofRejectsChecksummedMalformedUTF8AndParentModeMismatch() throws {
        try rejects { data in data[self.offset(.originalBytes, in: data)] = 0xff }
        // Change the directory's mode to regular-file while retaining its kind
        // and children: prior-parent kind validation must not trust wire flags.
        try rejects { data in self.integer(UInt32(0o100644), at: self.offset(.metadata, in: data) + 36, in: &data) }
        try rejects { data in data[self.offset(.kinds, in: data)] = 3 }
    }

    func testWriterRejectsInvalidSourceParentDuplicateIDAndTruncatedRecords() throws {
        var input = try source()
        let first = input.records[0]
        input.records[0] = MappedBaseRecord(row: 0, parent: 1, metadata: first.metadata,
                                          observation: first.observation, stableID: first.stableID)
        XCTAssertThrowsError(try MappedBaseFormat.stage(source: input, directory: directory, encoding: .flat))
        input = try source()
        input.records[0] = MappedBaseRecord(row: 0, parent: .max, metadata: first.metadata,
                                          observation: first.observation, stableID: input.records[1].stableID)
        XCTAssertThrowsError(try MappedBaseFormat.stage(source: input, directory: directory, encoding: .flat))
        input = try source(); input.records.removeLast()
        XCTAssertThrowsError(try MappedBaseFormat.stage(source: input, directory: directory, encoding: .flat))
    }
}
