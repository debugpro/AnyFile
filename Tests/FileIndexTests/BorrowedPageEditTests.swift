import XCTest
import Foundation
@testable import FileIndex

final class BorrowedPageEditTests: XCTestCase {
    private let root = "/fixture"
    private func entry(_ inode: UInt64, size: UInt64 = 1, symlink: Bool = false) -> TreeEntry {
        let mode: UInt32 = symlink ? 0o120777 : 0o100644
        return TreeEntry(kind: symlink ? 2 : 3, metadata: EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 2, modificationNanoseconds: 3, mode: mode),
            observation: EntryObservation(object: ObjectObservation(device: 1, inode: inode,
                birthSeconds: 100, birthNanoseconds: 4, generation: 5, type: mode & 0o170000), links: 1))
    }
    private func compare(_ old: FilePage?, changes: [DeltaChange], indices: [Int], shared: Bool) throws {
        var reference = old.map { Dictionary(uniqueKeysWithValues: zip($0.paths, $0.entries)) } ?? [:]
        for index in indices {
            let change = changes[index], path = (root + "/" + change.relativePath)
            if let entry = change.entry { reference[path] = entry }
            else { XCTAssertNotNil(reference.removeValue(forKey: path)) }
        }
        var table = EntryTable(root: root)
        for (path, entry) in reference { table[path] = entry }
        let pages = try FilePage.rebuilding(old, changes: changes, indices: indices, root: root, shared: shared ? table : nil)
        let expected = reference.keys.sorted(by: recoveryPathPrecedes)
        let actual = pages.flatMap { Array($0.paths) }
        XCTAssertEqual(actual.map { Array($0.utf8) }, expected.map { Array($0.utf8) })
        XCTAssertTrue(pages.allSatisfy { $0.paths.count <= PagedFileIndexSnapshot.pageSize })
        var row = 0
        for page in pages {
            for i in page.paths.indices {
                XCTAssertTrue(observedEqual(page.entries[i], reference[expected[row]]), expected[row])
                row += 1
            }
        }
        XCTAssertEqual(row, reference.count)
    }
    func testWideGroupBeforeFirstPageUsesSharedRecordsAndKeepsCompleteRows() throws {
        let oldPaths = [root + "/middle.txt", root + "/z-delete.txt"]
        let old = try FilePage(paths: oldPaths, entries: [entry(1), entry(2)])
        var changes = (0..<10000).map { DeltaChange(relativePath: String(format: "000-new-%05d.txt", $0), entry: entry(UInt64($0 + 100))) }
        changes.append(DeltaChange(relativePath: "middle.txt", entry: entry(1, size: 99)))
        changes.append(DeltaChange(relativePath: "z-delete.txt", entry: nil))
        changes.append(DeltaChange(relativePath: "新建-é.txt", entry: entry(50000)))
        let indices = Array(changes.indices.reversed())
        try compare(old, changes: changes, indices: indices, shared: true)
        var table = EntryTable(root: root)
        for change in changes { table[(root + "/" + change.relativePath)] = change.entry }
        let pages = try FilePage.rebuilding(old, changes: changes, indices: indices, root: root, shared: table)
        XCTAssertTrue(pages.allSatisfy { $0.entries.ownedRecordCount == 0 && $0.entries.lineage == table.lineage })
        XCTAssertEqual(old.entries[0].metadata.size, 1)
    }
    func testMixedKindMetadataAndDeletionRowsPreserveObservations() throws {
        let paths = (0..<512).map { root + String(format: "/file-%04d.txt", $0) }
        let old = try FilePage(paths: paths, entries: paths.indices.map { entry(UInt64($0 + 1)) })
        var changes: [DeltaChange] = []
        for i in paths.indices {
            let relative = String(paths[i].dropFirst(root.count + 1))
            if i % 3 == 0 { changes.append(DeltaChange(relativePath: relative, entry: nil)) }
            else if i % 5 == 0 { changes.append(DeltaChange(relativePath: relative, entry: entry(UInt64(i + 1), size: 999, symlink: true))) }
        }
        for i in 0..<6000 { changes.append(DeltaChange(relativePath: String(format: "000-é-%05d.txt", i), entry: entry(UInt64(10000 + i)))) }
        for shared in [false, true] { try compare(old, changes: changes, indices: Array(changes.indices.reversed()), shared: shared) }
        XCTAssertThrowsError(try FilePage.rebuilding(old, changes: [DeltaChange(relativePath: "not-present", entry: nil)], indices: [0], root: root))
    }
    func testSequentialCanonicalAliasesKeepOriginalLastWriteSemantics() throws {
        let paths = [root + "/keep.txt", root + "/é.txt"]
        let old = try FilePage(paths: paths, entries: [entry(1), entry(2)])
        let changes = [DeltaChange(relativePath: "e\u{301}.txt", entry: entry(2, size: 9)),
            DeltaChange(relativePath: "é.txt", entry: nil),
            DeltaChange(relativePath: "e\u{301}.txt", entry: entry(3, size: 17))]
        try compare(old, changes: changes, indices: [0, 1, 2], shared: false)
    }
    func testUnknownMutableAccessorsAreSnapshottedOnce() throws {
        final class Stateful: DeltaBatch {
            let records: [TreeEntry]
            var pathReads = [0, 0], entryReads = [0, 0]
            init(_ records: [TreeEntry]) { self.records = records }
            var startIndex: Int { 0 }; var endIndex: Int { 2 }
            subscript(index: Int) -> DeltaChange { DeltaChange(relativePath: "file-\(index).txt", entry: records[index]) }
            func fullPath(at index: Int, root: String) -> String {
                pathReads[index] += 1
                return root + "/" + (pathReads[index] == 1 ? "file-\(index).txt" : "changed-\(index).txt")
            }
            func entry(at index: Int) -> TreeEntry? {
                entryReads[index] += 1
                return entryReads[index] == 1 ? records[index] : nil
            }
        }
        let changes = Stateful([entry(1), entry(2)])
        let pages = try FilePage.rebuilding(nil, changes: changes, indices: [1, 0], root: root)
        XCTAssertEqual(pages.flatMap { Array($0.paths) }, [root + "/file-0.txt", root + "/file-1.txt"])
        XCTAssertEqual(changes.pathReads, [1, 1]); XCTAssertEqual(changes.entryReads, [1, 1])
        XCTAssertEqual(pages.reduce(0) { $0 + $1.entries.count }, 2)
    }
}
