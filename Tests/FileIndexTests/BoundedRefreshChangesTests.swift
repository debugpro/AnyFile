import XCTest
import Foundation
import CoreServices
import SearchCore
@testable import FileIndex

/// Owned real files with independent fresh-scan and original unbounded oracles.
/// Resident delivery is injected deterministically; this is not OS event latency.
final class BoundedRefreshChangesTests: XCTestCase {
    private func order(_ lease: BrowseResult) -> [Data] {
        lease.rows.map { address in
            Data(lease.snapshot.pages[Int(address >> 32)].paths[Int(address & 0xffffffff)].utf8)
        }
    }
    private struct Fixture {
        let base: URL, root: URL, db: URL
        var scope: URL { root.appendingPathComponent("scope") }
    }
    private func withFixture(_ body: (Fixture, IncrementalTree) throws -> Void) throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/anyfile-bounded-refresh-" + UUID().uuidString)
        let f = Fixture(base: base, root: base.appendingPathComponent("source"), db: base.appendingPathComponent("index"))
        try fm.createDirectory(at: f.scope, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        for i in 0..<512 {
            try Data([1]).write(to: f.scope.appendingPathComponent("文档-é-\(i).txt"))
        }
        try Data([9]).write(to: f.root.appendingPathComponent("outside.txt"))
        let scan = try DirectoryIndexer.scan(root: f.root.path, excluding: f.db.path, limit: 10000,
            strict: true, token: SnapshotToken())
        try body(f, IncrementalTree(scan, storage: f.db.path))
    }
    private func compare(_ before: IncrementalTree, fixture: Fixture, paths: Set<String>,
                         budget: ChangePathBudget, spilled: Bool, fresh: Bool = true,
                         bestEffort: Bool = false) throws -> IncrementalTree {
        var original = before, bounded = before
        _ = try original.refresh(paths: paths, limit: 10000, bestEffort: bestEffort)
        _ = try bounded.refresh(paths: paths, limit: 10000, bestEffort: bestEffort, changeBudget: budget)
        XCTAssertEqual(bounded.entries, original.entries)
        XCTAssertEqual(bounded.coverage, original.coverage)
        XCTAssertEqual(bounded.relocatedSubtrees, original.relocatedSubtrees)
        XCTAssertEqual(bounded.requiresCoordinateChanges, spilled)
        XCTAssertLessThanOrEqual(bounded.changedPaths.count, budget.paths)
        XCTAssertLessThanOrEqual(bounded.capturedChangePathBytes, budget.utf8Bytes)
        if spilled { XCTAssertTrue(bounded.changedPaths.isEmpty) }
        let batch = try ReconciliationDeltaBatch.incremental(from: before, to: bounded)
        if case .coordinates = batch { XCTAssertTrue(spilled) }
        else { XCTAssertFalse(spilled) }
        let oracle = DeltaSegment.reconciliationChanges(from: before, to: bounded,
            touching: Set(before.entries.keys).union(bounded.entries.keys))
        XCTAssertEqual(batch.count, oracle.count)
        for (actual, expected) in zip(batch, oracle) {
            XCTAssertEqual(Data(actual.relativePath.utf8), Data(expected.relativePath.utf8))
            XCTAssertTrue(observedEqual(actual.entry, expected.entry))
        }
        // The reconciliation producer must also honor a spill when its original
        // scan density would have selected the path route.
        let replay = try ReconciliationDeltaBatch.make(from: before, to: bounded, previous: nil,
            coordinatePlan: false, touching: bounded.changedPaths)
        XCTAssertEqual(replay.count, oracle.count)
        for (actual, expected) in zip(replay, oracle) {
            XCTAssertEqual(Data(actual.relativePath.utf8), Data(expected.relativePath.utf8))
            XCTAssertTrue(observedEqual(actual.entry, expected.entry))
        }
        if fresh {
            let scan = try DirectoryIndexer.scan(root: fixture.root.path, excluding: fixture.db.path,
                limit: 10000, strict: true, token: SnapshotToken())
            XCTAssertEqual(bounded.entries, IncrementalTree(scan, storage: fixture.db.path).entries)
        }
        return bounded
    }
    func testDirectoryCreationDeletionMoveAndTypeReplacementKeepEveryChange() throws {
        for scenario in ["create", "delete", "move", "replace"] {
            try withFixture { f, before in
                let fm = FileManager.default
                var events: Set<String> = [f.scope.path]
                switch scenario {
                case "create":
                    for i in 0..<64 { try Data([3, 3]).write(to: f.scope.appendingPathComponent("new-\(i).txt")) }
                case "delete": try fm.removeItem(at: f.scope)
                case "move":
                    let destination = f.root.appendingPathComponent("renamed")
                    try fm.moveItem(at: f.scope, to: destination); events.insert(destination.path)
                default:
                    try fm.removeItem(at: f.scope)
                    try Data([4, 4, 4]).write(to: f.scope)
                }
                let result = try compare(before, fixture: f, paths: events,
                    budget: ChangePathBudget(paths: 8, utf8Bytes: 4096), spilled: true)
                if scenario == "move" { XCTAssertEqual(result.relocatedSubtrees, 1) }
                XCTAssertEqual(before.entries.count, 514, "the held old tree must remain unchanged")
            }
        }
    }
    func testMetadataBelowBudgetKeepsPathRouteAndDenseMetadataSpills() throws {
        try withFixture { f, before in
            let first = try XCTUnwrap(before.entries.keys.first {
                ($0 as NSString).lastPathComponent == "文档-é-1.txt"
            })
            try Data(repeating: 2, count: 17).write(to: URL(fileURLWithPath: first))
            _ = try compare(before, fixture: f, paths: [first],
                budget: ChangePathBudget(paths: 8, utf8Bytes: 4096), spilled: false)
            for i in 2..<34 {
                try Data(repeating: 3, count: 31).write(to: f.scope.appendingPathComponent("文档-é-\(i).txt"))
            }
            _ = try compare(before, fixture: f, paths: [f.scope.path],
                budget: ChangePathBudget(paths: 8, utf8Bytes: 4096), spilled: true)
            XCTAssertEqual(before.entries[first]?.metadata.size, 1)
        }
    }
    func testByteBudgetCanSpillBeforePathCountBudget() throws {
        try withFixture { f, before in
            for i in 0..<8 { try Data([2]).write(to: f.scope.appendingPathComponent("new-long-中文-\(i).txt")) }
            _ = try compare(before, fixture: f, paths: [f.scope.path],
                budget: ChangePathBudget(paths: 1000, utf8Bytes: 128), spilled: true)
        }
    }
    func testLowDensityReferenceScanSpillUsesVerifiedRecordsAndMatchesFreshScan() throws {
        try withFixture { f, before in
            let date = Date(), token = SnapshotToken()
            let manifest = IndexManifest(formatVersion: 1, token: token, root: before.root,
                startedAt: date, completedAt: date, entryCount: before.entries.count, coverage: before.coverage,
                segment: "fixture.emseg", segmentBytes: 40, normalization: "NFC-lowercase-NFC-v1")
            let initial = try PagedFileIndexSnapshot.initial(manifest: manifest, tree: before)
            let pages = try initial.pages.map { try $0.rebinding(to: before.entries) }
            let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: pages,
                memoryUpdate: initial.memoryUpdate, identities: initial.identities)
            for i in 0..<32 {
                try Data(repeating: 3, count: 17).write(to: f.scope.appendingPathComponent("文档-é-\(i).txt"))
            }
            let reference = try DirectoryIndexer.referencedScan(root: f.root.path, excluding: f.db.path,
                limit: 10000, strict: true, reference: before.entries)
            let scan = DirectoryScan.referenced(reference)
            XCTAssertFalse(ReconciliationDeltaBatch.prefersCoordinates(scan, previousCount: before.entries.count))
            let next = try IncrementalTree(reconciling: scan, previous: before, captureChangedPaths: true,
                changeBudget: ChangePathBudget(paths: 8, utf8Bytes: 4096))
            XCTAssertTrue(next.requiresCoordinateChanges); XCTAssertTrue(next.changedPaths.isEmpty)
            let batch = try ReconciliationDeltaBatch.make(from: before, to: next, previous: snapshot,
                coordinatePlan: false, touching: next.changedPaths)
            XCTAssertTrue(batch.usedRecordHint, "a low-density spill must use the verified record selector")
            let oracle = DeltaSegment.reconciliationChanges(from: before, to: next,
                touching: Set(before.entries.keys).union(next.entries.keys))
            XCTAssertEqual(batch.count, 32); XCTAssertEqual(batch.count, oracle.count)
            for (actual, expected) in zip(batch, oracle) {
                XCTAssertEqual(Data(actual.relativePath.utf8), Data(expected.relativePath.utf8))
                XCTAssertTrue(observedEqual(actual.entry, expected.entry))
            }
            let full = try DirectoryIndexer.scan(root: f.root.path, excluding: f.db.path, limit: 10000,
                strict: true, token: SnapshotToken())
            XCTAssertEqual(next.entries, IncrementalTree(full, storage: f.db.path).entries)
        }
    }
    func testNoOpRefreshAndDiscardDoNotRetainComparisonState() throws {
        try withFixture { f, before in
            let outside = f.root.appendingPathComponent("outside.txt")
            let budget = ChangePathBudget(paths: 1, utf8Bytes: 1)
            _ = try compare(before, fixture: f, paths: [outside.path], budget: budget, spilled: false)
            try Data([3, 3]).write(to: outside)
            var next = try compare(before, fixture: f, paths: [outside.path], budget: budget, spilled: true)
            next.discardCommittedChanges()
            XCTAssertFalse(next.requiresCoordinateChanges); XCTAssertTrue(next.changedPaths.isEmpty)
            XCTAssertEqual(next.capturedChangePathBytes, 0)
            _ = try compare(next, fixture: f, paths: [outside.path], budget: budget, spilled: false)
        }
    }
    func testUnavailableDirectoryPreservesPreviouslyKnownChildrenAfterSpill() throws {
        try withFixture { f, before in
            let fm = FileManager.default
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: f.scope.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.scope.path) }
            let next = try compare(before, fixture: f, paths: [f.scope.path],
                budget: ChangePathBudget(paths: 1, utf8Bytes: 1), spilled: true,
                fresh: false, bestEffort: true)
            XCTAssertEqual(next.entries.count, before.entries.count)
            XCTAssertTrue(next.coverage.isPartial)
        }
    }
    func testResidentActuallyUsesSpillRouteKeepsOldQueriesAndRestoresDurably() throws {
        try withFixture { f, _ in
            let store = PersistentIndexStore(directory: f.db)
            var hooks = ResidentTestHooks(); hooks.suppressNativeEvents = true
            hooks.changeCaptureBudget = ChangePathBudget(paths: 8, utf8Bytes: 4096)
            let lock = NSLock(); var selected = 0
            hooks.incrementalCoordinatePlanChosen = { used in
                if used { lock.lock(); selected += 1; lock.unlock() }
            }
            let resident = try ResidentIndex(store: store, root: f.root.path, limit: 10000,
                strict: true, reconcileSeconds: 300, backgroundStartup: false, hooks: hooks)
            defer { resident.stop() }
            let held = try resident.view().0
            let leases = try [BrowseSort.name, .path].map {
                try BrowseResult(snapshot: held, status: ResidentStatus(), query: "", sort: $0,
                    ascending: true, selection: nil, cancellation: CancellationToken())
            }
            let oldOrders = leases.map(order)
            let oldPath = try XCTUnwrap((0..<held.count).map { held.path(at: $0) }.first {
                ($0 as NSString).lastPathComponent == "文档-é-1.txt"
            })
            let stable = try XCTUnwrap(held.identities?.identity(at: oldPath))
            for i in 0..<64 { try Data([2, 2]).write(to: f.scope.appendingPathComponent("new-\(i).txt")) }
            resident.receive([FileEvent(path: f.scope.path, flags: 0)])
            let deadline = Date().addingTimeInterval(30)
            while resident.status().incrementalBatches == 0 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTAssertGreaterThan(resident.status().incrementalBatches, 0)
            XCTAssertNil(resident.status().lastError)
            lock.lock(); let choices = selected; lock.unlock()
            XCTAssertGreaterThan(choices, 0, "the actual resident producer must use complete comparison")
            let current = try resident.view().0
            XCTAssertEqual(current.count, held.count + 64)
            XCTAssertEqual(current.path(for: stable), oldPath)
            for (lease, paths) in zip(leases, oldOrders) {
                XCTAssertEqual(order(lease), paths)
            }
            resident.stop()
            let durable = try store.loadTree()
            let fresh = try DirectoryIndexer.scan(root: f.root.path, excluding: f.db.path, limit: 10000,
                strict: true, token: SnapshotToken())
            XCTAssertEqual(durable.tree.entries, IncrementalTree(fresh, storage: f.db.path).entries)
            XCTAssertEqual(durable.mappedSnapshot?.path(for: stable), oldPath)
            XCTAssertEqual(held.count, 514)
        }
    }
}
