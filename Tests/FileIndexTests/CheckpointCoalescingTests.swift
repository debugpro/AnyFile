import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class CheckpointCoalescingTests: XCTestCase {
    private var directory: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp/anyfile-checkpoints-" + UUID().uuidString)
        root = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: root.appendingPathComponent("keep.txt"))
        store = PersistentIndexStore(directory: directory.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func start() throws -> ResidentIndex {
        var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
        hooks.deviceHistoryBoundary = { _, _ in 100 }
        return try ResidentIndex(store: store, root: root.path, limit: 1000, strict: true,
            reconcileSeconds: 3600, backgroundStartup: false, hooks: hooks)
    }
    private func saved() throws -> RecoveryState {
        try XCTUnwrap(ManifestDatabase(path: store.directory.appendingPathComponent("manifest.sqlite").path,
            writable: false).recoveryHeader())
    }
    private func wait(_ condition: () throws -> Bool, seconds: Double = 3) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try condition() { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("timed out")
    }
    private func noChange(_ resident: ResidentIndex, id: UInt64) throws {
        let batches = resident.status().incrementalBatches
        resident.receive([FileEvent(path: root.path + "/keep.txt", flags: 0, id: id)])
        try wait { resident.status().incrementalBatches > batches }
    }
    func testRepeatedNoChangeEventsShareOneDelayedCheckpointButEditsStayDurable() throws {
        let resident = try start(); defer { resident.stop() }
        let initial = try saved(), token = try store.status().token
        for id in [UInt64(201), 202, 203] { try noChange(resident, id: id) }
        XCTAssertEqual(try saved().eventID, initial.eventID)
        XCTAssertEqual(try store.status().token, token)
        XCTAssertEqual(resident.status().durableEventID, initial.eventID)
        try wait({ try self.saved().eventID == 203 }, seconds: 6)
        XCTAssertEqual(resident.status().durableEventID, 203)
        try noChange(resident, id: 204)
        XCTAssertEqual(try saved().eventID, 203)
        try Data("new".utf8).write(to: root.appendingPathComponent("new.txt"))
        resident.receive([FileEvent(path: root.path + "/new.txt", flags: 0, id: 205)])
        try wait { try self.store.status().token != token }
        XCTAssertEqual(try saved().eventID, 205)
        XCTAssertEqual(try store.loadTree().mappedSnapshot?.query(SearchRequest(literal: "new.txt")).totalCount, 1)
        XCTAssertEqual(resident.status().fullScans, 1)
    }
    func testOrderlyStopSavesLatestInspectedCursorWithoutNewGeneration() throws {
        let resident = try start(), token = try store.status().token
        let initial = try saved().eventID
        try noChange(resident, id: 300)
        XCTAssertEqual(try saved().eventID, initial)
        resident.stop()
        XCTAssertEqual(try saved().eventID, 300)
        XCTAssertEqual(try store.status().token, token)
    }
}
