import XCTest
import SearchCore
@testable import FileIndex

final class ParentRecordBindingTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false) -> TreeEntry {
        TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: inode,
            modificationSeconds: 1000, modificationNanoseconds: 0, mode: directory ? 0o040755 : 0o100644))
    }
    private func paths(_ values: [String]) throws -> PagePaths {
        var builder = SnapshotBuilder()
        for value in values {
            let bytes = Array(value.utf8), slash = try XCTUnwrap(bytes.lastIndex(of: 47))
            try builder.append(name: String(decoding: bytes[(slash + 1)...], as: UTF8.self), kind: 3)
        }
        return PagePaths(values, names: builder.finish())
    }
    private func verify(_ paths: PagePaths, _ table: EntryTable) throws {
        var reference = table.makePathLookup()
        let expected = try paths.map { try XCTUnwrap(reference.localNode(at: $0)) }
        let actual = try PageEntries(paths: paths, table: table)
        XCTAssertEqual(actual.count, expected.count)
        for row in paths.indices {
            XCTAssertEqual(actual.localNode(at: row).map(UInt64.init), expected[row])
            XCTAssertTrue(observedEqual(actual[row], table[paths[row]]))
        }
    }
    func testOwnedParentsMatchFullPathLookupAcrossRootUnicodeAndAliases() throws {
        for root in ["/fixture", "/"] {
            let prefix = root == "/" ? "" : root
            var table = EntryTable(root: root)
            for (index, name) in ["a", "b", "café", "cafe\u{301}", "\u{301}parent"].enumerated() {
                table[prefix + "/" + name] = entry(UInt64(index + 1), directory: true)
            }
            let values = [prefix + "/a/file.txt", prefix + "/a/张三.txt", prefix + "/b/file.txt",
                prefix + "/b/\u{301}leading", prefix + "/direct.txt", prefix + "/café/é.txt",
                prefix + "/cafe\u{301}/e\u{301}.txt", prefix + "/\u{301}parent/😀.txt", prefix + "/a/File.txt"]
            for (index, path) in values.enumerated() { table[path] = entry(UInt64(100 + index)) }
            try verify(paths(values), table)
            try verify(paths(values.reversed()), table)
        }
    }
    func testBaseSlicesAndInterleavedFragmentsUseTheCorrectParentCoordinateSpace() throws {
        var builder = SnapshotBuilder()
        let names = ["a", "one", "two", "b", "one", "two"]
        let parents: [UInt32] = [.max, 0, 0, .max, 3, 3]
        let metadata = names.indices.map { entry(UInt64($0 + 1), directory: $0 == 0 || $0 == 3).metadata }
        for row in names.indices { try builder.append(name: names[row], kind: row == 0 || row == 3 ? 1 : 3) }
        let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: metadata)
        let canonical = try CanonicalScan(scan)
        let original = try XCTUnwrap(canonical.pages().first)
        let base = try XCTUnwrap(original.paths.baseRange).base
        let leftNames = try original.search.slicing(rows: 0..<3), rightNames = try original.search.slicing(rows: 3..<6)
        let left = try PagePaths(base: base, rows: 0..<3, names: leftNames)
        let right = try PagePaths(base: base, rows: 3..<6, names: rightNames)
        var extraBuilder = SnapshotBuilder(); try extraBuilder.append(name: "other", kind: 3)
        let extraNames = extraBuilder.finish(), extra = PagePaths(["/fixture/new/other"], names: extraNames)
        let addresses: [UInt32] = [1, 1 << 16 | 1, 2 << 16, 2, 1 << 16 | 2, 0, 1 << 16]
        let selected = try IndexSnapshot.composing(sources: [leftNames, rightNames, extraNames],
            addresses: addresses, kinds: addresses.map { _ in 3 })
        let sources = [left, right, extra]
        let fallback = addresses.map { sources[Int($0 >> 16)][Int($0 & 0xffff)] }
        let fragments = PagePaths(composing: sources, addresses: addresses, names: selected, fallbackPaths: fallback)
        var table = IncrementalTree(canonical.scanned, storage: "/not-index").entries
        table["/fixture/new"] = entry(100, directory: true); table["/fixture/new/other"] = entry(101)
        try verify(left, table); try verify(right, table); try verify(fragments, table)
        // Reuse an old physical slot for another object, then recreate the same
        // pathname. Bindings must resolve the CURRENT table rather than trust
        // record coordinates from the original immutable path page.
        table["/fixture/a/one"] = nil
        table["/fixture/a/recycled"] = entry(200)
        table["/fixture/a/one"] = entry(201)
        try verify(fragments, table)
    }
    func testMissingParentOutsideRootAndDotComponentsStillReject() throws {
        var table = EntryTable(root: "/fixture")
        table["/fixture/a"] = entry(1, directory: true)
        table["/fixture/a/file"] = entry(2)
        for path in ["/elsewhere/a/file", "/fixture/missing/file", "/fixture/a/.", "/fixture/a/..", "/fixture/a/"] {
            var reference = table.makePathLookup(); XCTAssertNil(reference.localNode(at: path))
            XCTAssertThrowsError(try PageEntries(paths: paths([path]), table: table), path)
        }
    }
}
