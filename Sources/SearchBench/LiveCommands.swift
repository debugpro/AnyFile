import Foundation
import Darwin
import SearchCore
import FileIndex

func liveCommand(_ args: Arguments) throws -> Bool {
    guard args.command == "serve" || args.flags.contains("--live") else { return false }
    guard ["serve", "search", "status"].contains(args.command) else { throw SearchError.invalidRequest("--live is only for search or status") }
    let directory = args.values["--db"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? PersistentIndexStore.defaultDirectory
    if args.command == "serve" {
        let store = PersistentIndexStore(directory: directory)
        let root = try args.values["--root"] ?? store.status().root
        let limit = try args.integer("--limit", 1_000_000, range: 1...20_000_000)
        let interval = try args.integer("--reconcile-seconds", 300, range: 5...86_400)
        fputs("Starting watcher and reconciling \(root)...\n", stderr)
        let resident = try ResidentIndex(store: store, root: root, limit: limit, strict: args.flags.contains("--strict"), reconcileSeconds: Double(interval))
        defer { resident.stop() }
        try serveResident(resident, directory: directory)
        return true
    }
    guard args.values["--root"] == nil else { throw SearchError.invalidRequest("--live uses the service's root; omit --root") }
    guard !args.flags.contains("--verify") else { throw SearchError.invalidRequest("Use status --verify without --live to check disk integrity") }
    var request = LiveRequest(operation: args.command)
    if args.command == "search" {
        guard let query = args.values["--query"] else { throw SearchError.invalidRequest("search requires --query TEXT") }
        request.query = query
        request.top = try args.integer("--top", 100, range: 0...10_000)
        request.kind = try args.values["--kind"].map { _ in UInt8(try args.integer("--kind", 0, range: 0...8)) }
        request.workers = try args.integer("--workers", ProcessInfo.processInfo.activeProcessorCount, range: 1...64)
        request.chunkSize = try args.integer("--chunk-size", 65_536, range: 64...1_048_576)
        request.strict = args.flags.contains("--strict")
    }
    let began = monotonicMilliseconds()
    let response = try callResident(request, directory: directory)
    let roundTrip = monotonicMilliseconds() - began
    if let error = response.error { throw SearchError.invalidRequest(error) }
    if args.flags.contains("--json") {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(response), as: UTF8.self))
    } else if let status = response.status {
        if let hits = response.hits, let metrics = response.metrics {
            for hit in hits { print("\(hit.rank)\t\(hit.path)") }
            print(String(format: "total=%d engine=%.3fms ipc=%.3fms generation=%llu coverage=%@ state=%@",
                response.total ?? 0, metrics.totalMs, roundTrip, status.manifest?.token.generation ?? 0,
                status.manifest?.coverage.isPartial == true ? "partial" : "no-reported-errors", status.state))
        } else {
            print("state=\(status.state) root=\(status.manifest?.root ?? "")")
            print("entries=\(status.manifest?.entryCount ?? 0) generation=\(status.manifest?.token.generation ?? 0) full_scans=\(status.fullScans) incremental_batches=\(status.incrementalBatches)")
            print(String(format: "last_inspected=%d update_ms=%.3f pending=%d", status.lastInspectedEntries, status.lastUpdateMs, status.pendingPaths))
        }
        if args.command == "status", let write = status.lastStorageWrite {
            print("storage_mode=\(write.mode) written_bytes=\(write.writtenBytes) changed_entries=\(write.changedEntries) active_files=\(write.activeFiles)")
        }
        if args.command == "status", let memory = status.memoryUpdate {
            print("memory_pages=\(memory.pages) reused_pages=\(memory.reusedPages) rebuilt_rows=\(memory.rebuiltRows) rebuilt_search_rows=\(memory.rebuiltSearchRows)")
        }
        if status.reclamation.deferred { fputs("note: file reclamation deferred while a disk reader is loading.\n", stderr) }
        if let error = status.reclamation.error { fputs("warning: file reclamation failed: \(error)\n", stderr) }
        if let error = status.lastError { fputs("warning: updates degraded; results are from the previous snapshot: \(error)\n", stderr) }
        if status.manifest?.coverage.isPartial == true { fputs("warning: index has partial coverage; use status --live --json for details.\n", stderr) }
    }
    return true
}
