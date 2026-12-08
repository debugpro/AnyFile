import XCTest
import Darwin
import CryptoKit
import SearchCore
@testable import FileIndex

/// Opt-in end-to-end result representation/latency measurement against an owned
/// saved synthetic index. No writer, watcher or GUI is started.
final class AdaptiveBrowseMemoryTests: XCTestCase {
    func testAdaptiveBrowseWorkload() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ANYFILE_ADAPTIVE_BENCHMARK"] == "1", let path = env["ANYFILE_ADAPTIVE_DB"] else {
            throw XCTSkip("Set ANYFILE_ADAPTIVE_BENCHMARK=1 and ANYFILE_ADAPTIVE_DB to an owned saved index")
        }
        typealias ReadMemory = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> Int32
        let library = env["ANYFILE_PROCESS_MEMORY_LIBRARY"].flatMap { dlopen($0, RTLD_NOW) }
        defer { if let library { dlclose(library) } }
        let readMemory: ReadMemory? = library.flatMap { dlsym($0, "em_process_memory") }.map { unsafeBitCast($0, to: ReadMemory.self) }
        let began = monotonicMilliseconds()
        func stage(_ name: String, _ values: [String: Any] = [:]) {
            var report = values; report["stage"] = name; report["pid"] = getpid()
            report["elapsedMs"] = monotonicMilliseconds() - began
            if let readMemory {
                var values = [UInt64](repeating: 0, count: 4)
                XCTAssertEqual(readMemory(getpid(), &values), 0)
                report["residentBytes"] = values[0]; report["footprintBytes"] = values[1]
                report["lifetimePeakFootprintBytes"] = values[2]
            }
            print("ADAPTIVE_BROWSE_STAGE " + String(decoding: try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
            fflush(stdout)
        }
        stage("begin", ["scope": "Saved synthetic index; end-to-end browse construction and random paging. No traversal, GUI or FSEvents. Caches uncontrolled."])
        let loaded = try PersistentIndexStore(directory: URL(fileURLWithPath: path)).loadTree()
        let snapshot = try XCTUnwrap(loaded.mappedSnapshot)
        stage("mappedReady", ["entries": snapshot.count])
        var pinned: BrowseResult?
        let cases: [(String, Bool)] = [("txt", false), ("file", false), ("file-1234", false),
            ("*file-1*.txt", false), ("*.txt", false), ("absent-7cda62", false), ("file", true)]
        for (query, ordered) in cases {
            try autoreleasepool {
                let start = monotonicMilliseconds()
                let result = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: .name,
                    ascending: true, selection: nil, cancellation: CancellationToken(), ordered: ordered)
                let buildMs = monotonicMilliseconds() - start
                stage("queryBuilt", ["query": query, "ordered": ordered, "matches": result.rows.count,
                    "buildMs": buildMs, "coordinateBytes": result.rows.coordinateBytes])
                var pagingMs: [Double] = []
                for offset in [0, max(0, result.rows.count / 2), max(0, result.rows.count - 512)] {
                    let start = monotonicMilliseconds(), hits = try result.hits(offset: offset, count: 512)
                    pagingMs.append(monotonicMilliseconds() - start)
                    XCTAssertEqual(hits.count, min(512, result.rows.count - offset))
                }
                var hash = SHA256(), buffer: [UInt64] = []
                buffer.reserveCapacity(4096)
                for row in result.rows {
                    buffer.append(row)
                    if buffer.count == 4096 {
                        buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }; buffer.removeAll(keepingCapacity: true)
                    }
                }
                buffer.withUnsafeBytes { hash.update(bufferPointer: $0) }
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                let refinedQuery = query == "file-1234" ? "file-12345" : query
                let refineStart = monotonicMilliseconds()
                let refined = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: refinedQuery,
                    sort: .name, ascending: true, selection: nil, cancellation: CancellationToken(), previous: result, ordered: ordered)
                stage("queryVerified", ["query": query, "ordered": ordered, "matches": result.rows.count,
                    "coordinateBytes": result.rows.coordinateBytes, "rowsSHA256": digest, "pagingMs": pagingMs,
                    "refineMs": monotonicMilliseconds() - refineStart, "refinedMatches": refined.rows.count])
                if pinned == nil { pinned = result }
                withExtendedLifetime((result, refined, pinned)) {}
            }
        }
        stage("verified", ["entries": snapshot.count])
        withExtendedLifetime((loaded, pinned)) {}
    }
}
