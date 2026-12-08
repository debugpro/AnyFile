import XCTest
import Darwin
import SearchCore
@testable import FileIndex

final class IdleStorageCompressionTests: XCTestCase {
    func testSearchPrecedesCompressionStopCancelsAndRestartInstallsWithoutChangingIDs() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/em-idle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard FilesystemCompression.supports(directory, cloning: true) else { throw XCTSkip("APFS clones required") }
        let root = directory.appendingPathComponent("files"), db = directory.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let count = 12_000, prefix = String(repeating: "n", count: 180)
        for row in 0..<count {
            let name = prefix + String(format: "-%05d.txt", row)
            XCTAssertTrue(FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: nil))
        }
        let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks()
        hooks.suppressNativeEvents = true
        hooks.storageCompressionPreparing = { began.signal(); release.wait() }
        let first = try ResidentIndex(store: PersistentIndexStore(directory: db), root: root.path, limit: count + 10,
            strict: true, reconcileSeconds: 300, backgroundStartup: true, hooks: hooks)
        defer { release.signal(); first.stop() }
        func wait(_ label: String, _ predicate: () throws -> Bool) throws {
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                if try predicate() { return }
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTFail(label + ": " + String(describing: first.status()))
            throw NSError(domain: "IdleStorageCompressionTests", code: 1)
        }
        try wait("first searchable publication") { first.status().manifest?.entryCount == count && first.status().state == "watching" }
        let held = try first.view().0
        let query = try held.query(SearchRequest(literal: "")), ids = query.allEntryIDs()
        XCTAssertEqual(ids.count, count)
        XCTAssertGreaterThanOrEqual(held.manifest.segmentBytes, 4 * 1024 * 1024)
        XCTAssertEqual(began.wait(timeout: .now() + 5), .success)
        let source = db.appendingPathComponent(held.manifest.segment)
        var info = stat()
        XCTAssertEqual(lstat(source.path, &info), 0)
        XCTAssertEqual(info.st_flags & UInt32(UF_COMPRESSED), 0)
        // Preparation is blocked on another queue. Stop must return without
        // waiting for it, and cancellation must survive releasing that queue.
        first.stop()
        release.signal()
        XCTAssertEqual(first.status().state, "stopped")
        var resumedHooks = ResidentTestHooks(); resumedHooks.suppressNativeEvents = true
        let resumed = try ResidentIndex(store: PersistentIndexStore(directory: db), root: root.path, limit: count + 10,
            strict: true, reconcileSeconds: 300, backgroundStartup: true, hooks: resumedHooks)
        defer { resumed.stop() }
        try wait("idle compression installed") {
            let status = resumed.status()
            guard status.state == "watching", status.manifest?.entryCount == count,
                  status.compressingStorage == false else { return false }
            var current = stat()
            return lstat(source.path, &current) == 0 && current.st_flags & UInt32(UF_COMPRESSED) != 0
        }
        let latest = try resumed.view().0
        XCTAssertEqual(latest.manifest.token, held.manifest.token)
        XCTAssertEqual(try latest.query(SearchRequest(literal: "")).allEntryIDs(), ids)
        XCTAssertEqual(query.allEntryIDs(), ids)
        XCTAssertNil(resumed.status().maintenanceError)
        XCTAssertNotNil(resumed.status().storageRevision)
        let restored = try XCTUnwrap(PersistentIndexStore(directory: db).loadTree().mappedSnapshot)
        XCTAssertEqual(try restored.query(SearchRequest(literal: "")).allEntryIDs(), ids)
    }
}
