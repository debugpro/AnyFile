import XCTest
import Darwin
import SearchCore
@testable import FileIndex

/// Opt-in, repeatable workload shared with the previous revision for A/B runs.
/// Payload bytes exclude SQLite/filesystem overhead; the optional native adapter
/// reports the kernel's per-process disk I/O counters, not SSD NAND writes.
final class DiskWriteWorkloadTests: XCTestCase {
    func testRepeatedSmallUpdates() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ANYFILE_DISK_WRITE_BENCHMARK"] == "1" else {
            throw XCTSkip("Set ANYFILE_DISK_WRITE_BENCHMARK=1 for disk-write comparison")
        }
        if let location = environment["ANYFILE_WRITE_RESTORE_DIRECTORY"] {
            let began = monotonicMilliseconds()
            let restored = try PersistentIndexStore(directory: URL(fileURLWithPath: location)).loadTree()
            let restoreMs = monotonicMilliseconds() - began, snapshot = try XCTUnwrap(restored.mappedSnapshot)
            let queryBegan = monotonicMilliseconds()
            let result = try snapshot.query(SearchRequest(literal: "file-000001", topK: 0))
            let queryMs = monotonicMilliseconds() - queryBegan
            XCTAssertEqual(result.totalCount, 1)
            XCTAssertEqual(snapshot.entry(atPath: "/fixture/file-000001.docx")?.metadata.size, 1100)
            var report: [String: Any] = ["entries": snapshot.count, "restoreMs": restoreMs, "firstQueryMs": queryMs,
                "scope": "Fresh XCTest process, mapped index recovery and first query; warm/uncontrolled OS cache, no GUI or FSEvents."]
            if let path = environment["ANYFILE_PROCESS_MEMORY_LIBRARY"], let library = dlopen(path, RTLD_NOW) {
                defer { dlclose(library) }
                typealias ReadMemory = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> Int32
                let function = try XCTUnwrap(dlsym(library, "em_process_memory"))
                let read = unsafeBitCast(function, to: ReadMemory.self)
                var values = [UInt64](repeating: 0, count: 4)
                XCTAssertEqual(read(getpid(), &values), 0)
                report["residentBytes"] = values[0]; report["footprintBytes"] = values[1]
                report["lifetimePeakFootprintBytes"] = values[2]
            }
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("FRESH_PROCESS_RECOVERY " + String(decoding: data, as: UTF8.self))
            return
        }
        let count = Int(environment["ANYFILE_WRITE_ENTRY_COUNT"] ?? "200000") ?? 0
        guard (60_000...2_000_000).contains(count) else { XCTFail("benchmark entry count must be 60000...2000000"); return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-write-workload-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let initial = try autoreleasepool {
            let (source, _) = try PagedSnapshotTests().fixture(count)
            let pages = try PagedFileIndexSnapshot.build(source), ids = try EntryIdentities(pages: pages, entries: source.entries)
            return try writer.commitMapped(pages: pages, identities: ids, root: source.root, coverage: source.coverage,
                token: writer.nextToken(), startedAt: Date(), recovery: nil)
        }
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        typealias ReadIO = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> Int32
        let library = environment["ANYFILE_PROCESS_IO_LIBRARY"].flatMap { dlopen($0, RTLD_NOW) }
        defer { if let library { dlclose(library) } }
        let readIO: ReadIO? = library.flatMap { dlsym($0, "em_process_io") }.map { unsafeBitCast($0, to: ReadIO.self) }
        func counters() -> [UInt64]? {
            guard let readIO else { return nil }
            var values = [UInt64](repeating: 0, count: 3)
            guard readIO(getpid(), &values) == 0 else { return nil }
            return values
        }
        let before = counters(), began = monotonicMilliseconds()
        var payloadBytes = 0, journalBytes = 0, fullRewrites = 0
        for step in 1...1100 {
            let old = try XCTUnwrap(tree.entries["/fixture/file-000001.docx"]), m = old.metadata
            let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: UInt64(step), modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
                mode: m.mode), observation: old.observation)
            tree.entries["/fixture/file-000001.docx"] = entry
            current = try writer.commitPaged(previous: current, replacement: tree,
                changes: [DeltaChange(relativePath: "file-000001.docx", entry: entry)], token: writer.nextToken())
            tree.entries = current.identities!.entryTable
            payloadBytes += writer.lastWrite!.writtenBytes
            journalBytes += writer.lastWrite!.journalBytes ?? 0
            if writer.lastWrite!.mode == "compaction" { fullRewrites += 1 }
            // Run the same background-maintenance decision synchronously in both
            // builds, so every rewrite is counted before the next update starts.
            if CompactionPolicy.shouldPrepare(current.manifest) {
                let prepared = try PreparedCompaction(current, directory: writer.canonical)
                let installation = try XCTUnwrap(writer.installCompactionState(prepared))
                let restored = try XCTUnwrap(installation.restored)
                current = try XCTUnwrap(restored.mappedSnapshot).repacked(preservingRowsOf: current)
                tree = restored.tree
                payloadBytes += writer.lastWrite!.writtenBytes; fullRewrites += 1
            }
        }
        let elapsed = monotonicMilliseconds() - began, after = counters()
        let restoreBegan = monotonicMilliseconds(), restored = try PersistentIndexStore(directory: directory).loadTree()
        let restoreMs = monotonicMilliseconds() - restoreBegan
        XCTAssertEqual(restored.tree.entries["/fixture/file-000001.docx"]?.metadata.size, 1100)
        XCTAssertEqual(restored.manifest.token, current.manifest.token)
        var report: [String: Any] = ["entries": count, "updates": 1100, "baseBytes": initial.manifest.segmentBytes,
            "indexPayloadWriteBytes": payloadBytes, "journalPayloadWriteBytes": journalBytes,
            "segmentWriteBytes": payloadBytes - journalBytes,
            "fullBaseRewrites": fullRewrites, "storageFiles": current.manifest.storageFiles.count,
            "elapsedMs": elapsed, "restoreMs": restoreMs]
        if let before, let after, before[2] == after[2] {
            report["kernelWrittenBytes"] = after[1] - before[1]
            report["kernelReadBytes"] = after[0] - before[0]
        }
        if environment["ANYFILE_PROCESS_MEMORY_LIBRARY"] != nil {
            let child = Process(), log = directory.appendingPathComponent("restore-benchmark.txt")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["-XCTest", "FileIndexTests.DiskWriteWorkloadTests/testRepeatedSmallUpdates",
                Bundle(for: DiskWriteWorkloadTests.self).bundleURL.path]
            var childEnvironment = environment
            childEnvironment["ANYFILE_WRITE_RESTORE_DIRECTORY"] = directory.path
            child.environment = childEnvironment; child.standardOutput = output; child.standardError = output
            let exited = DispatchSemaphore(value: 0)
            child.terminationHandler = { _ in exited.signal() }
            try child.run()
            guard exited.wait(timeout: .now() + 45) == .success else {
                kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("fresh recovery child timed out"); return
            }
            XCTAssertEqual(child.terminationStatus, 0)
            let line = try XCTUnwrap(String(contentsOf: log).components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("FRESH_PROCESS_RECOVERY ") }))
            report["freshProcessRecovery"] = try JSONSerialization.jsonObject(with: Data(line.dropFirst("FRESH_PROCESS_RECOVERY ".count).utf8))
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("DISK_WRITE_WORKLOAD " + String(decoding: data, as: UTF8.self))
    }
}
