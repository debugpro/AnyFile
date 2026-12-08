import XCTest
import SearchCore
@testable import FileIndex

final class CompressedScanRecordsTests: XCTestCase {
    private func entry(_ row: Int, directory: Bool? = nil) -> TreeEntry {
        let values: [UInt64] = [0, 1, 255, 256, 65_535, 65_536, 0xffffffff, 0x100000000, .max]
        let seconds: [Int64] = [.min, -1, 0, 1, .max]
        let value = values[row % values.count]
        let mode: UInt32 = (directory ?? (row % 7 == 0)) ? 0o040755 : 0o100644
        let metadata = EntryMetadata(device: value, inode: value ^ 0x9010203040506070, size: value,
            modificationSeconds: seconds[row % seconds.count],
            modificationNanoseconds: row % 2 == 0 ? 0 : 999_999_999, mode: mode)
        return TreeEntry(kind: metadata.isDirectory ? 1 : 3, metadata: metadata,
            observation: EntryObservation(object: ObjectObservation(device: metadata.device, inode: metadata.inode,
                birthSeconds: seconds[(row + 1) % seconds.count], birthNanoseconds: Int64(row % 2 == 0 ? 999_999_999 : 0),
                generation: UInt32(truncatingIfNeeded: value), type: mode & 0o170000),
                links: UInt16(truncatingIfNeeded: value)))
    }

    private func records(_ entries: [TreeEntry]) throws -> CompressedScanRecords {
        var builder = CompressedScanRecordBuilder()
        for entry in entries { try builder.append(entry) }
        // Nonzero offsets ensure the finished records retain the correct kind
        // slice, including the final partial block.
        let kinds = ImmutableColumn([UInt8(99)] + entries.map(\.kind) + [99])
        return try builder.finish(kinds: kinds.slice(1..<entries.count + 1))
    }

    func testBlockAndBitmapBoundariesPreserveEveryFieldAndHeldViews() throws {
        for count in [0, 1, 63, 64, 65, 127, 128, 129, 255, 256, 257, 4097] {
            var entries = (0..<count).map { entry($0) }
            var encoded: CompressedScanRecords? = try records(entries)
            let metadata = ScanMetadata(encoded!), observations = ScanObservations(encoded!)
            let expected = entries
            entries.removeAll(); encoded = nil
            XCTAssertEqual(metadata.materialized, expected.map(\.metadata))
            XCTAssertEqual(Array(observations), expected.map { $0.observation! })
            metadata.withDirectories { directory in
                for row in (0..<count).reversed() {
                    XCTAssertEqual(directory(row), expected[row].metadata.isDirectory)
                }
            }
            XCTAssertEqual(metadata, ScanMetadata(expected.map(\.metadata)))
        }
    }

    func testBuilderRejectsMissingObservationsAndInvalidTimestampFields() throws {
        var missing = CompressedScanRecordBuilder()
        let value = entry(1)
        XCTAssertThrowsError(try missing.append(TreeEntry(kind: value.kind, metadata: value.metadata)))
        for invalid in [-1, 1_000_000_000] {
            var builder = CompressedScanRecordBuilder()
            let m = value.metadata
            let observation = EntryObservation(object: ObjectObservation(device: m.device, inode: m.inode,
                birthSeconds: 0, birthNanoseconds: Int64(invalid), generation: 0, type: m.mode & 0o170000), links: 1)
            try builder.append(TreeEntry(kind: value.kind, metadata: m, observation: observation))
            XCTAssertThrowsError(try builder.finish(kinds: ImmutableColumn([value.kind])))
            XCTAssertThrowsError(try builder.append(value))
        }
        // TreeEntry itself prevents observations belonging to another object.
        // Timestamp domains remain the codec's responsibility.
        var invalidTime = CompressedScanRecordBuilder()
        let m = value.metadata
        let invalid = EntryMetadata(device: m.device, inode: m.inode, size: m.size,
            modificationSeconds: m.modificationSeconds, modificationNanoseconds: 1_000_000_000, mode: m.mode)
        try invalidTime.append(TreeEntry(kind: value.kind, metadata: invalid, observation: value.observation))
        XCTAssertThrowsError(try invalidTime.finish(kinds: ImmutableColumn([value.kind])))
    }

    func testBuilderCountAndSinglePublicationContract() throws {
        var builder = CompressedScanRecordBuilder()
        try builder.append(entry(0))
        XCTAssertThrowsError(try builder.finish(kinds: ImmutableColumn([])))
        let result = try builder.finish(kinds: ImmutableColumn([entry(0).kind]))
        XCTAssertEqual(result.entry(at: 0), entry(0))
        XCTAssertThrowsError(try builder.finish(kinds: ImmutableColumn([1])))
        XCTAssertThrowsError(try builder.append(entry(1)))
        XCTAssertEqual(result.entry(at: 0), entry(0))
    }

    func testDeviceSummaryMatchesIndependentAllRowCheck() throws {
        for entries in [[], [entry(1)], Array(repeating: entry(2), count: 257), (0..<257).map({ entry($0) })] {
            let compressed = ScanMetadata(try records(entries)), flat = ScanMetadata(entries.map(\.metadata))
            for device: UInt64 in [0, 1, 255, 256, 65_535, 65_536, 0xffffffff, 0x100000000, .max] {
                let expected = entries.contains { $0.metadata.device != device }
                XCTAssertEqual(compressed.containsDevice(otherThan: device), expected)
                XCTAssertEqual(flat.containsDevice(otherThan: device), expected)
            }
        }
    }

    func testConstantRecordsUseBoundedEncodedPayload() throws {
        let entries = Array(repeating: entry(1), count: 4097)
        let encoded = try records(entries)
        XCTAssertLessThan(encoded.encodedBytes, entries.count * 4)
        XCTAssertEqual(encoded.entry(at: 4096), entries[4096])
    }

    func testEncodedAndFlatScansProduceByteIdenticalMappedSegments() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        for count in [0, 1, 129, 257] {
            var names = SnapshotBuilder(), entries: [TreeEntry] = [], parents: [UInt32] = []
            for row in 0..<count {
                let value = entry(row, directory: row == 0)
                try names.append(name: row == 0 ? "foo" : ["foo.txt", "é", "e\u{301}", "中文", "🙂"][(row - 1) % 5] + "-\(row)", kind: value.kind)
                entries.append(value); parents.append(row % 3 == 0 || row == 0 ? .max : 0)
            }
            let search = names.finish(), date = Date(), session = UUID()
            let flat = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
                search: search, parents: parents, metadata: entries.map(\.metadata), observations: entries.map { $0.observation! })
            let encoded = ScannedIndex(root: flat.root, startedAt: date, completedAt: date, coverage: flat.coverage,
                search: search, parents: parents, encodedRecords: try records(entries))
            XCTAssertEqual(try CanonicalScan.rowOrder(flat), try CanonicalScan.rowOrder(encoded))
            for row in entries.indices {
                XCTAssertEqual(encoded.entry(at: row), entries[row])
                XCTAssertEqual(encoded.entry(at: row).observation, entries[row].observation)
            }
            let old = try MappedBaseFormat.stage(source: CanonicalMappedBaseSource(initial: flat, session: session), directory: writer.canonical)
            let new = try MappedBaseFormat.stage(source: CanonicalMappedBaseSource(initial: encoded, session: session), directory: writer.canonical)
            XCTAssertEqual(try Data(contentsOf: old.url), try Data(contentsOf: new.url))
        }
    }

    func testParentValidationUsesMetadataInsteadOfSearchKind() throws {
        var names = SnapshotBuilder()
        try names.append(name: "parent", kind: 1); try names.append(name: "child", kind: 3)
        let entries = [entry(1, directory: false), entry(2, directory: false)], date = Date()
        let encoded = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: names.finish(), parents: [.max, 0], encodedRecords: try records(entries))
        XCTAssertThrowsError(try CanonicalScan.rowOrder(encoded))
    }
}
