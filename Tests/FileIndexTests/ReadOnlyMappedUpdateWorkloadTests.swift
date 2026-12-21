import XCTest
import Foundation
import SearchCore
@testable import FileIndex

/// Explicit opt-in: load a real-sized index through reader APIs, then edit only
/// COW memory views. Synthetic mode creates only an owned temporary index;
/// existing-index mode never invokes a writer. Neither mode walks user files.
final class ReadOnlyMappedUpdateWorkloadTests: XCTestCase {
    func testReadOnlyLargeMappedUpdateWorkload() throws {
        let environment = ProcessInfo.processInfo.environment
        let temporary = environment["ANYFILE_SYNTHETIC_SCALE"] == "1"
            ? FileManager.default.temporaryDirectory.appendingPathComponent("af-scale-" + UUID().uuidString) : nil
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let loaded: RestoredIndex
        if let temporary {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let writer = try IndexWriter(directory: temporary.appendingPathComponent("index"))
            loaded = try writer.commitMapped(source: SyntheticSource(), root: temporary.appendingPathComponent("files").path,
                coverage: ScanCoverage(), startedAt: Date(), recovery: nil)
        } else if let location = environment["ANYFILE_READONLY_SCALE_DB"] {
            loaded = try PersistentIndexStore(directory: URL(fileURLWithPath: location)).loadTree()
        } else { throw XCTSkip("opt-in large mapped update workload") }
        let original = try XCTUnwrap(loaded.mappedSnapshot)
        guard original.count >= 2_000_000, original.manifest.segmentBytes >= 200_000_000 else {
            throw XCTSkip("requires an existing mapped index with 2M rows and a 200 MB logical base")
        }
        var current = original, table = loaded.tree.entries
        var fastLookups = 0, legacyLookups = 0, comparedRows = 0, updates = 0
        let began = Date()
        func apply(_ changes: [DeltaChange]) throws {
            let old = current, oldPages = Set(old.pages.map(ObjectIdentifier.init))
            var ids = try XCTUnwrap(old.identities).applying(changes, root: table.root, entries: table)
            let candidate = try old.applying(changes, root: table.root, entries: table)
            for page in candidate.pages where !oldPages.contains(ObjectIdentifier(page)) {
                fastLookups += page.entries.pathLookupRows
                // The former implementation resolved every output path again.
                // Verify the new coordinates against that independent full-path
                // reconstruction on the same real-sized, file-backed table.
                let legacy = try PageEntries(paths: page.paths, table: table)
                legacyLookups += legacy.pathLookupRows
                for row in page.paths.indices { XCTAssertEqual(page.entries.localNode(at: row), legacy.localNode(at: row)) }
                comparedRows += page.paths.count
            }
            let token = SnapshotToken(), previous = old.manifest
            ids.setToken(token); table = ids.entryTable
            let manifest = IndexManifest(formatVersion: previous.formatVersion, token: token, root: previous.root,
                startedAt: previous.startedAt, completedAt: Date(), entryCount: table.count, coverage: previous.coverage,
                segment: previous.segment, segmentBytes: previous.segmentBytes, normalization: previous.normalization,
                base: previous.base, deltas: previous.deltas)
            current = PagedFileIndexSnapshot(manifest: manifest, pages: candidate.pages, memoryUpdate: candidate.report, identities: ids)
            updates += 1
        }
        for sample in 0..<8 {
            let page = current.pages[(sample + 1) * current.pages.count / 9]
            let row = try XCTUnwrap(page.paths.indices.first { page.entries[$0].kind == 3 })
            let path = page.paths[row], oldID = try XCTUnwrap(current.identities?.identity(at: path))
            let suffix = ".af-memory-only-" + UUID().uuidString
            let added = path + suffix
            XCTAssertNil(table[added])
            let source = page.entries[row]
            let entry = TreeEntry(kind: 3, metadata: EntryMetadata(device: source.metadata.device,
                inode: UInt64.max - UInt64(sample), size: 1, modificationSeconds: 1,
                modificationNanoseconds: 0, mode: 0o100644), observation: nil)
            let relative = table.root == "/" ? String(added.dropFirst()) : String(added.dropFirst(table.root.count + 1))
            table[added] = entry
            try apply([DeltaChange(relativePath: relative, entry: entry)])
            XCTAssertEqual(current.count, original.count + 1)
            XCTAssertEqual(try current.query(SearchRequest(literal: suffix)).totalCount, 1)
            XCTAssertEqual(current.identities?.identity(at: path), oldID)
            table[added] = nil
            try apply([DeltaChange(relativePath: relative, entry: nil)])
            XCTAssertEqual(current.count, original.count)
            XCTAssertEqual(try current.query(SearchRequest(literal: suffix)).totalCount, 0)
            XCTAssertEqual(original.count, loaded.manifest.entryCount)
        }
        XCTAssertLessThanOrEqual(fastLookups, 8)
        XCTAssertGreaterThan(legacyLookups, 16_000)
        print("READ_ONLY_MAPPED_UPDATES rows=\(original.count) base_bytes=\(original.manifest.segmentBytes) updates=\(updates) fast_path_lookups=\(fastLookups) legacy_path_lookups=\(legacyLookups) compared_rows=\(comparedRows) elapsed_ms=\(Date().timeIntervalSince(began) * 1000)")
    }
    private struct SyntheticSource: StreamedMappedBaseSource {
        let count = 2_000_000
        let token = SnapshotToken(generation: 1)
        let stableSession = UUID()
        var nextStableID: UInt64 { UInt64(count + 1) }
        func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws {
            for start in stride(from: 0, to: count, by: 1024) {
                try autoreleasepool {
                    var builder = SnapshotBuilder(reserving: 1024)
                    for row in start..<min(count, start + 1024) {
                        try builder.append(name: String(format: "file-%08d-abcdefghijklmnopqrstuvwxyz-0123456789.txt", row), kind: 3)
                    }
                    try visit(builder.finish(token: token).columns)
                }
            }
        }
        func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
            for row in 0..<count {
                try visit(MappedBaseRecord(row: row, parent: .max,
                    metadata: EntryMetadata(device: 1, inode: UInt64(row + 1), size: 1,
                        modificationSeconds: 1, modificationNanoseconds: 0, mode: 0o100644),
                    observation: nil, stableID: UInt64(row + 1)))
            }
        }
    }

}
