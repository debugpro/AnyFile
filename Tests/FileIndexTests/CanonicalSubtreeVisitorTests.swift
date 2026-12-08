import XCTest
import SearchCore
@testable import FileIndex

final class CanonicalSubtreeVisitorTests: XCTestCase {
    private func snapshot(_ paths: [String], pageSize: Int) throws -> PagedFileIndexSnapshot {
        var pages: [FilePage] = []
        for start in stride(from: 0, to: paths.count, by: pageSize) {
            let slice = Array(paths[start..<min(paths.count, start + pageSize)])
            var builder = SnapshotBuilder(), records: [TreeEntry] = []
            for (row, path) in slice.enumerated() {
                let bytes = path.utf8, slash = bytes.lastIndex(of: 47)!
                try builder.append(name: String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self), kind: 1)
                records.append(TreeEntry(kind: 1, metadata: EntryMetadata(device: 1,
                    inode: UInt64(start + row + 1), size: UInt64(start + row),
                    modificationSeconds: -1, modificationNanoseconds: 1, mode: 0o040755)))
            }
            pages.append(FilePage(paths: slice, entries: records, search: builder.finish()))
        }
        let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: "/fixture",
            startedAt: Date(), completedAt: Date(), entryCount: paths.count, coverage: ScanCoverage(),
            segment: "fixture.emseg", segmentBytes: 1, normalization: "NFC-lowercase-NFC-v1")
        return PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: 0,
                rebuiltRows: paths.count, rebuiltSearchRows: paths.count))
    }

    // Independent original full-page/path reference, with unchanged predicates.
    private func reference(_ snapshot: PagedFileIndexSnapshot, path: String) -> [(String, TreeEntry)] {
        var result: [(String, TreeEntry)] = []
        if let entry = snapshot.entry(atPath: path) { result.append((path, entry)) }
        let prefix = path + "/", upper = path + "0"
        for page in snapshot.pages {
            guard let first = page.paths.first, let last = page.paths.last,
                !recoveryPathPrecedes(last, prefix), recoveryPathPrecedes(first, upper) else { continue }
            for row in page.paths.indices {
                let current = page.paths[row]
                if current.utf8.starts(with: prefix.utf8) { result.append((current, page.entries[row])) }
            }
        }
        return result
    }

    func testAllRowsAndMetadataMatchOriginalAcrossInterleavedSiblingsAndPageEdges() throws {
        var paths = ["/fixture/a", "/fixture/a.b", "/fixture/a.b/leaf", "/fixture/a/leaf",
            "/fixture/a/\u{301}leaf", "/fixture/a0", "/fixture/é", "/fixture/é/\u{301}leaf",
            "/fixture/报告😀", "/fixture/报告😀/file", "/fixture/K", "/fixture/K/leaf"]
        for directory in 0..<31 {
            let root = String(format: "/fixture/dir-%04d", directory)
            paths.append(root)
            for row in 0..<103 { paths.append(root + String(format: "/file-%04d.txt", row)) }
        }
        paths.sort(by: recoveryPathPrecedes)
        for pageSize in [1, 37, 4096] {
            let snapshot = try snapshot(paths, pageSize: pageSize)
            for path in ["", "/", "/fixture", "/fixture/a", "/fixture/a.b", "/fixture/a0",
                "/fixture/missing", "/fixture/dir-0000", "/fixture/dir-0015", "/fixture/dir-0030",
                "/fixture/dir-0015/file-0000.txt", "/fixture/é", "/fixture/e\u{301}",
                "/fixture/报告😀", "/fixture/K", "/fixture/K"] {
                let expected = reference(snapshot, path: path)
                var actual: [(String, TreeEntry)] = []
                CanonicalSubtreeVisitor.forEach(in: snapshot, at: path) { actual.append(($0, $1)) }
                XCTAssertEqual(actual.map(\.0), expected.map(\.0), path)
                XCTAssertEqual(actual.map(\.1), expected.map(\.1), path)
            }
        }
        let empty = try snapshot([], pageSize: 37)
        var count = 0
        CanonicalSubtreeVisitor.forEach(in: empty, at: "/fixture") { _, _ in count += 1 }
        XCTAssertEqual(count, 0)
    }
}
