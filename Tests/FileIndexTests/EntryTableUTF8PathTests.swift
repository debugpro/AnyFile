import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class EntryTableUTF8PathTests: XCTestCase {
    private func entry(_ inode: UInt64, directory: Bool = false) -> TreeEntry {
        TreeEntry(kind: directory ? 1 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: 7,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: directory ? 0o040755 : 0o100644))
    }
    private func parity(_ table: EntryTable, file: StaticString = #filePath, line: UInt = #line) {
        for id in 0..<table.coordinateLimit {
            XCTAssertEqual(table.pathUTF8(atNode: UInt64(id)).map { Data($0.utf8) },
                           table.path(atNode: UInt64(id)).map { Data($0.utf8) }, "node=\(id)", file: file, line: line)
        }
        for id in [UInt64(UInt32.max), UInt64.max] {
            XCTAssertEqual(table.pathUTF8(atNode: id), table.path(atNode: id), file: file, line: line)
        }
    }
    func testOwnedUnicodeRootsByteLengthsAndVirtualParents() {
        for root in ["/", "/路径/é", "/路径/e\u{301}", "/root/\u{301}parent"] {
            var table = EntryTable(root: root)
            let prefix = root == "/" ? "/" : root + "/"
            let names = ["a", String(repeating: "x", count: 15), String(repeating: "x", count: 16),
                         String(repeating: "x", count: 31), String(repeating: "x", count: 32),
                         String(repeating: "x", count: 255), "🧑‍💻.txt", "\u{301}leading.txt", "one/é.txt", "two/e\u{301}.txt"]
            for (i, name) in names.enumerated() { table[prefix + name] = entry(UInt64(i + 1)) }
            parity(table)
            XCTAssertEqual(Data(table.pathUTF8(atNode: 0)!.utf8), Data(root.utf8))
        }
    }
    func testCopiesMovesRemovalsAndReusedLocalNodes() throws {
        var table = EntryTable(root: "/fixture")
        table["/fixture/folder"] = entry(1, directory: true)
        for i in 0..<600 { table["/fixture/folder/文件-\(i).txt"] = entry(UInt64(i + 2)) }
        let pinned = table
        table.removeValue(forKey: "/fixture/folder/文件-1.txt")
        table["/fixture/folder/reused-e\u{301}.txt"] = entry(900)
        try table.moveSubtree(from: "/fixture/folder", to: "/fixture/renamed")
        table["/fixture/renamed/文件-2.txt"] = entry(901)
        parity(pinned); parity(table)
        XCTAssertNotNil(pinned["/fixture/folder/文件-1.txt"])
        XCTAssertNil(table["/fixture/folder/文件-1.txt"])
    }
    func testDeepChainsAndInvalidCoordinates() {
        var table = EntryTable(root: "/路径/e\u{301}")
        var parent: UInt64 = 0
        for i in 0..<512 { parent = table.insert(name: "子层-\(i)", entry: entry(UInt64(i + 1), directory: true), parent: parent) }
        parity(table)
        XCTAssertNil(table.pathUTF8(atNode: UInt64(table.coordinateLimit + 100)))
        XCTAssertEqual(table.pathUTF8(atNode: parent).map { Data($0.utf8) }, table.path(atNode: parent).map { Data($0.utf8) })
    }
    func testMappedAndOwnedEdgesMatchOriginalPathFunction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-byte-path-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        var names = SnapshotBuilder()
        let records = [entry(1, directory: true), entry(2), entry(3, directory: true), entry(4)]
        for (name, value) in zip(["目录", "é.txt", "另一个", "e\u{301}.txt"], records) {
            try names.append(name: name, kind: value.kind)
        }
        let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: [.max, 0, .max, 2], metadata: records.map(\.metadata))
        let initial = IncrementalTree(scan, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(initial)
        let ids = try EntryIdentities(pages: pages, entries: initial.entries)
        _ = try writer.commitMapped(pages: pages, identities: ids, root: initial.root, coverage: initial.coverage,
            token: scan.search.token, startedAt: Date(), recovery: nil)
        let loaded = try PersistentIndexStore(directory: directory).loadTree().tree.entries
        XCTAssertGreaterThan(loaded.mappedRecordRows, 0)
        var changed = loaded
        try changed.moveSubtree(from: "/fixture/目录", to: "/fixture/changed")
        changed["/fixture/changed/\u{301}new.txt"] = entry(90)
        changed.removeValue(forKey: "/fixture/另一个/e\u{301}.txt")
        changed["/fixture/另一个/reused.txt"] = entry(91)
        parity(loaded); parity(changed)
    }
}
