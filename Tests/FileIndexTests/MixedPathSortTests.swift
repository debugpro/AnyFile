import XCTest
import SearchCore
@testable import FileIndex

final class MixedPathSortTests: XCTestCase {
    func testOverlayParentRanksMatchByteComparatorAcrossRootsAndLayouts() throws {
        for root in ["/fixture", "/"] {
            let prefix = root == "/" ? "" : root
            var original: [String] = []
            for directory in ["a", "z", "é"] {
                let parent = prefix + "/" + directory
                original.append(parent)
                for row in 0..<2500 { original.append(parent + "/file\(row).txt") }
            }
            original.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let coordinates = Dictionary(uniqueKeysWithValues: original.enumerated().map { (Data($0.element.utf8), $0.offset) })
            var names = SnapshotBuilder(), parents: [UInt32] = []
            for path in original {
                let parent = (path as NSString).deletingLastPathComponent
                parents.append(coordinates[Data(parent.utf8)].map(UInt32.init) ?? .max)
                try names.append(name: (path as NSString).lastPathComponent, kind: 3)
            }
            let base = try BasePathColumns(root: root, validated: ValidatedCanonicalPathColumns.validate(
                search: names.finish(), parents: ImmutableColumn(parents)))
            var all = original
            // Several new parents share the same odd insertion rank. Canonically
            // equivalent Unicode parents must nevertheless keep exact byte order.
            for directory in ["!before", "b-new", "b-newer", "b-new/child", "e\u{301}", "🙂after"] {
                all.append(prefix + "/" + directory)
                for name in ["FILE1.txt", "file01.txt", "file2.txt", "file10.txt", "\u{301}file.txt"] {
                    all.append(prefix + "/" + directory + "/" + name)
                }
            }
            all.append(prefix + "/root10.txt"); all.append(prefix + "/root2.txt")
            all.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let entry = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 1, size: 1,
                modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o100644))
            for width in [127, 4096, 20000] {
                var mixed: [FilePage] = [], plain: [FilePage] = []
                for start in stride(from: 0, to: all.count, by: width) {
                    let rows = Array(all[start..<min(all.count, start + width)])
                    var builder = SnapshotBuilder()
                    for path in rows { try builder.append(name: (path as NSString).lastPathComponent, kind: 3) }
                    let owned = FilePage(paths: rows, entries: rows.map { _ in entry }, search: builder.finish())
                    plain.append(owned)
                    if let first = coordinates[Data(rows[0].utf8)], rows.enumerated().allSatisfy({
                        coordinates[Data($0.element.utf8)] == first + $0.offset
                    }) {
                        mixed.append(try FilePage(base: base, rows: first..<first + rows.count, entries: owned.entries))
                    } else { mixed.append(owned) }
                }
                if width == 127 {
                    XCTAssertTrue(mixed.contains { $0.paths.usesBaseColumns })
                    XCTAssertTrue(mixed.contains { !$0.paths.usesBaseColumns })
                }
                let manifest = IndexManifest(formatVersion: 4, token: SnapshotToken(), root: root,
                    startedAt: Date(), completedAt: Date(), entryCount: all.count, coverage: ScanCoverage(),
                    segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
                func snapshot(_ pages: [FilePage]) -> PagedFileIndexSnapshot {
                    PagedFileIndexSnapshot(manifest: manifest, pages: pages,
                        memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                            rebuiltRows: all.count, rebuiltSearchRows: all.count))
                }
                let candidate = snapshot(mixed), reference = snapshot(plain)
                XCTAssertNil(candidate.canonicalBaseForPathSort)
                for query in ["", "*.txt", "*file1*", "no-such-name"] {
                    for ascending in [true, false] {
                        func result(_ value: PagedFileIndexSnapshot) throws -> BrowseResult {
                            try BrowseResult(snapshot: value, status: ResidentStatus(), query: query,
                                sort: .path, ascending: ascending, selection: nil, cancellation: CancellationToken())
                        }
                        XCTAssertEqual(try result(candidate).rows, try result(reference).rows,
                            "root \(root), width \(width), query \(query), ascending \(ascending)")
                    }
                }
                let cancellation = try CancellationToken(); cancellation.cancel()
                XCTAssertThrowsError(try BrowseResult(snapshot: candidate, status: ResidentStatus(), query: "",
                    sort: .path, ascending: true, selection: nil, cancellation: cancellation))
            }
        }
    }

    func testInsertionRanksDistinguishExactPathsGapsAndScope() throws {
        var names = SnapshotBuilder()
        for name in ["a", "z"] { try names.append(name: name, kind: 1) }
        let base = try BasePathColumns(root: "/fixture", validated: ValidatedCanonicalPathColumns.validate(
            search: names.finish(), parents: ImmutableColumn([UInt32.max, UInt32.max])))
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture"), 0)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/!"), 1)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/a"), 2)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/b"), 3)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/c"), 3)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/z"), 4)
        XCTAssertEqual(base.insertionRank(ofParent: "/fixture/🙂"), 5)
        XCTAssertFalse(base.containsParentPrefix("/fixture2"))
        XCTAssertFalse(base.containsParentPrefix("/elsewhere"))
        XCTAssertTrue(base.containsParentPrefix("/fixture/\u{301}"))
    }
}
