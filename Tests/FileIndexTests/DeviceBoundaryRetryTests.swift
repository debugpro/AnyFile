import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class DeviceBoundaryRetryTests: XCTestCase {
    private var base: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-boundary-retry-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
        try Data("keep".utf8).write(to: root.appendingPathComponent("keep.txt"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func start(_ hooks: ResidentTestHooks = ResidentTestHooks()) throws -> ResidentIndex {
        try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
    }
    func testZeroThenAvailableKeepsOriginalCutoffAndReplaysChangeAfterScan() throws {
        // A real conservative cursor predating this scan, with the first two API
        // results suppressed. The third call happens after enumeration, so this
        // write must be covered by history rather than by the scanned snapshot.
        let binding = try RootBinding.capture(root.path)
        // The native lookup may transiently return zero even on a journaled
        // volume. Obtain the real seed before suppressing the first two calls.
        // Keep one cutoff so retries never exclude a change made by this test.
        let seedCutoff = Date().timeIntervalSince1970, seedDeadline = Date().addingTimeInterval(5)
        var cursor = binding.boundary(before: seedCutoff)
        while cursor == 0 && Date() < seedDeadline {
            Thread.sleep(forTimeInterval: 0.03)
            cursor = binding.boundary(before: seedCutoff)
        }
        if cursor == 0 {
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            cursor = JournalBoundarySeed.capture(binding: binding, storage: store.directory.path)
        }
        XCTAssertGreaterThan(cursor, 0, "A real history cursor is required before testing injected retries")
        guard cursor > 0 else { return }
        var times: [TimeInterval] = [], devices: [Int32] = []
        var hooks = ResidentTestHooks()
        hooks.journalBoundarySeed = { _, _ in 0 }
        hooks.suppressNativeEvents = true
        hooks.deviceHistoryBoundary = { device, time in
            devices.append(device); times.append(time)
            if times.count < 3 { return 0 }
            do { try Data("during scan".utf8).write(to: self.root.appendingPathComponent("during-scan.txt")) }
            catch { XCTFail("fixture write: \(error)") }
            return cursor
        }
        let first = try start(hooks)
        XCTAssertEqual(first.status().durableEventID, cursor)
        XCTAssertEqual(times.count, 3)
        XCTAssertEqual(Set(times).count, 1, "Never move the retry cutoff beyond stream creation")
        XCTAssertEqual(Set(devices), Set([binding.device]))
        XCTAssertEqual(try first.view().0.query(SearchRequest(literal: "during-scan")).totalCount, 0)
        first.stop()
        let second = try start(); defer { second.stop() }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try second.view().0.query(SearchRequest(literal: "during-scan")).totalCount > 0 { break }
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTAssertEqual(try second.view().0.query(SearchRequest(literal: "during-scan")).totalCount, 1)
        XCTAssertEqual(second.status().fullScans, 0, String(describing: second.status()))
        XCTAssertEqual(second.status().resumedFromHistory, true, String(describing: second.status()))
        XCTAssertNil(second.status().lastError)
    }
    func testPersistentZeroStaysNonResumableAndKeepsSearchableSnapshot() throws {
        var times: [TimeInterval] = []
        var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
        hooks.journalBoundarySeed = { _, _ in 0 }
        hooks.deviceHistoryBoundary = { _, time in times.append(time); return 0 }
        let first = try start(hooks)
        XCTAssertEqual(times.count, 3); XCTAssertEqual(Set(times).count, 1)
        XCTAssertEqual(first.status().durableEventID, 0)
        XCTAssertEqual(try first.view().0.query(SearchRequest(literal: "keep")).totalCount, 1)
        first.stop()
        times.removeAll()
        let second = try start(hooks); defer { second.stop() }
        XCTAssertEqual(second.status().fullScans, 1, "Unavailable history must not be declared resumable")
        XCTAssertEqual(second.status().durableEventID, 0)
        XCTAssertEqual(try second.view().0.query(SearchRequest(literal: "keep")).totalCount, 1)
        XCTAssertEqual(times.count, 3)
    }
    func testSuccessAfterStreamStartDoesNotRetryAtCommit() throws {
        var calls = 0
        var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
        hooks.deviceHistoryBoundary = { _, _ in calls += 1; return calls == 1 ? 0 : 123 }
        let resident = try start(hooks); defer { resident.stop() }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(resident.status().durableEventID, 123)
    }
    func testNonzeroInitialBoundaryAndInvalidRetriedBoundary() throws {
        var calls = 0
        var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
        hooks.deviceHistoryBoundary = { _, _ in calls += 1; return 123 }
        let resident = try start(hooks)
        XCTAssertEqual(calls, 1); XCTAssertEqual(resident.status().durableEventID, 123)
        resident.stop()
        // A new storage location must not reuse the preceding synthetic cursor.
        store = PersistentIndexStore(directory: base.appendingPathComponent("invalid-index"))
        calls = 0
        hooks.deviceHistoryBoundary = { _, _ in calls += 1; return calls == 1 ? 0 : .max }
        XCTAssertThrowsError(try start(hooks))
        XCTAssertEqual(calls, 2)
        XCTAssertThrowsError(try store.status(), "No completed snapshot on invalid retry")
    }
}
