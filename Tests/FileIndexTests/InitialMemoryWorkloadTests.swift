import XCTest
import Darwin
import CryptoKit
import SearchCore
@testable import FileIndex

/// Opt-in: the initial production publication path, without filesystem I/O.
/// Use a fresh process and the SDK adapter for per-stage RSS/footprint plus the
/// kernel lifetime footprint peak. The fixture is not whole-disk acceptance.
final class InitialMemoryWorkloadTests: XCTestCase {
    func testInitialPublicationAndAllResults() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ANYFILE_INITIAL_MEMORY_BENCHMARK"] == "1" else {
            throw XCTSkip("Set ANYFILE_INITIAL_MEMORY_BENCHMARK=1 for initial memory measurement")
        }
        let count = Int(environment["ANYFILE_INITIAL_ENTRY_COUNT"] ?? "1000000") ?? 0
        guard (1000...3_000_000).contains(count) else { XCTFail("entry count must be 1000...3000000"); return }
        let directory = URL(fileURLWithPath: environment["ANYFILE_INITIAL_DB"] ??
            "/private/tmp/anyfile-initial-memory-" + UUID().uuidString)
        guard !FileManager.default.fileExists(atPath: directory.path) else { XCTFail("benchmark index must be a fresh directory"); return }
        defer {
            if environment["ANYFILE_INITIAL_KEEP_INDEX"] != "1" { try? FileManager.default.removeItem(at: directory) }
        }
        let writer = try IndexWriter(directory: directory), began = monotonicMilliseconds()
        typealias ReadMemory = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> Int32
        let library = environment["ANYFILE_PROCESS_MEMORY_LIBRARY"].flatMap { dlopen($0, RTLD_NOW) }
        defer { if let library { dlclose(library) } }
        let readMemory: ReadMemory? = library.flatMap { dlsym($0, "em_process_memory") }
            .map { unsafeBitCast($0, to: ReadMemory.self) }
        func stage(_ name: String, _ fields: [String: Any] = [:]) {
            var report = fields
            report["stage"] = name; report["pid"] = getpid(); report["elapsedMs"] = monotonicMilliseconds() - began
            if environment["ANYFILE_INITIAL_HEAP_DIAGNOSTICS"] == "1" {
                var stats = malloc_statistics_t()
                malloc_zone_statistics(nil, &stats)
                report["mallocInUseBytes"] = UInt64(stats.size_in_use)
                report["mallocAllocatedBytes"] = UInt64(stats.size_allocated)
            }
            if let readMemory {
                var values = [UInt64](repeating: 0, count: 4)
                XCTAssertEqual(readMemory(getpid(), &values), 0)
                report["residentBytes"] = values[0]; report["footprintBytes"] = values[1]
                report["lifetimePeakFootprintBytes"] = values[2]
            }
            let data = try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("INITIAL_MEMORY_STAGE " + String(decoding: data, as: UTF8.self)); fflush(stdout)
        }
        stage("begin", ["entries": count, "scope": "Synthetic initial publication and full results; no filesystem traversal, GUI or FSEvents. OS caches uncontrolled."])
        let restored = try autoreleasepool {
            var builder = SnapshotBuilder(), metadata: [EntryMetadata] = [], parents: [UInt32] = []
            var observations: [ScanObservation] = []
            var directoryRow: UInt32 = .max
            // Match the production scanner's bounded append-pool lifetime.
            for first in stride(from: 0, to: count, by: 128) {
                try autoreleasepool {
                    for row in first..<min(count, first + 128) {
                        let isDirectory = row % 1000 == 0
                        let name = isDirectory ? "folder-\(row)" : row % 7 == 0 ? "项目-İ-\(row).txt" : "file-\(row)-Report.txt"
                        try builder.append(name: name, kind: isDirectory ? 1 : 3)
                        let mode: UInt32 = isDirectory ? 0o040755 : 0o100644
                        let m = EntryMetadata(device: 1, inode: UInt64(row + 1), size: UInt64(row),
                            modificationSeconds: 1_700_000_000, modificationNanoseconds: UInt32(row % 1_000_000_000), mode: mode)
                        metadata.append(m); parents.append(isDirectory ? .max : directoryRow)
                        observations.append(ScanObservation(EntryObservation(object: ObjectObservation(device: m.device, inode: m.inode,
                            birthSeconds: 1_600_000_000, birthNanoseconds: Int64(row), generation: UInt32(row), type: mode & 0o170000), links: 1)))
                        if isDirectory { directoryRow = UInt32(row) }
                    }
                }
            }
            let token = SnapshotToken(identity: UUID(uuidString: "11821695-44B1-4518-AD73-299577E49152")!, generation: 1)
            let scan = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
                search: builder.finish(token: token), parents: parents, metadata: metadata, compactObservations: observations)
            stage("scanColumns", ["observationColumnBytes": count * MemoryLayout<ScanObservation>.stride])
            let source = try CanonicalMappedBaseSource(initial: scan,
                session: UUID(uuidString: "04D49009-0AE3-4D60-9C6E-0D0AE0A90F7F")!)
            stage("canonicalOrder")
            // Synthetic binding is only for offline writer/replay benchmarks.
            // This fixture cannot be used to resume a real filesystem watcher.
            let binding = RootBinding(root: scan.root, device: 1,
                volumeUUID: "11821695-44B1-4518-AD73-299577E49152", journalUUID: "04D49009-0AE3-4D60-9C6E-0D0AE0A90F7F",
                mount: "/", relativeRoot: "fixture", object: ObjectObservation(device: 1, inode: UInt64.max,
                    birthSeconds: 1, birthNanoseconds: 0, generation: 0, type: 0o040000))
            let position = RecoveryPosition(binding: binding, eventID: 100, lastFullScan: Date())
            let durable = try writer.commitMapped(source: source, root: scan.root, coverage: scan.coverage,
                startedAt: scan.startedAt, recovery: position.state(token: token,
                    session: source.stableSession, nextID: source.nextStableID))
            stage("published", ["baseBytes": durable.manifest.segmentBytes])
            withExtendedLifetime((scan, source)) {}
            return durable
        }
        stage("sourceReleased")
        if environment["ANYFILE_INITIAL_HEAP_DIAGNOSTICS"] == "1" {
            if environment["ANYFILE_INITIAL_VMMAP_PAUSE"] == "1" { Thread.sleep(forTimeInterval: 3) }
            let reliefBegan = monotonicMilliseconds()
            let enabled = environment["ANYFILE_INITIAL_SKIP_RELIEF"] != "1"
            let released = enabled ? malloc_zone_pressure_relief(nil, 0) : 0
            stage("allocatorRelieved", ["allocatorReportedReleasedBytes": released,
                "reliefEnabled": enabled, "reliefMs": monotonicMilliseconds() - reliefBegan])
            if environment["ANYFILE_INITIAL_VMMAP_PAUSE"] == "1" { Thread.sleep(forTimeInterval: 3) }
        }
        let snapshot = try XCTUnwrap(restored.mappedSnapshot)
        let all = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: .name,
            ascending: true, selection: nil, cancellation: CancellationToken(), ordered: false)
        XCTAssertEqual(all.rows.count, count)
        stage("indexResults")
        let sorted = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: .name,
            ascending: true, selection: nil, cancellation: CancellationToken())
        XCTAssertEqual(sorted.rows.count, count)
        stage("nameSortedResults")
        let input = try FileHandle(forReadingFrom: directory.appendingPathComponent(restored.manifest.segment))
        defer { try? input.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
            hash.update(data: chunk)
            return true
        }) {}
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        stage("verified", ["entries": count, "baseSHA256": digest])
        withExtendedLifetime((restored, all, sorted)) {}
    }
}
