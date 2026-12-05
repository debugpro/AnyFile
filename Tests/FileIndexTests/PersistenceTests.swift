import XCTest
import Foundation
import Darwin
import SearchCore
import BenchmarkSupport
@testable import FileIndex

final class PersistenceTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var store: PersistentIndexStore!
    override func setUpWithError() throws {
        if let path = ProcessInfo.processInfo.environment["EM_TEST_CRASH_BASE"] {
            base = URL(fileURLWithPath: path)
            root = base.appendingPathComponent("source")
            store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
            return
        }
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["EM_TEST_CRASH_BASE"] == nil { try FileManager.default.removeItem(at: base) }
    }
    private func put(_ name: String, _ text: String = "test") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func matches(_ query: String, _ index: FileIndexSnapshot) throws -> [String] {
        let request = try SearchRequest(literal: query)
        let result = try CompactSearchEngine().search(request, snapshot: index.search)
        try ReferenceEngine.validate(result, against: ReferenceEngine.search(request, snapshot: index.search))
        return result.allEntryIDs().map { index.path(at: Int($0 - 1)) }.sorted()
    }
    func testNewDefaultStorageUsesAnyFileAndReusesAnExistingLegacyIndex() throws {
        let home = base.appendingPathComponent("home")
        let preferred = home.appendingPathComponent("Library/Application Support/AnyFile/Index", isDirectory: true)
        XCTAssertEqual(PersistentIndexStore.defaultDirectory(home: home), preferred)
        let legacy = home.appendingPathComponent("Library/Application Support/EverythingMac/Index", isDirectory: true)
        try put("kept.txt")
        let original = try PersistentIndexStore(directory: legacy).rebuild(root: root.path)
        let selected = PersistentIndexStore.defaultDirectory(home: home)
        XCTAssertEqual(selected, legacy)
        XCTAssertEqual(try PersistentIndexStore(directory: selected).load().manifest.token, original.token)
        try FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)
        XCTAssertEqual(PersistentIndexStore.defaultDirectory(home: home), preferred)
        XCTAssertEqual(try PersistentIndexStore(directory: legacy).status().token, original.token)
    }

    func testRoundTripPathsMetadataUnicodeAndHardLinksWithoutSource() throws {
        try put("folder/报告.docx")
        try put("cafe\u{301}.txt", "1234567")
        try FileManager.default.linkItem(at: root.appendingPathComponent("folder/报告.docx"), to: root.appendingPathComponent("alias.docx"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: root.path)
        let manifest = try store.rebuild(root: root.path, strict: true)
        XCTAssertEqual(manifest.entryCount, 5)
        try FileManager.default.removeItem(at: root)
        let restored = try PersistentIndexStore(directory: store.directory).load()
        XCTAssertEqual(restored.search.token, manifest.token)
        XCTAssertEqual(try matches("docx", restored).count, 2)
        XCTAssertEqual(try matches("CAFÉ", restored).count, 1)
        let docs = (0..<restored.search.count).filter { restored.search.name(at: $0).hasSuffix("docx") }
        XCTAssertEqual(restored.metadata[docs[0]].inode, restored.metadata[docs[1]].inode)
        XCTAssertEqual(restored.metadata[docs[0]].size, 4)
        XCTAssertNotEqual(restored.path(at: docs[0]), restored.path(at: docs[1]))
        XCTAssertTrue(restored.metadata.contains { $0.isDirectory })
    }
    func testEmptyIndexAndRebuild() throws {
        let first = try store.rebuild(root: root.path)
        XCTAssertEqual(try store.load().search.count, 0)
        try put("new.docx")
        let second = try store.rebuild(root: root.path)
        XCTAssertEqual(second.token.generation, first.token.generation + 1)
        XCTAssertNotEqual(first.token.identity, second.token.identity)
        XCTAssertEqual(try matches("docx", store.load()).count, 1)
    }
    func testInterleavedSymlinksNeverSkipSiblingSubtrees() throws {
        for i in 0..<40 {
            try put("folder-\(i)/nested/item-\(i).docx")
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link-\(i)").path,
                                                       withDestinationPath: root.appendingPathComponent("folder-\(i)").path)
        }
        let reference = try Corpora.directory(root.path)
        try store.rebuild(root: root.path, strict: true)
        let restored = try store.load()
        XCTAssertEqual(restored.search.count, reference.snapshot.count)
        XCTAssertEqual(Set((0..<restored.search.count).map { restored.path(at: $0) }), Set(reference.paths!))
        XCTAssertEqual(try matches("docx", restored).count, 40)
    }
    func testAtomicRollbackConcurrentReadersAndWriterExclusion() throws {
        try put("old.docx")
        let old = try store.rebuild(root: root.path), held = try store.load()
        try put("new.docx")
        enum Injected: Error { case interrupted }
        for point in [CommitPoint.segmentDurable, .beforeCommit] {
            XCTAssertThrowsError(try store.rebuild(root: root.path, limit: 100, strict: true) { stage in
                if stage == point {
                    XCTAssertEqual(try self.store.status().token, old.token)
                    XCTAssertEqual(try self.matches("docx", self.store.load()).count, 1)
                    XCTAssertThrowsError(try self.store.rebuild(root: self.root.path))
                    throw Injected.interrupted
                }
            })
            XCTAssertEqual(try store.status().token, old.token)
            XCTAssertEqual(try matches("docx", store.load()).count, 1)
        }
        let new = try store.rebuild(root: root.path)
        XCTAssertEqual(new.token.generation, 2)
        XCTAssertEqual(try matches("docx", store.load()).count, 2)
        XCTAssertEqual(try matches("docx", held).count, 1)
    }
    func testFailureAfterCommitKeepsNewGeneration() throws {
        try put("first")
        try store.rebuild(root: root.path)
        try put("second")
        enum Injected: Error { case stopped }
        XCTAssertThrowsError(try store.rebuild(root: root.path, limit: 100, strict: true) { stage in
            if stage == .afterCommit { throw Injected.stopped }
        })
        XCTAssertEqual(try store.status().token.generation, 2)
        XCTAssertEqual(try store.load().search.count, 2)
    }
    func testCorruptAndTruncatedSegmentsAreRejectedAndRebuildRepairs() throws {
        try put("original.docx")
        let manifest = try store.rebuild(root: root.path)
        let url = store.directory.appendingPathComponent(manifest.segment)
        let original = try Data(contentsOf: url)
        var changed = original; changed[changed.count - 1] ^= 1
        try changed.write(to: url)
        XCTAssertThrowsError(try store.load())
        try original.prefix(15).write(to: url)
        XCTAssertThrowsError(try store.load())
        try store.rebuild(root: root.path)
        XCTAssertEqual(try matches("docx", store.load()).count, 1)
    }
    func testLimitAndPermissionCoverageSurviveRestart() throws {
        try put("first.docx"); try put("second.docx")
        let first = try store.rebuild(root: root.path, limit: 1)
        XCTAssertTrue(first.coverage.reachedLimit)
        XCTAssertTrue(try store.load().manifest.coverage.isPartial)
        XCTAssertThrowsError(try store.rebuild(root: root.path, limit: 1, strict: true))
        XCTAssertEqual(try store.status().token, first.token)
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires non-root") }
        try put("blocked/secret.docx")
        let blocked = root.appendingPathComponent("blocked")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        let partial = try store.rebuild(root: root.path)
        XCTAssertEqual(partial.coverage.errors, 1)
        XCTAssertEqual(try store.load().manifest.coverage.samples.count, 1)
        XCTAssertEqual(try matches("docx", store.load()).count, 2)
        XCTAssertThrowsError(try store.rebuild(root: blocked.path))
        XCTAssertEqual(try store.status().token, partial.token)
    }
    func testStorageExclusionAndInvalidRootPreservePreviousIndex() throws {
        store = PersistentIndexStore(directory: root.appendingPathComponent("index"))
        try put("visible.txt")
        let manifest = try store.rebuild(root: root.path)
        XCTAssertEqual(manifest.entryCount, 1)
        XCTAssertEqual(manifest.coverage.excludedPaths.count, 1)
        XCTAssertEqual(try store.rebuild(root: root.path).entryCount, 1)
        let current = try store.status()
        XCTAssertThrowsError(try store.rebuild(root: store.directory.path))
        XCTAssertThrowsError(try store.rebuild(root: base.appendingPathComponent("missing").path))
        XCTAssertEqual(try store.status().token, current.token)
    }
    func testArchiveBoundsValidation() throws {
        var builder = SnapshotBuilder(); try builder.append(name: "document")
        let snapshot = builder.finish(), archive = snapshot.archiveColumns()
        for cut in [0, 1, 4, 12, archive.count - 1] {
            XCTAssertThrowsError(try IndexSnapshot.restoreColumns(archive.prefix(cut), token: snapshot.token))
        }
        var invalid = BinaryWriter()
        invalid.integer(UInt32(1)); invalid.bytes(Data("a".utf8)); invalid.u32s([0, 100])
        invalid.bytes(Data("a".utf8)); invalid.u32s([0, 1]); invalid.bytes(Data([3]))
        XCTAssertThrowsError(try IndexSnapshot.restoreColumns(invalid.data, token: snapshot.token))
        var impossible = BinaryWriter(); impossible.integer(UInt64.max)
        var reader = BinaryReader(impossible.data)
        XCTAssertThrowsError(try reader.u32s())
    }

    func testProcessCrashRecovery() throws {
        // Process-death recovery is tested in Release. The platform-signed XCTest
        // child cannot reliably reload the ASan dylib under macOS launch policy.
        if let process = dlopen(nil, RTLD_NOW) {
            let sanitized = dlsym(process, "__asan_init") != nil
            dlclose(process)
            if sanitized { throw XCTSkip("Run the SIGKILL subprocess test in Release; macOS blocks sanitizer injection into this child runner") }
        }
        if let stage = ProcessInfo.processInfo.environment["EM_TEST_CRASH_STAGE"] {
            try store.rebuild(root: root.path, limit: 100, strict: true) { point in
                if String(describing: point) == stage { kill(getpid(), SIGKILL) }
            }
            XCTFail("Child must be killed at the selected checkpoint")
            return
        }
        try put("old.docx")
        let original = try store.rebuild(root: root.path)
        try put("new.docx")
        for stage in ["segmentDurable", "beforeCommit", "afterCommit"] {
            let child = Process()
            // Invoke the current xctest runner directly so sanitizer runtime settings
            // are not stripped by the platform-signed xcrun launcher.
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["-XCTest", "FileIndexTests.PersistenceTests/testProcessCrashRecovery", Bundle(for: PersistenceTests.self).bundleURL.path]
            var environment = ProcessInfo.processInfo.environment
            environment["EM_TEST_CRASH_BASE"] = base.path
            environment["EM_TEST_CRASH_STAGE"] = stage
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            child.terminationHandler = { _ in exited.signal() }
            try child.run()
            if exited.wait(timeout: .now() + 15) == .timedOut {
                kill(child.processIdentifier, SIGKILL); child.waitUntilExit()
                XCTFail("Crash harness timed out"); return
            }
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let recovered = try PersistentIndexStore(directory: store.directory).load()
            if stage == "afterCommit" {
                XCTAssertEqual(recovered.manifest.token.generation, original.token.generation + 1)
                XCTAssertEqual(try matches("docx", recovered).count, 2)
            } else {
                XCTAssertEqual(recovered.manifest.token, original.token)
                XCTAssertEqual(try matches("docx", recovered).count, 1)
            }
        }
        // Locks are released by process death; a later writer must be able to commit.
        XCTAssertEqual(try store.rebuild(root: root.path).token.generation, 3)
    }

    func testCannotWriteSegmentPreservesPreviousGeneration() throws {
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires non-root") }
        try put("old.docx")
        let previous = try store.rebuild(root: root.path)
        try put("new.docx")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.directory.path) }
        XCTAssertThrowsError(try store.rebuild(root: root.path))
        XCTAssertEqual(try store.status().token, previous.token)
        XCTAssertEqual(try matches("docx", store.load()).count, 1)
    }
}
