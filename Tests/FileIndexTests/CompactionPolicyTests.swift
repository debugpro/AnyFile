import XCTest
import SearchCore
@testable import FileIndex

final class CompactionPolicyTests: XCTestCase {
    private func manifest(baseBytes: Int, changes: Int, deltaBytes: Int) -> IndexManifest {
        let token = SnapshotToken()
        return IndexManifest(formatVersion: 2, token: token, root: "/", startedAt: Date(), completedAt: Date(),
            entryCount: 2_500_000, coverage: ScanCoverage(), segment: "base", segmentBytes: baseBytes,
            normalization: "test", deltas: (0..<changes).map { _ in
                DeltaReference(file: "delta", bytes: deltaBytes, parent: token, token: token, changeCount: 1, entryCount: 2_500_000)
            })
    }
    func testLargeBaseTinyChangesWaitButReplayAndBytePressureRemainBounded() {
        let base = 200 * 1024 * 1024
        for count in [8, 16, 32, 64, 127] {
            let small = manifest(baseBytes: base, changes: count, deltaBytes: 512)
            XCTAssertFalse(CompactionPolicy.shouldPrepare(small))
            XCTAssertFalse(CompactionPolicy.requiresCompaction(small, adding: 512))
        }
        XCTAssertTrue(CompactionPolicy.shouldPrepare(manifest(baseBytes: base, changes: 128, deltaBytes: 512)))
        XCTAssertTrue(CompactionPolicy.requiresCompaction(manifest(baseBytes: base, changes: 256, deltaBytes: 512), adding: 512))
        XCTAssertTrue(CompactionPolicy.shouldPrepare(manifest(baseBytes: base, changes: 8, deltaBytes: base / 64)))
        XCTAssertTrue(CompactionPolicy.requiresCompaction(manifest(baseBytes: base, changes: 8, deltaBytes: base / 32), adding: 1))
        XCTAssertTrue(CompactionPolicy.shouldPrepare(manifest(baseBytes: 512, changes: 8, deltaBytes: 512)))
        XCTAssertTrue(CompactionPolicy.requiresCompaction(manifest(baseBytes: 512, changes: 32, deltaBytes: 512), adding: 512))
    }
    func testLargeTailTriggersBeforeEightBatchesWithoutRewritingEverySmallEdit() {
        let base = 320 * 1024 * 1024, threshold = base / 8
        XCTAssertFalse(CompactionPolicy.shouldPrepare(manifest(baseBytes: base, changes: 0, deltaBytes: threshold)))
        XCTAssertFalse(CompactionPolicy.shouldPrepare(manifest(baseBytes: base, changes: 1, deltaBytes: threshold - 1)))
        for count in [1, 2, 4] {
            let large = manifest(baseBytes: base, changes: count, deltaBytes: threshold / count)
            XCTAssertTrue(CompactionPolicy.shouldPrepare(large))
            XCTAssertFalse(CompactionPolicy.requiresCompaction(large, adding: 512),
                "background maintenance must begin before the writer's hard limit")
        }
        // One or a few small edits keep the existing batching behavior even
        // when their byte ratio exceeds one eighth of a tiny base.
        for count in 1..<8 {
            XCTAssertFalse(CompactionPolicy.shouldPrepare(manifest(baseBytes: 512, changes: count, deltaBytes: 512)))
        }
        let floor = 4 * 1024 * 1024
        XCTAssertFalse(CompactionPolicy.shouldPrepare(manifest(baseBytes: 24 * 1024 * 1024, changes: 1, deltaBytes: floor - 1)))
        XCTAssertTrue(CompactionPolicy.shouldPrepare(manifest(baseBytes: 24 * 1024 * 1024, changes: 1, deltaBytes: floor)))
    }
    func testPackedMappedBaseUsesReplayBudgetRatherThanTinyFileCount() {
        var mapped = manifest(baseBytes: 240 * 1024 * 1024, changes: 128, deltaBytes: 512)
        func withDeltas(_ deltas: [DeltaReference]) -> IndexManifest {
            IndexManifest(formatVersion: 5, token: mapped.token, root: mapped.root,
                startedAt: mapped.startedAt, completedAt: mapped.completedAt, entryCount: mapped.entryCount,
                coverage: mapped.coverage, segment: mapped.segment, segmentBytes: mapped.segmentBytes,
                normalization: mapped.normalization, deltas: deltas)
        }
        mapped = withDeltas(mapped.deltas!)
        XCTAssertFalse(CompactionPolicy.shouldPrepare(mapped))
        XCTAssertFalse(CompactionPolicy.requiresCompaction(mapped, adding: 512))
        var packed = mapped.deltas![0]; packed.transactions = 4096
        let ready = withDeltas([packed])
        XCTAssertFalse(CompactionPolicy.shouldPrepare(ready), "tiny transactions must not repeatedly rewrite the base")
        XCTAssertFalse(CompactionPolicy.requiresCompaction(ready, adding: 512))
        packed.transactions = 7168
        XCTAssertTrue(CompactionPolicy.shouldPrepare(withDeltas([packed])), "background compaction must prepare before hitting the hard 8192 transaction wall")
        packed.transactions = 8192
        XCTAssertTrue(CompactionPolicy.requiresCompaction(withDeltas([packed]), adding: 512))
    }
    func testSingleDurableLargeDeltaCanRebaseAndResumeWithoutLosingOldReaders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory), store = PersistentIndexStore(directory: directory)
        var builder = SnapshotBuilder(), metadata: [EntryMetadata] = []
        let count = 60_000, prefix = String(repeating: "x", count: 200)
        for i in 0..<count {
            try builder.append(name: prefix + String(format: "-%06d.txt", i), kind: 3)
            metadata.append(EntryMetadata(device: 1, inode: UInt64(i + 1), size: 10,
                modificationSeconds: 1, modificationNanoseconds: 0, mode: 0o100644))
        }
        let token = try writer.nextToken(), date = Date()
        let scanned = ScannedIndex(root: "/fixture", startedAt: date, completedAt: date, coverage: ScanCoverage(),
            search: builder.finish(token: token), parents: [UInt32](repeating: .max, count: count), metadata: metadata)
        let source = IncrementalTree(scanned, storage: writer.storage)
        let pages = try PagedFileIndexSnapshot.build(source)
        let ids = try EntryIdentities(pages: pages, entries: source.entries)
        let initial = try writer.commitMapped(pages: pages, identities: ids, root: source.root,
            coverage: source.coverage, token: token, startedAt: date, recovery: nil)
        let held = try XCTUnwrap(initial.mappedSnapshot)
        var tree = initial.tree, changes: [DeltaChange] = []
        for row in 0..<18_000 {
            let path = held.path(at: row), old = try XCTUnwrap(tree.entries[path]), m = old.metadata
            let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: 99, modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
                mode: m.mode), observation: old.observation)
            tree.entries[path] = entry
            changes.append(DeltaChange(relativePath: String(path.dropFirst(source.root.count + 1)), entry: entry))
        }
        let changed = try writer.commitPaged(previous: held, replacement: tree, changes: changes, token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.mode, "delta")
        XCTAssertEqual(changed.manifest.deltas?.count, 1)
        XCTAssertTrue(CompactionPolicy.shouldPrepare(changed.manifest))
        let replayed = try XCTUnwrap(store.loadTree().mappedSnapshot)
        let prepared = try PreparedCompaction(changed, directory: writer.canonical)
        let installed = try XCTUnwrap(writer.installCompactionState(prepared))
        let compacted = try XCTUnwrap(installed.restored?.mappedSnapshot)
        XCTAssertEqual(compacted.manifest.token, changed.manifest.token)
        XCTAssertEqual(compacted.manifest.deltas?.count ?? 0, 0)
        XCTAssertFalse(CompactionPolicy.shouldPrepare(compacted.manifest))
        for row in 0..<count {
            XCTAssertEqual(replayed.path(at: row), held.path(at: row))
            XCTAssertEqual(compacted.path(at: row), held.path(at: row))
            XCTAssertEqual(compacted.identity(at: row), held.identity(at: row))
            XCTAssertEqual(compacted.metadata(at: row), replayed.metadata(at: row))
            XCTAssertEqual(compacted.metadata(at: row).size, row < 18_000 ? 99 : 10)
            XCTAssertEqual(held.metadata(at: row).size, 10)
        }
        var next = try XCTUnwrap(installed.restored).tree
        let path = compacted.path(at: count - 1), old = try XCTUnwrap(next.entries[path]), m = old.metadata
        let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
            size: 123, modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
            mode: m.mode), observation: old.observation)
        next.entries[path] = entry
        let final = try writer.commitPaged(previous: compacted, replacement: next,
            changes: [DeltaChange(relativePath: String(path.dropFirst(source.root.count + 1)), entry: entry)], token: writer.nextToken())
        XCTAssertEqual(writer.lastWrite?.mode, "delta")
        XCTAssertFalse(CompactionPolicy.shouldPrepare(final.manifest))
        let reopened = try XCTUnwrap(store.loadTree().mappedSnapshot)
        XCTAssertEqual(reopened.manifest.token, final.manifest.token)
        XCTAssertEqual(reopened.metadata(at: count - 1).size, 123)
        XCTAssertEqual(reopened.identity(at: count - 1), held.identity(at: count - 1))
    }
    func testLargeBaseRetainsTinyDeltasBeyondOldLimitAndReplaysAllOfThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (source, pages) = try PagedSnapshotTests().fixture(60_000)
        let initial = try writer.commit(source.pack(token: writer.nextToken(), startedAt: Date()))
        XCTAssertGreaterThan(initial.manifest.segmentBytes, 4 * 1024 * 1024)
        var current = PagedFileIndexSnapshot(manifest: initial.manifest, pages: pages.pages,
            memoryUpdate: pages.memoryUpdate, identities: pages.identities)
        var tree = source
        let path = "/fixture/file-000001.docx", original = try XCTUnwrap(tree.entries[path])
        for update in 1...40 {
            let m = original.metadata
            let entry = TreeEntry(kind: original.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                size: UInt64(update), modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds, mode: m.mode))
            tree.entries[path] = entry
            current = try writer.commitPaged(previous: current, replacement: tree,
                changes: [DeltaChange(relativePath: "file-000001.docx", entry: entry)], token: writer.nextToken())
            XCTAssertEqual(writer.lastWrite?.mode, "delta")
        }
        XCTAssertEqual(current.manifest.formatVersion, 3)
        XCTAssertEqual(current.manifest.deltas?.count, 40)
        XCTAssertEqual(current.manifest.segment, initial.manifest.segment)
        let restored = try PersistentIndexStore(directory: directory).loadTree()
        XCTAssertEqual(restored.manifest.token, current.manifest.token)
        XCTAssertEqual(restored.tree.entries.count, 60_000)
        XCTAssertEqual(restored.tree.entries[path]?.metadata.size, 40)
        XCTAssertEqual(source.entries[path]?.metadata.size, 10)
    }
}
