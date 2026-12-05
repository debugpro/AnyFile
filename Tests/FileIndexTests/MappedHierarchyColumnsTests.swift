import XCTest
import SearchCore
@testable import FileIndex

final class MappedHierarchyColumnsTests: XCTestCase {
    private func fixture(names: [String] = ["d", "a", "é", "z"],
                         parents: [UInt32] = [.max, 0, 0, .max],
                         offsets: [UInt32] = [0, 2, 4, 4, 4, 4],
                         children: [UInt32] = [0, 3, 1, 2],
                         positions: [UInt32] = [0, 2, 3, 1],
                         flags: [UInt8] = [2], prefix: Bool = false) throws -> MappedTreeBase {
        var search = SnapshotBuilder(), metadata = BinaryWriter(), integers = BinaryWriter()
        if prefix { try search.append(name: "unused-prefix-bytes", kind: 3) }
        for (row, name) in names.enumerated() {
            try search.append(name: name, kind: row == 0 ? 1 : 3)
            metadata.integer(UInt64(1)); metadata.integer(UInt64(row + 1)); metadata.integer(UInt64(0))
            metadata.integer(Int64(0)); metadata.integer(UInt32(0))
            metadata.integer(UInt32(row == 0 ? 0o40755 : 0o100644))
        }
        for values in [parents, offsets, children, positions] { for value in values { integers.integer(value) } }
        for flag in flags { integers.integer(flag) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try integers.data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let mapping = try ReadOnlyMapping(url: url, expectedBytes: integers.data.count)
        var start = 0
        func column(_ count: Int) throws -> ImmutableColumn<UInt32> {
            defer { start += count * 4 }
            return try ImmutableColumn(alignedLittleEndian: mapping.bytes.slice(start..<start + count * 4))
        }
        let parentColumn = try column(parents.count), offsetColumn = try column(offsets.count)
        let childColumn = try column(children.count), positionColumn = try column(positions.count)
        let all = search.finish()
        let snapshot: IndexSnapshot
        if prefix { snapshot = try all.slicing(rows: 1..<(names.count + 1)) }
        else { snapshot = all }
        return try MappedTreeBase(search: snapshot, parents: parentColumn, offsets: offsetColumn,
            children: childColumn, positions: positionColumn,
            unicodeParents: mapping.bytes.slice(start..<mapping.count),
            records: MappedEntryRecords(metadata: ImmutableColumn(Array(metadata.data)), kinds: snapshot.kindColumn))
    }
    func testMappedAdjacencyLookupAndSiblingLinksSurviveUnlink() throws {
        let base = try fixture()
        XCTAssertEqual(base.storageBytes, 0)
        XCTAssertEqual(base.firstChild(0), 1); XCTAssertEqual(base.firstChild(1), 2)
        XCTAssertEqual(base.find(name: "e\u{301}", parent: 1), 3)
        XCTAssertEqual(base.find(name: "a", parent: 1), 2)
        XCTAssertNil(base.find(name: "a", parent: 0)); XCTAssertNil(base.find(name: "missing", parent: 1))
        XCTAssertEqual(base.node(1)?.next, 4); XCTAssertEqual(base.node(4)?.previous, 1)
        XCTAssertEqual(base.node(2)?.next, 3); XCTAssertEqual(base.node(3)?.previous, 2)
        XCTAssertEqual(base.node(3)?.parent, 1); XCTAssertEqual(base.name(3), "é")
    }
    func testBorrowedHierarchyWithNonzeroArenaOffsetsAndEmptySlices() throws {
        let base = try fixture(prefix: true)
        XCTAssertEqual(base.find(name: "a", parent: 1), 2)
        XCTAssertEqual(base.find(name: "e\u{301}", parent: 1), 3)
        XCTAssertEqual(base.name(4), "z")
        XCTAssertEqual(base.node(3)?.previous, 2)
        let empty = try fixture(names: [], parents: [], offsets: [0, 0], children: [], positions: [], flags: [0], prefix: true)
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(empty.firstChild(0), 0)
        XCTAssertThrowsError(try fixture(flags: [0], prefix: true))
        XCTAssertThrowsError(try fixture(children: [0, .max, 1, 2], prefix: true))
    }
    func testRejectsCorruptAdjacencyAndCanonicalUnicodeDuplicates() throws {
        XCTAssertThrowsError(try fixture(parents: [.max, 1, 0, .max]))
        XCTAssertThrowsError(try fixture(offsets: [0, 2, 5, 4, 4, 4]))
        XCTAssertThrowsError(try fixture(children: [0, .max, 1, 2]))
        XCTAssertThrowsError(try fixture(children: [0, 3, 1, 1]))
        XCTAssertThrowsError(try fixture(children: [3, 0, 1, 2], positions: [1, 2, 3, 0]))
        XCTAssertThrowsError(try fixture(positions: [0, 2, 2, 1]))
        XCTAssertThrowsError(try fixture(flags: [0]))
        XCTAssertThrowsError(try fixture(flags: [3]))
        XCTAssertThrowsError(try fixture(flags: [130]))
        XCTAssertThrowsError(try fixture(names: ["d", "e\u{301}", "é", "z"]))
        XCTAssertThrowsError(try fixture(names: ["d", "../a", "é", "z"]))
        XCTAssertThrowsError(try fixture(names: ["d", "x.png", "é", "z"]), "kind must match image extension")
    }
    func testEmptyHierarchyStillHasSyntheticRootOffsetAndFlag() throws {
        let base = try fixture(names: [], parents: [], offsets: [0, 0], children: [], positions: [], flags: [0])
        XCTAssertEqual(base.count, 0); XCTAssertEqual(base.firstChild(0), 0)
        XCTAssertNil(base.node(1)); XCTAssertNil(base.find(name: "x", parent: 0))
        XCTAssertThrowsError(try fixture(names: [], parents: [], offsets: [0, 0], children: [], positions: [], flags: [1]))
    }
    func testByteKindClassificationMatchesFoundationForDotfilesCaseAndUnicode() {
        let prefixes = ["", "a", ".", "..", "a..", "..a", ".hidden", "~user", "a:b", "a ", "a\n", "\u{301}", "é", "e\u{301}", "文件"]
        let suffixes = ["", "png", "PNG", "pNg", "jpg", "jPg", "jpeg", "JPeG", "HEIC", "txt", "png~", "png ", "pKg", "ＰＮＧ"]
        var names = prefixes.flatMap { prefix in suffixes.flatMap { [prefix + "." + $0, prefix + $0] } }
        for code in 1..<128 where code != 47 {
            let scalar = String(UnicodeScalar(code)!)
            names.append(scalar + ".PNG"); names.append("a." + scalar + "jpg")
        }
        for name in names {
            let image = ["png", "jpg", "jpeg", "heic"].contains((name as NSString).pathExtension.lowercased())
            for (mode, expected) in [(UInt32(0o100644), UInt8(image ? 4 : 3)), (0o040755, 1), (0o120777, 2), (0o140666, 0), (0, 0)] {
                let actual = Array(name.utf8).withUnsafeBufferPointer { FileEntryKind.classify(mode: mode, name: $0) }
                XCTAssertEqual(actual, expected, "\(name.debugDescription), mode \(mode)")
            }
        }
    }
    func testValidatedNamesStillEnforceIdentityLengthLimit() throws {
        XCTAssertNoThrow(try fixture(names: ["d", String(repeating: "a", count: 4096), "é", "z"]))
        XCTAssertThrowsError(try fixture(names: ["d", String(repeating: "a", count: 4097), "é", "z"]))
    }
}
