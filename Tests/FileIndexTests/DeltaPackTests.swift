import XCTest
import CryptoKit
import Darwin
import SearchCore
@testable import FileIndex

final class DeltaPackTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-pack-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func seed(_ writer: IndexWriter, count: Int = 60_000) throws -> RestoredIndex {
        let (tree, _) = try PagedSnapshotTests().fixture(count)
        let pages = try PagedFileIndexSnapshot.build(tree)
        let ids = try EntryIdentities(pages: pages, entries: tree.entries)
        return try writer.commitMapped(pages: pages, identities: ids, root: tree.root, coverage: tree.coverage,
            token: writer.nextToken(), startedAt: Date(), recovery: nil)
    }
    private func edit(_ writer: IndexWriter, _ current: PagedFileIndexSnapshot,
                      tree: inout IncrementalTree, size: UInt64,
                      checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> PagedFileIndexSnapshot {
        let path = "/fixture/file-000001.docx", old = try XCTUnwrap(tree.entries[path]), m = old.metadata
        let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
            size: size, modificationSeconds: m.modificationSeconds, modificationNanoseconds: m.modificationNanoseconds,
            mode: m.mode), observation: old.observation)
        tree.entries[path] = entry
        let updated = try writer.commitPaged(previous: current, replacement: tree,
            changes: [DeltaChange(relativePath: "file-000001.docx", entry: entry)], token: writer.nextToken(), checkpoint: checkpoint)
        tree.entries = updated.identities!.entryTable
        return updated
    }

    func testThousandUpdatesUseTwoTiersWithoutBaseRewriteAndResume() throws {
        var writer: IndexWriter? = try IndexWriter(directory: directory)
        let initial = try seed(writer!, count: 200_000), held = try XCTUnwrap(initial.mappedSnapshot)
        XCTAssertGreaterThan(held.manifest.segmentBytes, 4 * 1024 * 1024)
        var tree = initial.tree, current = held
        let query = try held.query(SearchRequest(literal: "file-000001"))
        let oldIDs = query.allEntryIDs(), start = monotonicMilliseconds()
        var written = 0, packs = 0
        for update in 1...1100 {
            current = try edit(writer!, current, tree: &tree, size: UInt64(update))
            let report = try XCTUnwrap(writer!.lastWrite)
            XCTAssertTrue(["delta", "deltaPack"].contains(report.mode))
            if report.mode == "deltaPack" { packs += 1 }
            written += report.writtenBytes
            XCTAssertEqual(current.manifest.segment, held.manifest.segment)
            XCTAssertFalse(CompactionPolicy.shouldPrepare(current.manifest))
            if update % 128 == 0 {
                writer = nil
                let replayed = try PersistentIndexStore(directory: directory).loadTree()
                current = try XCTUnwrap(replayed.mappedSnapshot); tree = replayed.tree
                XCTAssertEqual(current.entry(atPath: "/fixture/file-000001.docx")?.metadata.size, UInt64(update))
                XCTAssertEqual(current.identity(at: 1), held.identity(at: 1))
                writer = try IndexWriter(directory: directory)
            }
        }
        XCTAssertEqual(current.manifest.formatVersion, 6)
        XCTAssertEqual(current.manifest.deltaTransactions, 1100)
        XCTAssertTrue(current.manifest.deltas!.contains { $0.transactions == 1024 })
        XCTAssertLessThan(current.manifest.deltas!.count, 64)
        XCTAssertLessThan(written, held.manifest.segmentBytes, "small edits must not rewrite a whole base")
        XCTAssertEqual(held.metadata(at: 1).size, 10)
        XCTAssertEqual(query.allEntryIDs(), oldIDs)
        writer = nil
        let began = monotonicMilliseconds(), loaded = try PersistentIndexStore(directory: directory).loadTree()
        let resumed = try XCTUnwrap(loaded.mappedSnapshot)
        XCTAssertEqual(resumed.manifest.token, current.manifest.token)
        XCTAssertEqual(resumed.entry(atPath: "/fixture/file-000001.docx")?.metadata.size, 1100)
        XCTAssertEqual(resumed.identity(at: 1), held.identity(at: 1))
        XCTAssertEqual(try resumed.query(SearchRequest(literal: "docx")).totalCount, 200_000)
        print("DELTA_PACK_BENCH base_bytes=\(held.manifest.segmentBytes) updates=1100 index_payload_write_bytes=\(written) packs=\(packs) files=\(current.manifest.storageFiles.count) elapsed_ms=\(monotonicMilliseconds() - start) restore_ms=\(monotonicMilliseconds() - began)")
    }

    func testPackCommitFaultsExposeOnlyOldOrNewCompleteGeneration() throws {
        let environment = ProcessInfo.processInfo.environment
        if let location = environment["ANYFILE_PACK_CRASH_DIRECTORY"], let stage = environment["ANYFILE_PACK_CRASH_STAGE"] {
            let writer = try IndexWriter(directory: URL(fileURLWithPath: location))
            let loaded = try PersistentIndexStore(directory: writer.canonical).loadTree()
            var tree = loaded.tree
            _ = try edit(writer, XCTUnwrap(loaded.mappedSnapshot), tree: &tree, size: 32) {
                if String(describing: $0) == stage { kill(getpid(), SIGKILL) }
            }
            XCTFail("crash checkpoint was not reached"); return
        }
        for point in [CommitPoint.segmentDurable, .beforeCommit, .afterCommit, .beforeReclaim, .afterReclaim] {
            let location = directory.appendingPathComponent(String(describing: point))
            var writer: IndexWriter? = try IndexWriter(directory: location)
            let initial = try seed(writer!); var tree = initial.tree
            var current = try XCTUnwrap(initial.mappedSnapshot)
            for value in 1...31 { current = try edit(writer!, current, tree: &tree, size: UInt64(value)) }
            writer = nil
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["-XCTest", "FileIndexTests.DeltaPackTests/testPackCommitFaultsExposeOnlyOldOrNewCompleteGeneration",
                Bundle(for: DeltaPackTests.self).bundleURL.path]
            var childEnvironment = environment
            childEnvironment["ANYFILE_PACK_CRASH_DIRECTORY"] = location.path
            childEnvironment["ANYFILE_PACK_CRASH_STAGE"] = String(describing: point)
            child.environment = childEnvironment
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            child.terminationHandler = { _ in exited.signal() }
            try child.run()
            guard exited.wait(timeout: .now() + 15) == .success else {
                kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("pack crash child timed out"); return
            }
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let store = PersistentIndexStore(directory: location)
            let loaded = try store.loadTree(), snapshot = try XCTUnwrap(loaded.mappedSnapshot)
            let committed = point == .afterCommit || point == .beforeReclaim || point == .afterReclaim
            XCTAssertEqual(snapshot.entry(atPath: "/fixture/file-000001.docx")?.metadata.size, committed ? 32 : 31)
            XCTAssertEqual(snapshot.manifest.segment, initial.manifest.segment)
            writer = try IndexWriter(directory: location)
            var nextTree = loaded.tree
            let next = try edit(writer!, snapshot, tree: &nextTree, size: 100)
            XCTAssertEqual(try store.loadTree().mappedSnapshot?.manifest.token, next.manifest.token)
            let files = try FileManager.default.contentsOfDirectory(atPath: location.path)
                .filter { $0.hasSuffix(".emdelta") || $0.hasSuffix(".empack") || $0.hasSuffix(".emseg") }
            XCTAssertEqual(Set(files), Set(next.manifest.storageFiles))
        }
    }

    func testCorruptPackAndBrokenManifestAreRejected() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        for value in 1...32 { current = try edit(writer, current, tree: &tree, size: UInt64(value)) }
        let reference = try XCTUnwrap(current.manifest.deltas?.first)
        let file = directory.appendingPathComponent(reference.file), valid = try Data(contentsOf: file)
        var corrupt = valid; corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: file)
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).loadTree())
        // Recompute the outer checksum: the original transaction's own checksum
        // must still detect damage within a valid pack envelope.
        corrupt.replaceSubrange(8..<40, with: Array(SHA256.hash(data: corrupt.dropFirst(40))))
        try corrupt.write(to: file)
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).loadTree())
        try valid.write(to: file)
        let database = try ManifestDatabase(path: directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        var broken = current.manifest
        broken.deltas![0].transactions = 31
        try database.replace(broken)
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).status())
        broken.deltas![0].transactions = Int.max
        try database.replace(broken)
        XCTAssertThrowsError(try PersistentIndexStore(directory: directory).status())
        try database.replace(current.manifest)
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().manifest.token, current.manifest.token)
    }

    func testPreparingBaseBoundaryRemainsInstallableWhileDeltasArePacked() throws {
        let writer = try IndexWriter(directory: directory), initial = try seed(writer)
        var current = try XCTUnwrap(initial.mappedSnapshot), tree = initial.tree
        for value in 1...17 { current = try edit(writer, current, tree: &tree, size: UInt64(value)) }
        writer.deltaPackBoundary = current.manifest.token
        let prepared = try PreparedCompaction(current, directory: writer.canonical)
        for value in 18...80 { current = try edit(writer, current, tree: &tree, size: UInt64(value)) }
        XCTAssertTrue(current.manifest.deltas!.contains { $0.token == prepared.token })
        let installed = try XCTUnwrap(writer.installCompactionState(prepared))
        let restored = try XCTUnwrap(installed.restored?.mappedSnapshot)
        XCTAssertEqual(restored.manifest.token, current.manifest.token)
        XCTAssertEqual(restored.entry(atPath: "/fixture/file-000001.docx")?.metadata.size, 80)
        XCTAssertEqual(restored.identity(at: 1), current.identity(at: 1))
        XCTAssertEqual(try PersistentIndexStore(directory: directory).loadTree().manifest.token, current.manifest.token)
    }
}
