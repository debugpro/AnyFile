import XCTest
import Foundation
import SearchCore
import BenchmarkSupport

final class SearchCoreTests: XCTestCase {
    func check(_ snapshot: IndexSnapshot, query: String, kind: UInt8? = nil, top: Int = 100,
               chunk: Int = 64) throws {
        let request = try SearchRequest(literal: query, kind: kind, topK: top)
        let expected = ReferenceEngine.search(request, snapshot: snapshot)
        for kernel in [KernelMode.scalar, .simd] {
            for storage in [ResultStorage.adaptive, .array] {
                let engine = CompactSearchEngine(configuration: .init(kernel: kernel, storage: storage, chunkSize: chunk, workers: 4))
                let result = try engine.search(request, snapshot: snapshot)
                try ReferenceEngine.validate(result, against: expected)
                for id in 1...UInt64(snapshot.count + 1) {
                    XCTAssertEqual(result.contains(entryID: id), expected.ids.contains(id), "\(query), ID \(id)")
                }
                XCTAssertFalse(result.contains(entryID: 0))
            }
        }
    }
    func testUnicodeAndLiteralSemantics() throws {
        let snapshot = try Corpora.semantic().snapshot
        for query in ["", "readme", "READ", "bc", "文档", "项目", "café", "cafe\u{301}", "É", "👨‍👩‍👧‍👦", "*", "?", "[", "two words", "İ", "ß", "needle", "不存在", String(repeating: "x", count: 200)] {
            try check(snapshot, query: query)
        }
        try check(snapshot, query: "", kind: 4)
        try check(snapshot, query: "needle", kind: 4)
    }
    func testEmptyNamesAndCrossNameBoundaries() throws {
        var builder = SnapshotBuilder()
        try check(builder.finish(), query: "")
        try builder.append(name: "")
        try builder.append(name: "")
        try check(builder.finish(), query: "")
        try check(builder.finish(), query: "a")
        try builder.append(name: "ab")
        try builder.append(name: "cd")
        let result = try CompactSearchEngine().search(SearchRequest(literal: "bc"), snapshot: builder.finish())
        XCTAssertEqual(result.totalCount, 0)
    }
    func testSeededDensityAndChunkBoundaries() throws {
        for percent in [0, 1, 50, 99, 100] {
            let snapshot = try Corpora.synthetic(count: 1031, hitPercent: percent, seed: 7).snapshot
            for top in [0, 1, 100] { try check(snapshot, query: "needle", top: top, chunk: 65) }
            try check(snapshot, query: "needle", kind: 4, chunk: 64)
        }
    }
    func testPaginationAndCompactStorage() throws {
        let snapshot = try Corpora.synthetic(count: 4097, hitPercent: 100).snapshot
        let request = try SearchRequest(literal: "needle", topK: 100)
        let compact = try CompactSearchEngine(configuration: .init(chunkSize: 65)).search(request, snapshot: snapshot)
        let array = try CompactSearchEngine(configuration: .init(storage: .array, chunkSize: 65)).search(request, snapshot: snapshot)
        XCTAssertLessThan(compact.metrics.retainedBytes, array.metrics.retainedBytes)
        for size in [1, 63, 64, 65, 997, 65536] {
            let cursor = compact.makeCursor()
            var ids: [UInt64] = []
            while true { let page = cursor.next(limit: size); if page.isEmpty { break }; ids += page }
            XCTAssertEqual(ids, Array(1...UInt64(snapshot.count)))
            XCTAssertTrue(cursor.next().isEmpty)
        }
        XCTAssertEqual(compact.top, array.top)
    }
    func testSnapshotAndCancellation() throws {
        var builder = SnapshotBuilder()
        try builder.append(name: "first")
        let old = builder.finish()
        try builder.append(name: "second")
        XCTAssertEqual(old.count, 1)
        XCTAssertEqual(builder.finish().count, 2)
        let request = try SearchRequest(literal: "")
        let result = try CompactSearchEngine().search(request, snapshot: old)
        XCTAssertEqual(result.snapshotToken, old.token)
        let cancel = try CancellationToken(); cancel.cancel()
        XCTAssertThrowsError(try CompactSearchEngine().search(request, snapshot: old, cancellation: cancel))
        XCTAssertThrowsError(try SearchRequest(literal: "x", topK: -1))
        XCTAssertThrowsError(try builder.append(name: "a\0b"))
    }
    func testAllMatchIntervalsAndCountOnlyQueriesKeepExactCursorAndTopOrder() throws {
        for count in [0, 1, 63, 64, 65, 4095, 4096, 4097] {
            var builder = SnapshotBuilder()
            for row in 0..<count { try builder.append(name: "aaa-\(row).txt", kind: row % 2 == 0 ? 3 : 4) }
            let snapshot = builder.finish()
            for top in [0, 1, 100] { try check(snapshot, query: "", top: top, chunk: 65) }
            try check(snapshot, query: "", kind: 4, top: 0, chunk: 64)
            try check(snapshot, query: "aa", top: 0, chunk: 65)
        }
    }
    func testSIMDLanesAndRepeatedPrefixes() throws {
        var builder = SnapshotBuilder()
        var state: UInt64 = 123
        let alphabet = Array("aaabbbxyz-_".utf8)
        for _ in 0..<257 {
            state = state &* 6364136223846793005 &+ 1
            let length = Int(state % 180)
            var bytes: [UInt8] = []
            for _ in 0..<length {
                state = state &* 6364136223846793005 &+ 1
                bytes.append(alphabet[Int((state >> 32) % UInt64(alphabet.count))])
            }
            try builder.append(name: String(decoding: bytes, as: UTF8.self))
        }
        let snapshot = builder.finish()
        for query in ["a", "aa", "aaa", "aba", "aab", "-", "x_y", "zzz"] {
            try check(snapshot, query: query, chunk: 65)
        }
        for length in [15, 16, 17, 31, 32, 33, 63, 64, 65] {
            let name = snapshot.name(at: length)
            try check(snapshot, query: String(name.prefix(length)), top: 10000, chunk: 64)
        }
    }
    func testDirectoryCorpusPreservesPathsWithoutFollowingSymlinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("fixture".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data().write(to: root.appendingPathComponent("nested/文档.txt"))
        try fm.linkItem(at: root.appendingPathComponent("a.txt"), to: root.appendingPathComponent("alias.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: root.path)
        let corpus = try Corpora.directory(root.path)
        XCTAssertEqual(corpus.snapshot.count, 5)
        XCTAssertTrue(corpus.paths!.allSatisfy { $0.hasPrefix(corpus.label + "/") }, "root=\(corpus.label), paths=\(corpus.paths!)")
        XCTAssertEqual(Set(corpus.paths!.map { String($0.dropFirst(corpus.label.count + 1)) }),
                       Set(["a.txt", "alias.txt", "loop", "nested", "nested/文档.txt"]))
        try check(corpus.snapshot, query: ".txt")
        XCTAssertThrowsError(try Corpora.directory(root.path, limit: 2))
    }
}
