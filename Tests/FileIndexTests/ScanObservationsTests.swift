import XCTest
import SearchCore
@testable import FileIndex

final class ScanObservationsTests: XCTestCase {
    func testCompactValuesPreserveAllFieldsAndBorrowImmutableMetadata() throws {
        var metadata: [EntryMetadata] = [], observations: [EntryObservation] = []
        for row in 0..<4097 {
            let m = EntryMetadata(device: UInt64(row % 3), inode: UInt64(row + 7), size: UInt64(row),
                modificationSeconds: -5, modificationNanoseconds: 999_999_999,
                mode: row % 2 == 0 ? 0o040755 : 0o100644)
            metadata.append(m)
            observations.append(EntryObservation(object: ObjectObservation(device: m.device, inode: m.inode,
                birthSeconds: row % 2 == 0 ? Int64.min : Int64.max,
                birthNanoseconds: row % 3 == 0 ? Int64.min : Int64.max,
                generation: UInt32.max - UInt32(row), type: m.mode & 0o170000), links: UInt16(row)))
        }
        let view = ScanObservations(metadata: metadata, compact: observations.map(ScanObservation.init))
        let legacy = ScanObservations(observations)
        XCTAssertEqual(Array(view), observations); XCTAssertEqual(Array(legacy), observations)
        metadata.removeAll(); observations.removeAll()
        XCTAssertEqual(view.count, 4097)
        XCTAssertEqual(view[4096], legacy[4096])
        XCTAssertEqual(MemoryLayout<ScanObservation>.stride, 24)
        XCTAssertLessThan(view.columnBytes, legacy.columnBytes)
    }

    func testCompactAndLegacyScansEncodeIdenticalInitialBase() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        var builder = SnapshotBuilder()
        for name in ["foo", "\u{301}child", "foo.txt", "cafe\u{301}", "İstanbul"] { try builder.append(name: name) }
        var metadata: [EntryMetadata] = []
        for row in 0..<5 {
            let mode: UInt32 = row == 0 ? 0o040755 : 0o100644
            metadata.append(EntryMetadata(device: 8, inode: UInt64(row + 1), size: UInt64(row),
                modificationSeconds: Int64(row), modificationNanoseconds: 1,
                mode: mode))
        }
        let observations = metadata.map { m in EntryObservation(object: ObjectObservation(device: m.device,
            inode: m.inode, birthSeconds: -123, birthNanoseconds: 999_999_999,
            generation: 7, type: m.mode & 0o170000), links: 1) }
        let search = builder.finish(), date = Date(), parents: [UInt32] = [.max, 0, .max, .max, .max]
        let a = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: search, parents: parents, metadata: metadata, observations: observations)
        let b = ScannedIndex(root: a.root, startedAt: date, completedAt: date, coverage: a.coverage,
            search: search, parents: parents, metadata: metadata, compactObservations: observations.map(ScanObservation.init))
        let session = UUID()
        let old = try MappedBaseFormat.stage(source: CanonicalMappedBaseSource(initial: a, session: session), directory: writer.canonical)
        let compact = try MappedBaseFormat.stage(source: CanonicalMappedBaseSource(initial: b, session: session), directory: writer.canonical)
        XCTAssertEqual(try Data(contentsOf: old.url), try Data(contentsOf: compact.url))
        XCTAssertEqual(try CanonicalScan.rowOrder(a), [3, 0, 2, 1, 4])
        let empty = ScanObservations(metadata: [], compact: [])
        XCTAssertTrue(empty.isEmpty)
    }
}
