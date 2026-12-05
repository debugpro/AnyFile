import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class BlockedEntryRecordsTests: XCTestCase {
    private func entry(_ value: UInt64, seconds: Int64, observed: Bool) -> TreeEntry {
        let mode = UInt32(truncatingIfNeeded: value)
        let metadata = EntryMetadata(device: value, inode: value ^ 0x9010203040506070, size: value,
            modificationSeconds: seconds, modificationNanoseconds: UInt32(value % 1_000_000_000), mode: mode)
        var result = TreeEntry(kind: UInt8(value % 9), metadata: metadata)
        if observed {
            result.observation = EntryObservation(object: ObjectObservation(device: metadata.device, inode: metadata.inode,
                birthSeconds: seconds, birthNanoseconds: Int64(value % 1_000_000_000),
                generation: UInt32(truncatingIfNeeded: value), type: mode & 0o170000), links: UInt16(truncatingIfNeeded: value))
        }
        return result
    }
    private func encoded(_ entries: [TreeEntry]) throws -> Data {
        var bytes = Data()
        let size = try BlockedEntryRecords.encode(count: entries.count, entryAt: { entries[$0] }) { offset, block in
            if bytes.count < offset + block.count { bytes.append(Data(repeating: 0, count: offset + block.count - bytes.count)) }
            bytes.replaceSubrange(offset..<offset + block.count, with: block)
        }
        XCTAssertEqual(size, bytes.count)
        return bytes
    }
    private func decoded(_ bytes: Data, _ entries: [TreeEntry]) throws -> BlockedEntryRecords {
        try BlockedEntryRecords(bytes: ImmutableColumn(Array(bytes)), kinds: ImmutableColumn(entries.map(\.kind)))
    }
    private func assertEntry(_ actual: TreeEntry, _ expected: TreeEntry,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.kind, expected.kind, file: file, line: line)
        XCTAssertEqual(actual.metadata, expected.metadata, file: file, line: line)
        XCTAssertEqual(actual.observation, expected.observation, file: file, line: line)
    }
    private func put(_ value: UInt64, into bytes: inout Data, at offset: Int, width: Int = 8) {
        for byte in 0..<width { bytes[offset + byte] = UInt8(truncatingIfNeeded: value >> (8 * byte)) }
    }

    func testBoundariesSignedUnsignedExtremaAndAbsentObservations() throws {
        let values: [UInt64] = [0, 1, 255, 256, 65_535, 65_536, 0xffffff, 0x1000000,
            0xffffffff, 0x100000000, 0xffffffffff, 0x10000000000, 0xffffffffffff,
            0x1000000000000, 0xffffffffffffff, 0x100000000000000, .max]
        let seconds: [Int64] = [.min, -1, 0, 1, .max]
        for count in [0, 1, 127, 128, 129, 257] {
            let entries = (0..<count).map { entry(values[$0 % values.count], seconds: seconds[$0 % seconds.count], observed: $0 % 3 != 0) }
            let records = try decoded(encoded(entries), entries)
            XCTAssertEqual(records.count, count)
            for row in entries.indices {
                assertEntry(records.entry(at: row), entries[row])
                XCTAssertEqual(records.metadata(at: row), entries[row].metadata)
            }
        }
        // Force each possible byte width without relying on mixed fields whose
        // largest value would make every column use eight bytes.
        for width in 0...8 {
            let maximum: UInt64 = width == 0 ? 0 : width == 8 ? .max : (UInt64(1) << (width * 8)) - 1
            let entries = [entry(0, seconds: 0, observed: true), entry(maximum, seconds: 0, observed: true)]
            let records = try decoded(encoded(entries), entries)
            assertEntry(records.entry(at: 0), entries[0]); assertEntry(records.entry(at: 1), entries[1])
        }
    }

    func testConstantColumnsAndMappingSurviveUnlinkWithoutDecodedRowCache() throws {
        let value = entry(17, seconds: -7, observed: true)
        let entries = Array(repeating: value, count: 1025), bytes = try encoded(entries)
        XCTAssertEqual(bytes.count, 64 + 10 * 8 + 9 * 121)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        var mapping: ReadOnlyMapping? = try ReadOnlyMapping(url: file, expectedBytes: bytes.count)
        weak var retired = mapping
        var records: BlockedEntryRecords? = try BlockedEntryRecords(bytes: mapping!.bytes, kinds: ImmutableColumn(entries.map(\.kind)))
        mapping = nil; XCTAssertNotNil(retired)
        XCTAssertTrue(records!.bytes.isMapped)
        try FileManager.default.removeItem(at: file)
        for index in entries.indices { assertEntry(records!.entry(at: index * 73 % entries.count), value) }
        records = nil; XCTAssertNil(retired)
    }

    func testRetainedEmissionsStayUnchangedWhileTheScratchBlockIsReused() throws {
        let entries = (0..<513).map { row in
            entry(UInt64(row) &* 0x123456789ab, seconds: Int64(row) - 257, observed: row % 3 != 0)
        }
        var emissions: [(Int, Data)] = []
        _ = try BlockedEntryRecords.encode(count: entries.count, entryAt: { entries[$0] }) {
            emissions.append(($0, $1))
        }
        let blocks = emissions.filter { $0.0 > 64 }
        XCTAssertEqual(blocks.count, 5)
        for (index, emission) in blocks.enumerated() {
            let single = try encoded(Array(entries[index * 128..<min(entries.count, (index + 1) * 128)]))
            XCTAssertEqual(emission.1, single.subdata(in: 80..<single.count))
        }
        var all = Data()
        for (offset, bytes) in emissions {
            if all.count < offset + bytes.count { all.append(Data(repeating: 0, count: offset + bytes.count - all.count)) }
            all.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
        let records = try decoded(all, entries)
        for row in entries.indices { assertEntry(records.entry(at: row), entries[row]) }
    }

    func testMalformedHeadersFieldsOverflowsAndAbsentObservationReject() throws {
        let entries = [entry(0, seconds: 0, observed: false), entry(.max, seconds: .max, observed: false)]
        let original = try encoded(entries), block = 64 + 2 * 8
        var mutations: [(Int, UInt64, Int)] = [(0, 0, 1), (8, 2, 4), (12, 127, 4),
            (16, 3, 8), (24, 2, 8), (32, UInt64(original.count + 1), 8), (40, 10, 4),
            (44, 1, 1), (64, .max, 8), (72, .max, 8), (block + 8, 9, 1), (block + 9, 120, 2),
            (block, 1, 8)] // device base + UInt64.max delta overflows.
        // Constant column base changes with no change to the encoded shape.
        let constantEntries = Array(repeating: entry(0, seconds: 0, observed: false), count: 2)
        let constant = try encoded(constantEntries)
        for (field, invalid) in [(4, UInt64(1_000_000_000)), (5, UInt64(UInt32.max) + 1),
            (7, UInt64(1_000_000_000)), (8, UInt64(UInt32.max) + 1), (9, UInt64(UInt16.max) + 1),
            (10, UInt64(2)), (6, (UInt64(1) << 63) + 1)] {
            var bytes = constant; put(invalid, into: &bytes, at: block + field * 11)
            XCTAssertThrowsError(try decoded(bytes, constantEntries))
        }
        mutations.append((block + 11 + 8, 9, 1))
        for (offset, value, width) in mutations {
            var bytes = original; put(value, into: &bytes, at: offset, width: width)
            XCTAssertThrowsError(try decoded(bytes, entries), "offset \(offset)")
        }
        for length in [0, 7, 63, 71, 79, block + 120, original.count - 1] {
            XCTAssertThrowsError(try decoded(Data(original.prefix(length)), entries))
        }
        var trailing = original; trailing.append(0); put(UInt64(trailing.count), into: &trailing, at: 32)
        XCTAssertThrowsError(try decoded(trailing, entries))
        var nonminimal = constant
        // A nonzero delta cannot be represented as a zero-width constant field.
        nonminimal[block + 8] = 1
        XCTAssertThrowsError(try decoded(nonminimal, constantEntries))
    }

    func testStreamingFailuresAndInvalidInputNeverEmitCompletedHeader() throws {
        enum Failure: Error { case expected }
        let value = entry(0, seconds: 0, observed: true)
        var fetched = 0, offsets: [Int] = []
        XCTAssertThrowsError(try BlockedEntryRecords.encode(count: 1000, entryAt: { _ in fetched += 1; return value }) { offset, _ in
            offsets.append(offset); throw Failure.expected
        })
        XCTAssertEqual(fetched, 128); XCTAssertEqual(offsets.count, 1); XCTAssertFalse(offsets.contains(0))
        offsets.removeAll()
        XCTAssertThrowsError(try BlockedEntryRecords.encode(count: 257, entryAt: { row in
            if row == 129 { throw Failure.expected }; return value
        }) { offset, _ in offsets.append(offset) })
        XCTAssertEqual(offsets.count, 1); XCTAssertFalse(offsets.contains(0))
        for count in [-1, Int(UInt32.max)] {
            XCTAssertThrowsError(try BlockedEntryRecords.encode(count: count, entryAt: { _ in XCTFail("must reject before fetching"); return value }, emit: { _, _ in XCTFail("must not emit") }))
        }
        let badTime = TreeEntry(kind: 1, metadata: EntryMetadata(device: 0, inode: 0, size: 0,
            modificationSeconds: 0, modificationNanoseconds: 1_000_000_000, mode: 0))
        XCTAssertThrowsError(try encoded([badTime]))
        for nanos in [-1, 1_000_000_000] {
            var bad = value
            bad.observation = EntryObservation(object: ObjectObservation(device: bad.metadata.device,
                inode: bad.metadata.inode, birthSeconds: 0, birthNanoseconds: Int64(nanos), generation: 0, type: 0), links: 1)
            XCTAssertThrowsError(try encoded([bad]))
        }
        // A mismatched object cannot be constructed through TreeEntry: its
        // setter enforces that invariant before this encoder can receive it.
        // Untrusted column counts instead reach and must fail this decoder.
        let bytes = try encoded([value])
        XCTAssertThrowsError(try BlockedEntryRecords(bytes: ImmutableColumn(Array(bytes)), kinds: ImmutableColumn<UInt8>([])))
    }

    func testSelectiveNumericKeysAcrossWidthsBlocksSignedExtremaAndMappingLifetime() throws {
        let seconds: [Int64] = [.min, -1, 0, 1, .max]
        var entries: [TreeEntry] = []
        for row in 0..<1031 {
            let width = row % 9
            let value: UInt64 = width == 0 ? 0 : width == 8 ? .max : (UInt64(1) << (width * 8)) - 1
            let mode: UInt32 = row % 7 == 0 ? 0o040755 : 0o100644
            entries.append(TreeEntry(kind: row % 7 == 0 ? 1 : 3, metadata: EntryMetadata(device: value,
                inode: UInt64(row), size: value, modificationSeconds: seconds[row % seconds.count],
                modificationNanoseconds: UInt32(row * 971 % 1_000_000_000), mode: mode)))
        }
        let bytes = try encoded(entries)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let records = try BlockedEntryRecords(bytes: ReadOnlyMapping(url: file, expectedBytes: bytes.count).bytes,
            kinds: ImmutableColumn(entries.map(\.kind)))
        try FileManager.default.removeItem(at: file)
        records.withSortKeys(SizeSortKey.self) { at in
            for index in entries.indices {
                let row = index * 73 % entries.count, expected = entries[row].metadata
                XCTAssertEqual(at(row).value, expected.isDirectory ? 0 : expected.size)
            }
        }
        records.withSortKeys(ModificationKey.self) { at in
            for row in entries.indices.reversed() {
                XCTAssertEqual(at(row).seconds, entries[row].metadata.modificationSeconds)
                XCTAssertEqual(at(row).nanoseconds, entries[row].metadata.modificationNanoseconds)
            }
        }
        XCTAssertEqual(MemoryLayout<SizeSortKey>.stride, MemoryLayout<UInt64>.stride)
        XCTAssertEqual(MemoryLayout<ModificationKey>.stride, 16)
    }

    func testRandomRecordsFullRoundTripAndIndependentAccessOrder() throws {
        var seed: UInt64 = 0xa8bce51d44009877
        let entries = (0..<4099).map { index -> TreeEntry in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let value = index % 7 == 0 ? seed : seed & 0xfffff
            return entry(value, seconds: Int64(bitPattern: seed), observed: index % 5 != 0)
        }
        let records = try decoded(encoded(entries), entries)
        for index in entries.indices {
            let row = index * 71 % entries.count
            assertEntry(records.entry(at: row), entries[row])
            XCTAssertEqual(records.metadata(at: row), entries[row].metadata)
        }
    }
}
