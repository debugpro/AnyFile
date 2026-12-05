import Foundation
import SearchCore
import FileIndex

/// Keep --root searches as explicit ephemeral scans for CLI compatibility.
func persistentCommand(_ args: Arguments) throws -> Bool {
    let persistentSearch = args.command == "search" && args.values["--root"] == nil
    guard args.command == "index" || args.command == "compact" || args.command == "status" || persistentSearch else {
        if args.values["--db"] != nil { throw SearchError.invalidRequest("--db is for index, compact, status, or search without --root") }
        return false
    }
    let directory = args.values["--db"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? PersistentIndexStore.defaultDirectory
    let store = PersistentIndexStore(directory: directory)
    switch args.command {
    case "index":
        guard let root = args.values["--root"] else { throw SearchError.invalidRequest("index requires --root PATH") }
        let limit = try args.integer("--limit", 1_000_000, range: 1...20_000_000)
        fputs("Indexing \(root) into \(directory.path)...\n", stderr)
        let began = monotonicMilliseconds()
        let manifest = try store.rebuild(root: root, limit: limit, strict: args.flags.contains("--strict")) { count in
            fputs("Scanned \(count) entries...\n", stderr)
        }
        printManifest(manifest, directory: directory)
        print(String(format: "index_ms=%.1f", monotonicMilliseconds() - began))
        print("Snapshot saved. Run serve with the same --db for automatic updates.")
    case "compact":
        guard args.values["--root"] == nil else { throw SearchError.invalidRequest("compact reads saved data; omit --root") }
        let began = monotonicMilliseconds()
        let result = try store.compact()
        printManifest(result.manifest, directory: directory)
        print(String(format: "compact_ms=%.1f reclaimed_files=%d reclaimed_bytes=%lld deferred=%@", monotonicMilliseconds() - began,
            result.reclamation.removedFiles, result.reclamation.removedBytes, result.reclamation.deferred ? "true" : "false"))
        if let error = result.reclamation.error { fputs("warning: compaction committed but reclamation failed: \(error)\n", stderr) }
    case "status":
        if args.values["--root"] != nil { throw SearchError.invalidRequest("status reads --db; it does not scan --root") }
        let manifest = args.flags.contains("--verify") ? try store.load().manifest : try store.status()
        if args.flags.contains("--json") {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(manifest), as: UTF8.self))
        } else {
            printManifest(manifest, directory: directory)
            print("updates=not-queried (use status --live); integrity=\(args.flags.contains("--verify") ? "verified" : "not-checked (use --verify)")")
        }
    default:
        guard let literal = args.values["--query"] else { throw SearchError.invalidRequest("search requires --query TEXT (empty text matches all)") }
        let top = try args.integer("--top", 100, range: 0...10_000)
        let kind = try args.values["--kind"].map { _ in UInt8(try args.integer("--kind", 0, range: 0...8)) }
        let workers = try args.integer("--workers", ProcessInfo.processInfo.activeProcessorCount, range: 1...64)
        let chunk = try args.integer("--chunk-size", 65_536, range: 64...1_048_576)
        let began = monotonicMilliseconds(), index = try store.load()
        let loadMs = monotonicMilliseconds() - began
        if args.flags.contains("--strict") && index.manifest.coverage.isPartial {
            throw SearchError.invalidRequest("Stored index has partial coverage; rebuild with index --strict")
        }
        fputs("Loaded generation \(index.manifest.token.generation), \(index.search.count) entries, scanned \(ISO8601DateFormatter().string(from: index.manifest.completedAt)); source=disk-snapshot; service-status=not-queried\n", stderr)
        reportCoverage(index.manifest.coverage)
        let request = try SearchRequest(literal: literal, kind: kind, topK: top)
        let result = try CompactSearchEngine(configuration: .init(chunkSize: chunk, workers: workers)).search(request, snapshot: index.search)
        for hit in result.top { print("\(hit.rank)\t\(index.path(at: Int(hit.entryID - 1)))") }
        print(String(format: "total=%d engine=%.3fms load=%.3fms retained=%d bytes coverage=%@ generation=%llu",
            result.totalCount, result.metrics.totalMs, loadMs, result.metrics.retainedBytes,
            index.manifest.coverage.isPartial ? "partial" : "no-reported-errors", index.manifest.token.generation))
    }
    return true
}

private func printManifest(_ manifest: IndexManifest, directory: URL) {
    print("storage=\(directory.path)")
    print("root=\(manifest.root)")
    print("generation=\(manifest.token.generation) snapshot=\(manifest.token.identity.uuidString)")
    print("entries=\(manifest.entryCount) segment_bytes=\(manifest.segmentBytes) total_segment_bytes=\(manifest.totalSegmentBytes) storage_files=\(manifest.storageFiles.count) deltas=\(manifest.deltas?.count ?? 0)")
    print("scan_started=\(ISO8601DateFormatter().string(from: manifest.startedAt))")
    print("scan_completed=\(ISO8601DateFormatter().string(from: manifest.completedAt))")
    print("coverage=\(manifest.coverage.isPartial ? "partial" : "no-reported-errors") scan_errors=\(manifest.coverage.errors) limit_reached=\(manifest.coverage.reachedLimit)")
    reportCoverage(manifest.coverage)
}

private func reportCoverage(_ coverage: ScanCoverage) {
    if coverage.isPartial { fputs("warning: index coverage is partial; totals only include indexed entries.\n", stderr) }
    for sample in coverage.samples { fputs("  skipped \(sample.path): \(sample.message)\n", stderr) }
    if coverage.errors > coverage.samples.count { fputs("  ... \(coverage.errors - coverage.samples.count) more scan errors.\n", stderr) }
    if coverage.reachedLimit { fputs("  --limit reached; rebuild with a larger --limit or a narrower --root.\n", stderr) }
    for path in coverage.excludedPaths { fputs("  excluded index storage: \(path)\n", stderr) }
}
