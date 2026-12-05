import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class DeltaTests: XCTestCase {
    var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        if let path = ProcessInfo.processInfo.environment["EM_DELTA_CRASH_BASE"] {
            base = URL(fileURLWithPath: path)
        } else {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("em-delta-" + UUID().uuidString)
        }
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["EM_DELTA_CRASH_BASE"] == nil { try? FileManager.default.removeItem(at: base) }
    }
    func put(_ name: String, _ content: String = "data") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }
    func scan(_ writer: IndexWriter) throws -> ScannedIndex {
        try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 10_000, strict: true, token: writer.nextToken())
    }
    func assertEqual(_ first: FileIndexSnapshot, _ second: FileIndexSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(first.manifest.token, second.manifest.token, file: file, line: line)
        XCTAssertEqual(first.search.archiveColumns(), second.search.archiveColumns(), file: file, line: line)
        XCTAssertEqual(first.parents, second.parents, file: file, line: line)
        XCTAssertEqual(first.metadata, second.metadata, file: file, line: line)
    }
    func testDeltaReplayPreservesExactRowsMetadataAndSourceIndependence() throws {
        for i in 0..<200 { try put("stable/\(i).txt") }
        try put("old/nested/报告.docx"); try put("delete.txt")
        let writer = try IndexWriter(directory: store.directory)
        let initial = try scan(writer), original = try writer.commit(initial)
        let old = IncrementalTree(initial, storage: writer.storage)
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("delete.txt"))
        try put("new/中文.docx")
        try FileManager.default.linkItem(at: root.appendingPathComponent("new/中文.docx"), to: root.appendingPathComponent("alias.docx"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("symlink").path, withDestinationPath: "new")
        let next = IncrementalTree(try scan(writer), storage: writer.storage)
        let published = try writer.commitIncremental(previous: old, replacement: next, parent: original.manifest.token, token: writer.nextToken())
        XCTAssertEqual(published.manifest.formatVersion, 2)
        XCTAssertEqual(writer.lastWrite?.mode, "delta")
        XCTAssertLessThan(writer.lastWrite!.writtenBytes, original.manifest.segmentBytes / 2)
        assertEqual(published, try store.load())
        let restored = IncrementalTree(ScannedIndex(snapshot: try store.load()), storage: writer.storage)
        XCTAssertEqual(restored.entries, next.entries)
        try FileManager.default.removeItem(at: root)
        assertEqual(published, try store.load())
        XCTAssertEqual(original.search.count, initial.search.count)
    }
    func testBoundedChainCompactsAndReclaims() throws {
        try put("file")
        let writer = try IndexWriter(directory: store.directory)
        let initial = try scan(writer)
        var current = try writer.commit(initial)
        var old = IncrementalTree(initial, storage: writer.storage)
        for i in 1...34 {
            try put("file", String(repeating: "x", count: i))
            let next = IncrementalTree(try scan(writer), storage: writer.storage)
            current = try writer.commitIncremental(previous: old, replacement: next, parent: current.manifest.token, token: writer.nextToken())
            if i == 33 {
                XCTAssertEqual(writer.lastWrite?.mode, "compaction")
                XCTAssertNil(current.manifest.deltas)
                XCTAssertEqual(writer.lastWrite?.reclamation.removedFiles, 33)
            }
            XCTAssertLessThanOrEqual(current.manifest.deltas?.count ?? 0, 32)
            old = next
        }
        assertEqual(current, try store.load())
        let files = try FileManager.default.contentsOfDirectory(atPath: writer.storage).filter { $0.hasSuffix(".emseg") || $0.hasSuffix(".emdelta") }
        XCTAssertEqual(Set(files), Set(current.manifest.storageFiles))
    }
    func testReaderCapturedManifestDefersReclamationAndOwnedSnapshotSurvives() throws {
        try put("old")
        let writer = try IndexWriter(directory: store.directory)
        let original = try writer.commit(scan(writer))
        try put("new")
        let held = try store.load { captured in
            XCTAssertEqual(captured.token, original.manifest.token)
            _ = try writer.commit(self.scan(writer))
            XCTAssertTrue(writer.lastWrite!.reclamation.deferred)
            XCTAssertTrue(FileManager.default.fileExists(atPath: self.store.directory.appendingPathComponent(captured.segment).path))
        }
        let report = writer.collectGarbage()
        XCTAssertFalse(report.deferred)
        XCTAssertEqual(report.removedFiles, 1)
        XCTAssertEqual(held.search.count, 1)
        XCTAssertEqual(held.search.name(at: 0), "old")
        XCTAssertEqual(try store.load().search.count, 2)
    }
    func testCrossProcessReaderLeaseProtectsCapturedFiles() throws {
        try put("old")
        let writer = try IndexWriter(directory: store.directory)
        let original = try writer.commit(scan(writer))
        let child = Process(), input = Pipe()
        let ready = base.appendingPathComponent("reader-ready")
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import fcntl,sys,pathlib; p=pathlib.Path(sys.argv[1]); f=open(p/'readers.lock','rb'); fcntl.flock(f,fcntl.LOCK_SH); pathlib.Path(sys.argv[3]).write_text('ready'); sys.stdin.readline(); assert (p/sys.argv[2]).read_bytes()[:8]==b'EMSEG001'", writer.storage, original.manifest.segment, ready.path]
        child.standardInput = input; child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: ready.path) && child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard FileManager.default.fileExists(atPath: ready.path), child.isRunning else { XCTFail("Reader failed to acquire lease"); return }
        try put("new")
        _ = try writer.commit(scan(writer))
        XCTAssertTrue(writer.lastWrite!.reclamation.deferred)
        input.fileHandleForWriting.write(Data("read\n".utf8)); try input.fileHandleForWriting.close()
        child.waitUntilExit(); XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(writer.collectGarbage().removedFiles, 1)
    }
    func testCorruptDeltaAndBrokenChainAreRejected() throws {
        try put("old")
        let writer = try IndexWriter(directory: store.directory)
        let initial = try scan(writer), original = try writer.commit(initial)
        try put("new")
        let next = IncrementalTree(try scan(writer), storage: writer.storage)
        let updated = try writer.commitIncremental(previous: IncrementalTree(initial, storage: writer.storage), replacement: next,
            parent: original.manifest.token, token: writer.nextToken())
        let url = store.directory.appendingPathComponent(updated.manifest.deltas![0].file)
        let valid = try Data(contentsOf: url)
        var broken = valid; broken[broken.count - 1] ^= 1; try broken.write(to: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.loadTree())
        try valid.write(to: url)
        var manifest = updated.manifest
        manifest.deltas = [updated.manifest.deltas![0], updated.manifest.deltas![0]]
        let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
        try database.replace(manifest)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.loadTree())
        try database.replace(updated.manifest)
        assertEqual(updated, try store.load())
    }
    func testInvalidPathsAndMissingParentsRejectReplay() throws {
        try put("old")
        let writer = try IndexWriter(directory: store.directory)
        let initial = try scan(writer), original = try writer.commit(initial)
        let token = try writer.nextToken()
        for path in ["../escape", "/absolute", "a//b", "a/./b", "", "nul\0name", "missing/child"] {
            let entry = TreeEntry(kind: 3, metadata: initial.metadata[0])
            let changes = [DeltaChange(relativePath: path, entry: entry)]
            let data = try DeltaSegment.encode(changes, parent: original.manifest.token, token: token)
            let reference = DeltaReference(file: token.identity.uuidString + ".emdelta", bytes: data.count,
                parent: original.manifest.token, token: token, changeCount: 1, entryCount: 2)
            XCTAssertThrowsError(try {
                var tree = IncrementalTree(initial, storage: writer.storage)
                try DeltaSegment.apply(data, reference: reference, to: &tree)
                _ = try tree.pack(token: token, startedAt: Date())
            }())
        }
    }
    func testRollbackAndReclamationOnlyTouchOwnedGarbage() throws {
        try put("old")
        let writer = try IndexWriter(directory: store.directory)
        let initial = try scan(writer), original = try writer.commit(initial)
        try put("new")
        let next = IncrementalTree(try scan(writer), storage: writer.storage)
        enum Injected: Error { case fail }
        for point in [CommitPoint.segmentDurable, .beforeCommit] {
            XCTAssertThrowsError(try writer.commitIncremental(previous: IncrementalTree(initial, storage: writer.storage), replacement: next,
                parent: original.manifest.token, token: writer.nextToken()) { if $0 == point { throw Injected.fail } })
            assertEqual(original, try store.load())
        }
        let unknown = store.directory.appendingPathComponent("keep.emseg")
        try Data("user file".utf8).write(to: unknown)
        let link = store.directory.appendingPathComponent(UUID().uuidString + ".emseg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unknown)
        let directory = store.directory.appendingPathComponent(UUID().uuidString + ".emseg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let partial = store.directory.appendingPathComponent(UUID().uuidString + ".emdelta.partial")
        try Data("orphan".utf8).write(to: partial)
        XCTAssertEqual(writer.collectGarbage().removedFiles, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        assertEqual(original, try store.load())
    }
    func testLegacyBaseUpgradeAndOfflineCompaction() throws {
        try put("legacy.docx")
        let original = try store.rebuild(root: root.path)
        do {
            let database = try ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path, writable: true)
            try database.execute("PRAGMA user_version=1")
        }
        try FileManager.default.removeItem(at: store.directory.appendingPathComponent("readers.lock"))
        XCTAssertEqual(try store.load().manifest.token, original.token)
        try FileManager.default.removeItem(at: root)
        let result = try store.compact()
        XCTAssertEqual(result.manifest.formatVersion, 1)
        XCTAssertEqual(result.manifest.token.generation, original.token.generation + 1)
        XCTAssertEqual(result.reclamation.removedFiles, 1)
        XCTAssertEqual(try store.load().search.name(at: 0), "legacy.docx")
    }

    func testDeltaAndCompactionProcessCrashRecovery() throws {
        if let process = dlopen(nil, RTLD_NOW) {
            let sanitized = dlsym(process, "__asan_init") != nil; dlclose(process)
            if sanitized { throw XCTSkip("SIGKILL XCTest subprocesses run in Release; macOS sanitizer launch restriction") }
        }
        if let stage = ProcessInfo.processInfo.environment["EM_DELTA_CRASH_STAGE"] {
            let loaded = try store.load()
            let writer = try IndexWriter(directory: store.directory)
            let scanned = try scan(writer)
            let checkpoint: (CommitPoint) throws -> Void = { point in
                if String(describing: point) == stage { kill(getpid(), SIGKILL) }
            }
            if ProcessInfo.processInfo.environment["EM_DELTA_CRASH_MODE"] == "delta" {
                _ = try writer.commitIncremental(previous: IncrementalTree(ScannedIndex(snapshot: loaded), storage: writer.storage),
                    replacement: IncrementalTree(scanned, storage: writer.storage), parent: loaded.manifest.token,
                    token: scanned.search.token, checkpoint: checkpoint)
            } else if ["paged", "pagedCompaction"].contains(ProcessInfo.processInfo.environment["EM_DELTA_CRASH_MODE"] ?? "") {
                let old = IncrementalTree(ScannedIndex(snapshot: loaded), storage: writer.storage)
                let next = IncrementalTree(scanned, storage: writer.storage)
                let pages = try PagedFileIndexSnapshot.initial(manifest: loaded.manifest, tree: old)
                _ = try writer.commitPaged(previous: pages, replacement: next, changes: DeltaSegment.changes(from: old, to: next),
                    token: scanned.search.token, checkpoint: checkpoint)
            } else { _ = try writer.commit(scanned, mode: "compaction", checkpoint: checkpoint) }
            XCTFail("Child must be killed"); return
        }
        try put("old")
        for mode in ["delta", "compaction", "paged", "pagedCompaction"] {
            for stage in ["segmentDurable", "beforeCommit", "afterCommit", "beforeReclaim", "afterReclaim"] {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("new"))
                var original = try store.rebuild(root: root.path)
                if mode == "pagedCompaction" {
                    let writer = try IndexWriter(directory: store.directory)
                    var tree = try store.loadTree().tree
                    var current = try PagedFileIndexSnapshot.initial(manifest: original, tree: tree)
                    let path = tree.root + "/old", old = try XCTUnwrap(tree.entries[path])
                    for i in 0..<32 {
                        let m = old.metadata
                        let entry = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                            size: UInt64(i + 100), modificationSeconds: m.modificationSeconds,
                            modificationNanoseconds: m.modificationNanoseconds, mode: m.mode))
                        tree.entries[path] = entry
                        current = try writer.commitPaged(previous: current, replacement: tree,
                            changes: [DeltaChange(relativePath: "old", entry: entry)], token: writer.nextToken())
                    }
                    XCTAssertEqual(current.manifest.deltas?.count, 32)
                    original = current.manifest
                }
                let held = try store.load()
                try put("new")
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["-XCTest", "FileIndexTests.DeltaTests/testDeltaAndCompactionProcessCrashRecovery", Bundle(for: DeltaTests.self).bundleURL.path]
                var environment = ProcessInfo.processInfo.environment
                environment["EM_DELTA_CRASH_BASE"] = base.path
                environment["EM_DELTA_CRASH_STAGE"] = stage
                environment["EM_DELTA_CRASH_MODE"] = mode
                child.environment = environment
                child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
                let exited = DispatchSemaphore(value: 0)
                child.terminationHandler = { _ in exited.signal() }
                try child.run()
                if exited.wait(timeout: .now() + 15) == .timedOut {
                    kill(child.processIdentifier, SIGKILL); child.waitUntilExit(); XCTFail("Crash harness timed out"); return
                }
                XCTAssertEqual(child.terminationReason, .uncaughtSignal)
                XCTAssertEqual(child.terminationStatus, SIGKILL)
                let restored = try store.load()
                if stage == "segmentDurable" || stage == "beforeCommit" {
                    XCTAssertEqual(restored.manifest.token, original.token)
                    XCTAssertEqual(restored.search.count, 1)
                } else {
                    XCTAssertEqual(restored.manifest.token.generation, original.token.generation + 1)
                    XCTAssertEqual(restored.search.count, 2)
                }
                XCTAssertEqual(held.search.count, 1)
                // A fresh writer removes crash leftovers without losing the committed chain.
                let writer = try IndexWriter(directory: store.directory)
                XCTAssertNil(writer.collectGarbage().error)
                XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).contains { $0.hasSuffix(".emstage") })
                assertEqual(restored, try store.load())
            }
        }
    }

}
