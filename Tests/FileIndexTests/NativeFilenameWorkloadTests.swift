import XCTest
import CryptoKit
import SearchCore
@testable import FileIndex

/// Opt-in saved-index workload. ICU is only the independent result oracle;
/// its allocations and traversal are outside the query timing windows.
final class NativeFilenameWorkloadTests: XCTestCase {
    func testPlansAndIncrementalNarrowingAgainstIndependentRegex() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ANYFILE_FILENAME_BENCHMARK"] == "1", let path = env["ANYFILE_ADAPTIVE_DB"] else {
            throw XCTSkip("Set ANYFILE_FILENAME_BENCHMARK=1 on an owned saved index")
        }
        let loaded = try PersistentIndexStore(directory: URL(fileURLWithPath: path)).loadTree()
        let snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        func stage(_ name: String, _ values: [String: Any]) {
            var values = values; values["stage"] = name; values["pid"] = getpid()
            print("FILENAME_WORKLOAD_STAGE " + String(decoding: try! JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), as: UTF8.self))
            fflush(stdout)
        }
        func digest(_ rows: some Sequence<UInt64>) -> String {
            var hash = SHA256(), buffer: [UInt64] = []; buffer.reserveCapacity(4096)
            for row in rows {
                buffer.append(row)
                if buffer.count == 4096 {
                    buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }; buffer.removeAll(keepingCapacity: true)
                }
            }
            buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        func result(_ query: String, previous: BrowseResult? = nil) throws -> BrowseResult {
            try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                ascending: true, selection: nil, cancellation: CancellationToken(), previous: previous, ordered: false)
        }
        var expected: [String: (Int, String)] = [:]
        func verify(_ query: String, _ value: BrowseResult) throws {
            let actual = (value.rows.count, digest(value.rows))
            if let prior = expected[query] {
                XCTAssertEqual(actual.0, prior.0); XCTAssertEqual(actual.1, prior.1); return
            }
            // Matrix syntax deliberately has no escapes. Escape/Unicode-scalar
            // cases are exhaustively checked by NativeFilenameSearchTests.
            XCTAssertFalse(query.contains("\\"))
            let normalized = normalizedSearchKey(query)
            var regex = NSRegularExpression.escapedPattern(for: normalized)
                .replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".")
            if normalized.contains("*") || normalized.contains("?") { regex = "\\A(?:" + regex + ")\\z" }
            let oracle = try NSRegularExpression(pattern: regex, options: [.dotMatchesLineSeparators])
            var hash = SHA256(), buffer: [UInt64] = [], count = 0
            buffer.reserveCapacity(4096)
            for (pageIndex, page) in snapshot.pages.enumerated() {
                autoreleasepool {
                    for row in 0..<page.search.count {
                        let key = page.search.key(at: row)
                        if oracle.rangeOfFirstMatch(in: key, range: NSRange(key.startIndex..., in: key)).location != NSNotFound {
                            buffer.append(UInt64(pageIndex) << 32 | UInt64(row)); count += 1
                            if buffer.count == 4096 {
                                buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }; buffer.removeAll(keepingCapacity: true)
                            }
                        }
                    }
                }
            }
            buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }
            let wanted = hash.finalize().map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(actual.0, count, query); XCTAssertEqual(actual.1, wanted, query)
            expected[query] = (count, wanted)
        }
        stage("ready", ["entries": snapshot.count, "scope": "Owned saved index, complete regex oracle outside timing; not GUI, traversal, FSEvents or percentile acceptance"])
        for query in ["*", "*.txt", "file-*", "*file-*", "file-1*.txt", "*file-1*.txt", "file-1*???.txt",
                      "?*.txt", "*?.txt", "*a*a*a*", "*not-present*", "f", "t", "txt", "aaaaabaaaa"] {
            try autoreleasepool {
                let began = monotonicMilliseconds(), value = try result(query)
                let elapsed = monotonicMilliseconds() - began
                stage("queryBuilt", ["query": query, "buildMs": elapsed, "matches": value.rows.count,
                                     "coordinateBytes": value.rows.coordinateBytes])
                try verify(query, value)
                stage("queryVerified", ["query": query, "matches": value.rows.count, "rowsSHA256": expected[query]!.1])
            }
        }
        for (before, after) in [("file", "file-1"), ("file-1", "file-12"), ("file-12", "file-123"),
                                ("file-123", "file-1234"), ("file-1234", "file-12345")] {
            try autoreleasepool {
                let previous = try result(before)
                let began = monotonicMilliseconds(), narrowed = try result(after, previous: previous)
                let narrowMs = monotonicMilliseconds() - began
                let freshAt = monotonicMilliseconds(), fresh = try result(after)
                let freshMs = monotonicMilliseconds() - freshAt
                XCTAssertEqual(narrowed.rows.count, fresh.rows.count)
                XCTAssertEqual(digest(narrowed.rows), digest(fresh.rows))
                try verify(after, fresh)
                stage("narrowingVerified", ["before": before, "query": after, "previousMatches": previous.rows.count,
                    "matches": narrowed.rows.count, "narrowMs": narrowMs, "freshMs": freshMs,
                    "reuse": String(describing: narrowed.reuse), "rowsSHA256": expected[after]!.1])
            }
        }
        stage("verified", ["entries": snapshot.count])
    }
}
