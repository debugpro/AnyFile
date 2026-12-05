import XCTest
import SearchCore
@testable import FileIndex

final class PagePathsTests: XCTestCase {
    func testComposedParentBytesStayExactAcrossGenerationsAndBoundDeadParents() throws {
        let rows = [("", "root"), ("/é", "one"), ("/e\u{301}", "two"), ("/目录", "\u{301}name")]
        var names = SnapshotBuilder()
        for (_, name) in rows { try names.append(name: name) }
        let originalNames = names.finish(), full = rows.map { $0.0 + "/" + $0.1 }
        let original = PagePaths(full, names: originalNames)
        var current = original, expected = full
        for _ in 0..<40 {
            let addresses = [UInt32(3), 1, 0, 2]
            expected = addresses.map { expected[Int($0)] }
            var nextNames = SnapshotBuilder()
            for path in expected { try nextNames.append(name: String(decoding: path.utf8.suffix(from: path.utf8.lastIndex(of: 47)!).dropFirst(), as: UTF8.self)) }
            current = PagePaths(composing: [current], addresses: addresses, names: nextNames.finish(), fallbackPaths: expected)
            XCTAssertEqual(current.map { Data($0.utf8) }, expected.map { Data($0.utf8) })
            XCTAssertLessThan(current.storedPathBytes, 256, "Flattened parent origins must not accumulate generations")
            for row in expected.indices {
                let bytes = Array(expected[row].utf8)
                for length in 0...bytes.count {
                    let probe = Array(bytes.prefix(length))
                    XCTAssertEqual(probe.withUnsafeBufferPointer { current.compare(at: row, utf8: $0) }.signum(), length == bytes.count ? 0 : 1)
                }
            }
        }
        var hugeNames = SnapshotBuilder(), hugePaths: [String] = []
        for row in 0..<200 {
            try hugeNames.append(name: "file")
            hugePaths.append("/" + String(repeating: "x", count: 1000) + "\(row)/file")
        }
        let huge = PagePaths(hugePaths, names: hugeNames.finish())
        var one = SnapshotBuilder(); try one.append(name: "file")
        let small = PagePaths(composing: [huge], addresses: [17], names: one.finish(), fallbackPaths: [hugePaths[17]])
        XCTAssertLessThan(small.storedPathBytes, 1100, "One remaining row must not pin 200KB of dead parent strings")
        XCTAssertEqual(small[0], hugePaths[17])
    }

    func testBorrowedPathComparisonMatchesIndependentBytesAndPartialUnicode() throws {
        let rows = [("", ""), ("", "file"), ("/foo", "a"), ("/foo.", "b"), ("/foo-", "中文"),
                    ("/é", "one.txt"), ("/e\u{301}", "one.txt"), ("/目录/🙂", "\u{301}file"), ("/p", "file10")]
        var builder = SnapshotBuilder(); try builder.append(name: "discarded-prefix", kind: 3)
        for (_, name) in rows { try builder.append(name: name, kind: 3) }
        let names = try builder.finish().slicing(rows: 1..<rows.count + 1)
        let strings = rows.map { $0.0 + "/" + $0.1 }, paths = PagePaths(strings, names: names)
        let bytes = strings.map { Array($0.utf8) }
        let targets: [[UInt8]] = bytes.flatMap { value -> [[UInt8]] in
            (0...value.count).map { Array(value.prefix($0)) }
        } + [[255], [0], [47, 255]]
        for row in bytes.indices {
            for target in targets {
                let expected = bytes[row] == target ? 0 : bytes[row].lexicographicallyPrecedes(target) ? -1 : 1
                XCTAssertEqual(target.withUnsafeBufferPointer { paths.compare(at: row, utf8: $0) }.signum(), expected)
            }
        }
    }
    func testExactUnicodePathsParentsAndNamesShareAnArena() throws {
        let rows = [("", "\u{301}root.txt"), ("/é", "one.txt"), ("/e\u{301}", "two.txt"),
                    ("/目录/🙂", "é"), ("/目录/🙂", "e\u{301}"), ("/目录/🙂", "\u{301}file")]
        var builder = SnapshotBuilder()
        for (_, name) in rows { try builder.append(name: name, kind: 3) }
        let expected = rows.map { $0.0 + "/" + $0.1 }
        let paths = PagePaths(expected, names: builder.finish())
        XCTAssertEqual(paths.parentCount, 4, "canonical-equivalent parents remain byte-distinct")
        XCTAssertEqual(paths.map { Data($0.utf8) }, expected.map { Data($0.utf8) })
        for row in rows.indices { XCTAssertEqual(Data(paths.parent(at: row).utf8), Data(rows[row].0.utf8)) }
        XCTAssertTrue(paths.matches(expected))
        var wrong = expected; wrong[1] = "/e\u{301}/one.txt"
        XCTAssertFalse(paths.matches(wrong))
    }

    func testLongSharedParentIsStoredOnceAndMetadataCopiesKeepPaths() throws {
        let parent = "/" + String(repeating: "目录-", count: 200)
        var names = SnapshotBuilder(), fullPaths: [String] = []
        let metadata = EntryMetadata(device: 1, inode: 2, size: 3, modificationSeconds: 4,
                                     modificationNanoseconds: 5, mode: 0o100644)
        for row in 0..<4096 {
            let name = "file-\(row).txt"
            fullPaths.append(parent + "/" + name); try names.append(name: name, kind: 3)
        }
        let entries = [TreeEntry](repeating: TreeEntry(kind: 3, metadata: metadata), count: fullPaths.count)
        let old = FilePage(paths: fullPaths, entries: entries, search: names.finish())
        XCTAssertEqual(old.paths.parentCount, 1)
        XCTAssertEqual(old.paths.storedPathBytes, parent.utf8.count + fullPaths.count * 2)
        var changed = entries; changed[123] = TreeEntry(kind: 4, metadata: metadata)
        let next = try FilePage(paths: old.paths, entries: changed, reusing: old)
        fullPaths.removeAll()
        XCTAssertEqual(next.search.kind(at: 123), 4); XCTAssertEqual(old.search.kind(at: 123), 3)
        XCTAssertEqual(next.paths[123], parent + "/file-123.txt")
        XCTAssertEqual(next.paths.storedPathBytes, old.paths.storedPathBytes)
        XCTAssertEqual(Array(next.paths), Array(old.paths))
    }
}
