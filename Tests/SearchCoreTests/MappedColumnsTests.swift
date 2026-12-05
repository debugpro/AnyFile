import XCTest
import Darwin
import BenchmarkSupport
@testable import SearchCore

final class MappedColumnsTests: XCTestCase {
    func testClippedMappingDropsWholeFileAndKeepsSameInode() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let page = Int(getpagesize()), data = Data((0..<(page * 4 + 3)).map { UInt8($0 % 251) })
        try data.write(to: file)
        weak var whole: ReadOnlyMapping?
        var clipped: ImmutableColumn<UInt8>?
        let range = (page + 7)..<(page * 2 + 3)
        do {
            let mapping = try ReadOnlyMapping(url: file, expectedBytes: data.count)
            whole = mapping
            // Replace the path before clipping: the section must map the old FD.
            try FileManager.default.removeItem(at: file)
            try Data(repeating: 0, count: data.count).write(to: file)
            clipped = try mapping.bytes.slice(range).retainingMappedRange()
        }
        XCTAssertNil(whole)
        XCTAssertTrue(clipped!.isMapped)
        XCTAssertEqual(clipped!.copiedData(), data.subdata(in: range))
        XCTAssertEqual(try clipped!.slice(3..<clipped!.count).retainingMappedRange().copiedData(), data.subdata(in: (range.lowerBound + 3)..<range.upperBound))
        clipped = nil
    }

    func testMappedSlicesSearchArchiveGlobAndLifetimeAfterUnlink() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("columns")
        let names = ["skip", "A中文2.txt", "a中文10.txt", "Cafe\u{301}", "É.txt", "", "literal*?", "tail"]
        var builder = SnapshotBuilder()
        for (row, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(row % 3)) }
        let data = builder.finish().archiveColumns()
        try data.write(to: file)
        weak var weakMapping: ReadOnlyMapping?
        var retained: IndexSnapshot?
        do {
            let mapping = try ReadOnlyMapping(url: file, expectedBytes: data.count)
            weakMapping = mapping
            let full = try IndexSnapshot.restoreColumns(mapping.bytes, token: SnapshotToken())
            XCTAssertTrue(full.hasMappedNames)
            for range in [0..<0, 0..<8, 1..<7, 5..<6, 8..<8] {
                let slice = try full.slicing(rows: range)
                let nested = try slice.slicing(rows: 0..<slice.count)
                var reference = SnapshotBuilder()
                for row in range { try reference.append(name: names[row], kind: UInt8(row % 3)) }
                XCTAssertEqual(nested.archiveColumns(), reference.finish().archiveColumns())
                if !range.isEmpty {
                    var tail = SnapshotBuilder()
                    for row in range.dropFirst() { try tail.append(name: names[row], kind: UInt8(row % 3)) }
                    XCTAssertEqual(try nested.slicing(rows: 1..<nested.count).archiveColumns(), tail.finish().archiveColumns())
                }
                let roundTrip = try IndexSnapshot.restoreColumns(nested.archiveColumns(), token: nested.token)
                for query in ["", "中文", "CAFÉ", "missing"] {
                    let request = try SearchRequest(literal: query, topK: 20)
                    let result = try CompactSearchEngine().search(request, snapshot: nested)
                    try ReferenceEngine.validate(result, against: ReferenceEngine.search(request, snapshot: reference.finish()))
                    XCTAssertEqual(result.allEntryIDs(), try CompactSearchEngine().search(request, snapshot: roundTrip).allEntryIDs())
                }
                for row in 0..<nested.count {
                    for glob in ["*中文?.txt", "*", "?", "*é*", "literal\\*\\?"] {
                        let pattern = FilenamePattern(glob)
                        XCTAssertEqual(pattern.matches(snapshot: nested, row: row), pattern.matches(name: names[range.lowerBound + row]))
                    }
                }
            }
            XCTAssertThrowsError(try full.slicing(rows: -1..<1))
            XCTAssertThrowsError(try full.slicing(rows: 0..<9))
            retained = try full.slicing(rows: 1..<4)
            XCTAssertLessThan(retained!.compareName(at: 0, to: retained!, row: 1), 0)
            try FileManager.default.removeItem(at: file)
        }
        XCTAssertNotNil(weakMapping)
        XCTAssertEqual(retained!.name(at: 2), names[3])
        XCTAssertEqual(try CompactSearchEngine().search(SearchRequest(literal: "中文"), snapshot: retained!).totalCount, 2)
        retained = nil
        XCTAssertNil(weakMapping)
    }

    func testMappingChecksSizeTypeSymlinkAndMalformedColumnBounds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("columns"), link = directory.appendingPathComponent("link")
        var out = BinaryWriter()
        out.integer(UInt32(1)); out.bytes(Data([97])); out.u32s([0, UInt32.max])
        out.bytes(Data([97])); out.u32s([0, 1]); out.bytes(Data([3]))
        try out.data.write(to: file)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.path)
        XCTAssertThrowsError(try ReadOnlyMapping(url: file, expectedBytes: out.data.count + 1))
        XCTAssertThrowsError(try ReadOnlyMapping(url: file, expectedBytes: 0))
        XCTAssertThrowsError(try ReadOnlyMapping(url: directory, expectedBytes: 1))
        XCTAssertThrowsError(try ReadOnlyMapping(url: link, expectedBytes: out.data.count))
        let fifo = directory.appendingPathComponent("fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try ReadOnlyMapping(url: fifo, expectedBytes: 1))
        let mapped = try ReadOnlyMapping(url: file, expectedBytes: out.data.count)
        XCTAssertThrowsError(try IndexSnapshot.restoreColumns(mapped.bytes, token: SnapshotToken()))
        for size in 0..<out.data.count {
            XCTAssertThrowsError(try IndexSnapshot.restoreColumns(mapped.bytes.slice(0..<size), token: SnapshotToken()))
        }
    }
}
