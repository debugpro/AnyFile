import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

/// Real owned files, deterministic injected events at the scan/publication gap.
/// This exercises ResidentIndex orchestration, not native FSEvents delivery latency.
final class AdaptiveResidentReconciliationTests: XCTestCase {
    func testDenseRealScanReplaysLateChangesAndPreservesPinnedGeneration() throws {
        let manager = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/anyfile-refscan-stress-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), db = base.appendingPathComponent("index")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let store = PersistentIndexStore(directory: db), count = 32768, limit = 100_000
        func name(_ i: Int) -> String { "group-\(i / 256)/文档-é-\(i).txt" }
        func write(_ path: String, _ bytes: Int) throws {
            let url = root.appendingPathComponent(path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(bytes & 255), count: bytes).write(to: url)
        }
        func wait(_ predicate: () throws -> Bool) throws {
            let until = Date().addingTimeInterval(30)
            while Date() < until {
                if try predicate() { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("owned reconciliation did not converge")
            throw NSError(domain: "AnyFileStress", code: 1)
        }
        for i in 0..<count { try write(name(i), 1) }
        let seed = try ResidentIndex(store: store, root: root.path, limit: limit)
        let original = try seed.view().0
        let moved = try XCTUnwrap(original.identities?.identity(at: root.path + "/" + name(256)))
        let stable = try XCTUnwrap(original.identities?.identity(at: root.path + "/" + name(4097)))
        seed.stop()
        // Half the real files have changed before the reference scan begins.
        for i in stride(from: 0, to: count, by: 2) { try write(name(i), 17 + i % 13) }
        let scanned = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var hooks = ResidentTestHooks()
        hooks.suppressNativeEvents = true
        hooks.changeCaptureBudget = ChangePathBudget(paths: 8, utf8Bytes: 4096)
        let planLock = NSLock(); var coordinatePasses = 0; var recordPasses = 0; var incrementalSpills = 0
        hooks.incrementalCoordinatePlanChosen = { used in
            if used { planLock.lock(); incrementalSpills += 1; planLock.unlock() }
        }
        hooks.reconciliationPlanChosen = { coordinate in
            if coordinate { planLock.lock(); coordinatePasses += 1; planLock.unlock() }
        }
        hooks.recordReconciliationPlanChosen = { selected in
            if selected { planLock.lock(); recordPasses += 1; planLock.unlock() }
        }
        hooks.backgroundScanned = { scanned.signal(); _ = release.wait(timeout: .now() + 60) }
        let resident = try ResidentIndex(store: store, root: root.path, limit: limit, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks, forceReconcile: true)
        defer { release.signal(); resident.stop() }
        XCTAssertEqual(scanned.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(resident.status().reconciling, true)
        let pinned = try resident.view().0
        // Mutate after the scan has captured its immutable generation.
        try write("late/新建.txt", 71)
        try manager.removeItem(at: root.appendingPathComponent(name(3)))
        try manager.moveItem(at: root.appendingPathComponent("group-1"),
                             to: root.appendingPathComponent("renamed-1"))
        try write(name(4), 313)
        resident.receive(["late", name(3), "group-1", "renamed-1", name(4)].map {
            FileEvent(path: root.path + "/" + $0, flags: 0)
        })
        try wait {
            let view = try resident.view().0
            let added = try view.query(SearchRequest(literal: "新建.txt")).totalCount
            let removed = try view.query(SearchRequest(literal: "文档-é-3.txt")).totalCount
            return resident.status().incrementalBatches > 0 &&
                view.path(for: moved) == root.path + "/renamed-1/文档-é-256.txt" &&
                added == 1 && removed == 0
        }
        XCTAssertEqual(resident.status().reconciling, true)
        XCTAssertEqual(resident.status().durableEventID, 0, "unfinished repair cannot publish a resumable cursor")
        release.signal()
        try wait { resident.status().fullScans == 1 && resident.status().reconciling == false }
        XCTAssertNil(resident.status().lastError)
        planLock.lock(); let chosen = coordinatePasses; planLock.unlock()
        XCTAssertGreaterThan(chosen, 0, "this real-file test must actually select the coordinate plan")
        planLock.lock(); let recordChosen = recordPasses; planLock.unlock()
        XCTAssertEqual(recordChosen, 0, "late structural changes must use the complete comparison")
        planLock.lock(); let spilled = incrementalSpills; planLock.unlock()
        XCTAssertGreaterThan(spilled, 0, "the late directory move must exceed the test path budget")
        let actual = try resident.view().0
        let full = try DirectoryIndexer.scan(root: root.path, excluding: db.path, limit: limit,
                                             strict: true, token: SnapshotToken())
        let expected = IncrementalTree(full, storage: db.path)
        XCTAssertEqual(actual.count, expected.entries.count)
        for row in 0..<actual.count {
            XCTAssertEqual(actual.metadata(at: row), expected.entries[actual.path(at: row)]?.metadata)
        }
        XCTAssertEqual(actual.path(for: moved), root.path + "/renamed-1/文档-é-256.txt")
        XCTAssertEqual(actual.path(for: stable), root.path + "/" + name(4097))
        XCTAssertEqual(pinned.path(for: moved), root.path + "/" + name(256))
        XCTAssertEqual(original.path(for: moved), root.path + "/" + name(256))
        resident.stop()
        let durable = try store.loadTree()
        XCTAssertEqual(durable.tree.entries, expected.entries)
        XCTAssertEqual(durable.mappedSnapshot?.path(for: moved), actual.path(for: moved))
        XCTAssertEqual(durable.mappedSnapshot?.path(for: stable), actual.path(for: stable))
    }

    func testQuiescentRealMetadataReconciliationUsesRecordHintAndKeepsDurableIDs() throws {
        let manager = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/anyfile-record-hint-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), db = base.appendingPathComponent("index")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let count = 4096, store = PersistentIndexStore(directory: db)
        func name(_ i: Int) -> String { "文件-é-\(i).txt" }
        for i in 0..<count { try Data([1]).write(to: root.appendingPathComponent(name(i))) }
        let seed = try ResidentIndex(store: store, root: root.path, limit: 20000)
        let held = try seed.view().0
        let stable = try XCTUnwrap(held.identities?.identity(at: root.path + "/" + name(2)))
        let originalPath = try XCTUnwrap(held.path(for: stable))
        XCTAssertEqual(held.entry(atPath: originalPath)?.metadata.size, 1)
        seed.stop()
        for i in stride(from: 0, to: count, by: 2) {
            try Data(repeating: 2, count: 17).write(to: root.appendingPathComponent(name(i)))
        }
        var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
        let lock = NSLock(); var recordPasses = 0
        hooks.recordReconciliationPlanChosen = { selected in
            if selected { lock.lock(); recordPasses += 1; lock.unlock() }
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 20000, strict: false,
            reconcileSeconds: 300, backgroundStartup: true, hooks: hooks, forceReconcile: true)
        defer { resident.stop() }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline && (resident.status().fullScans == 0 || resident.status().reconciling == true) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(resident.status().fullScans, 1); XCTAssertEqual(resident.status().reconciling, false)
        XCTAssertNil(resident.status().lastError)
        lock.lock(); let selected = recordPasses; lock.unlock()
        XCTAssertGreaterThan(selected, 0, "the actual ResidentIndex producer must use the record route")
        let actual = try resident.view().0
        XCTAssertEqual(actual.count, count)
        XCTAssertEqual(actual.path(for: stable), held.path(for: stable))
        for row in 0..<actual.count {
            let path = actual.path(at: row)
            let text = String(path.dropFirst(root.path.count + 1)).dropFirst("文件-é-".count).dropLast(4)
            let i = try XCTUnwrap(Int(text))
            XCTAssertEqual(actual.metadata(at: row).size, i % 2 == 0 ? 17 : 1)
        }
        resident.stop()
        let durable = try store.loadTree()
        XCTAssertEqual(durable.mappedSnapshot?.path(for: stable), actual.path(for: stable))
        XCTAssertEqual(durable.tree.entries[root.path + "/" + name(2)]?.metadata.size, 17)
        XCTAssertEqual(held.entry(atPath: originalPath)?.metadata.size, 1)
        for row in 0..<held.count { XCTAssertEqual(held.metadata(at: row).size, 1) }
    }
}
