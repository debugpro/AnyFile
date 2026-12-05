import XCTest
@testable import SearchCore

final class ColumnArchiveStreamTests: XCTestCase {
    func testStreamMatchesLegacyArchiveAcrossSlicesEmptyColumnsAndFailures() throws {
        var builder = SnapshotBuilder()
        for i in 0..<9000 { try builder.append(name: i % 7 == 0 ? "" : "Cafe\u{301}-中文-\(i)", kind: UInt8(i % 5)) }
        let source = builder.finish(), empty = SnapshotBuilder().finish()
        let cases = [[], [empty], [try source.slicing(rows: 0..<0)], [try source.slicing(rows: 0..<1)],
                     [try source.slicing(rows: 700..<5100), empty, try source.slicing(rows: 5100..<9000), try source.slicing(rows: 9..<17)]]
        for segments in cases {
            var reference = SnapshotBuilder()
            for segment in segments {
                for row in 0..<segment.count { try reference.append(copying: segment, row: row, kind: segment.kind(at: row)) }
            }
            let stream = try ColumnArchiveStream(segments: segments)
            var bytes = Data()
            try stream.write { bytes.append(contentsOf: $0) }
            XCTAssertEqual(bytes, reference.finish().archiveColumns())
            XCTAssertEqual(bytes.count, stream.byteCount)
            XCTAssertEqual(try IndexSnapshot.restoreColumns(bytes, token: source.token).count, stream.count)
            enum Failure: Error { case stopped }
            var writes = 0
            XCTAssertThrowsError(try stream.write { _ in writes += 1; throw Failure.stopped })
            XCTAssertEqual(writes, 1)
        }
    }
}
