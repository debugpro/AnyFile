import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class PreservedReconcileTests: XCTestCase {
    private var base: URL!, root: URL!, store: PersistentIndexStore!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("af-preserved-" + UUID().uuidString)
        root = base.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resolved = try XCTUnwrap(realpath(root.path, nil))
        root = URL(fileURLWithPath: String(cString: resolved)); free(resolved)
        store = PersistentIndexStore(directory: base.appendingPathComponent("index"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func put(_ name: String, _ text: String = "data") throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testForEachSubtreePresentNodeMatchesMappedBaseAndOverlays() throws {
        for i in 0..<40 { try put("keep/sub-\(i % 4)/item-\(i).txt") }
        for i in 0..<20 { try put("other/file-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000, strict: true, token: writer.nextToken())
        let source = try CanonicalMappedBaseSource(initial: scan)
        let loaded = try writer.commitMapped(source: source, root: root.path, coverage: scan.coverage, startedAt: scan.startedAt, recovery: nil)
        var table = loaded.tree.entries

        let keepPath = root.path + "/keep"
        let keepRoot = try XCTUnwrap(table.localNode(at: keepPath)).advanced(by: 0)
        // Untouched mapped base traversal
        var visitedBase = Set<UInt32>()
        table.forEachSubtreePresentNode(at: UInt32(keepRoot)) { visitedBase.insert($0) }
        XCTAssertEqual(visitedBase.count, 45) // keep + 4 sub dirs + 40 files

        // Now mutate inside keep: add 2 files, remove 3 files, remove one subdir
        let sampleEntry = try XCTUnwrap(table.entry(atNode: UInt64(visitedBase.first!)))
        table[keepPath + "/sub-0/added-a.txt"] = TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: 9001, size: 1, modificationSeconds: 1, modificationNanoseconds: 0, mode: 0o100644), observation: nil)
        table[keepPath + "/added-top.txt"] = sampleEntry
        table[keepPath + "/sub-1/item-1.txt"] = nil
        table[keepPath + "/sub-1/item-5.txt"] = nil
        table[keepPath + "/sub-2/item-2.txt"] = nil

        var visitedMutated = Set<UInt32>()
        table.forEachSubtreePresentNode(at: UInt32(keepRoot)) { visitedMutated.insert($0) }
        var expected = Set<UInt32>()
        table.forEachPresentNode { id in
            if let p = table.path(atNode: UInt64(id)), inside(p, keepPath) { expected.insert(id) }
        }
        XCTAssertEqual(visitedMutated, expected)
        XCTAssertEqual(table.subtreePresentCount(at: UInt32(keepRoot)), expected.count)
    }

    func testIncrementalTreeReconcilingWithPreservedSubtreesKeepsIDsAndAppliesOutsideEdits() throws {
        for i in 0..<30 { try put("immutable/nested/f-\(i).txt") }
        for i in 0..<10 { try put("mutable/m-\(i).txt") }
        let writer = try IndexWriter(directory: store.directory)
        let initialScan = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000, strict: true, token: writer.nextToken())
        let source = try CanonicalMappedBaseSource(initial: initialScan)
        let loaded = try writer.commitMapped(source: source, root: root.path, coverage: initialScan.coverage, startedAt: initialScan.startedAt, recovery: nil)
        let prior = loaded.tree
        let priorSnap = try XCTUnwrap(loaded.mappedSnapshot)
        let immutablePath = root.path + "/immutable"
        let sampleImmutableFile = immutablePath + "/nested/f-7.txt"
        let originalImmutableID = try XCTUnwrap(priorSnap.identities?.identity(at: sampleImmutableFile))

        // 1. Unchanged scan with preserved subtree produces empty delta and preserves coverage/exclusions.
        let unchangedRef = try DirectoryIndexer.referencedScan(root: root.path, excluding: writer.storage,
            limit: 1000, strict: true, reference: prior.entries, additionalExclusions: [immutablePath])
        XCTAssertEqual(unchangedRef.summary.count, 11) // mutable + 10 files (immutable skipped!)
        XCTAssertFalse(ReconciliationDeltaBatch.prefersCoordinates(.referenced(unchangedRef),
            previousCount: prior.entries.count, preservedCount: 32))
        let unchangedTree = try IncrementalTree(reconciling: .referenced(unchangedRef), previous: prior,
            captureChangedPaths: true, preservedSubtrees: [immutablePath], preservedNodeCount: 32)
        XCTAssertEqual(unchangedTree.entries.count, prior.entries.count)
        XCTAssertFalse(unchangedTree.coverage.excludedPaths.contains(immutablePath))
        XCTAssertEqual(unchangedTree.coverage, prior.coverage)
        let unchangedDelta = try ReconciliationDeltaBatch.make(from: prior, to: unchangedTree,
            previous: priorSnap, coordinatePlan: false, touching: unchangedTree.changedPaths)
        XCTAssertTrue(unchangedDelta.isEmpty)

        // 2. Edit outside preserved subtree: add one, remove one, modify one.
        try put("mutable/added.txt", "new")
        try FileManager.default.removeItem(at: root.appendingPathComponent("mutable/m-0.txt"))
        try put("mutable/m-1.txt", "modified-content-longer")

        let changedRef = try DirectoryIndexer.referencedScan(root: root.path, excluding: writer.storage,
            limit: 1000, strict: true, reference: prior.entries, additionalExclusions: [immutablePath])
        let changedTree = try IncrementalTree(reconciling: .referenced(changedRef), previous: prior,
            captureChangedPaths: true, preservedSubtrees: [immutablePath], preservedNodeCount: 32)
        XCTAssertEqual(changedTree.entries.count, prior.entries.count)
        XCTAssertNotNil(changedTree.entries[root.path + "/mutable/added.txt"])
        XCTAssertNil(changedTree.entries[root.path + "/mutable/m-0.txt"])
        XCTAssertNotNil(changedTree.entries[sampleImmutableFile])
        let delta = try ReconciliationDeltaBatch.make(from: prior, to: changedTree,
            previous: priorSnap, coordinatePlan: false, touching: changedTree.changedPaths)
        let committed = try writer.commitPaged(previous: priorSnap, replacement: changedTree,
            changes: delta, token: writer.nextToken(), startedAt: Date(), position: nil)
        XCTAssertEqual(committed.identities?.identity(at: sampleImmutableFile), originalImmutableID)
        XCTAssertEqual(committed.count, prior.entries.count)

        // 3. Preserved subtree whose parent vanished from scan must fail reconciliation safely.
        try put("vanishing/child/a.txt")
        let full2 = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage, limit: 1000, strict: true, token: writer.nextToken())
        let tree2 = IncrementalTree(full2, storage: writer.storage)
        try FileManager.default.removeItem(at: root.appendingPathComponent("vanishing"))
        let missingParentScan = try DirectoryIndexer.referencedScan(root: root.path, excluding: writer.storage,
            limit: 1000, strict: true, reference: tree2.entries, additionalExclusions: [root.path + "/vanishing/child"])
        XCTAssertThrowsError(try IncrementalTree(reconciling: .referenced(missingParentScan), previous: tree2,
            preservedSubtrees: [root.path + "/vanishing/child"]))
    }

    func testPreservedReconcilePlanVerifyRejectsInterferenceAndDrift() throws {
        try put("ro/a.txt")
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: store.directory.path, limit: 1000, strict: true, token: SnapshotToken())
        let tree = IncrementalTree(scan, storage: store.directory.path)
        let roPath = root.path + "/ro"
        var currentAccess = try XCTUnwrap(ReadOnlyVolumePolicy.access(roPath))
        let plan = PreservedReconcilePlan.capture(root: root.path, prior: tree,
            validatedReadOnlyMounts: [roPath], limit: 1000,
            captureAccess: { path in path == roPath ? currentAccess : ReadOnlyVolumePolicy.access(path) })
        XCTAssertEqual(plan.paths, [roPath])
        XCTAssertEqual(plan.nodeCount, 2)

        // Unrelated live edits keep verification valid.
        XCTAssertTrue(plan.verify(validatedReadOnlyMounts: [roPath],
            replayedPaths: [root.path + "/other.txt"], shallowDirectories: []))
        // Overlapping live edit invalidates preservation.
        XCTAssertFalse(plan.verify(validatedReadOnlyMounts: [roPath],
            replayedPaths: [roPath + "/a.txt"], shallowDirectories: []))
        // Shallow directory event on parent of preserved mount invalidates preservation.
        XCTAssertFalse(plan.verify(validatedReadOnlyMounts: [roPath],
            replayedPaths: [], shallowDirectories: [root.path]))
        // Dropping read-only validation invalidates preservation.
        XCTAssertFalse(plan.verify(validatedReadOnlyMounts: [],
            replayedPaths: [], shallowDirectories: []))
        // Changing ancestor access metadata invalidates preservation.
        let head = currentAccess[0]
        currentAccess[0] = ReadOnlyVolumePolicy.Access(object: head.object, mode: head.mode,
            owner: head.owner, group: head.group, ctimeSeconds: head.ctimeSeconds + 1, ctimeNanoseconds: head.ctimeNanoseconds)
        XCTAssertFalse(plan.verify(validatedReadOnlyMounts: [roPath],
            replayedPaths: [], shallowDirectories: []))
    }

    func testPreservedReconcilePlanOnRealScaleCloneMeasuresImmutableSavings() throws {
        guard let location = ProcessInfo.processInfo.environment["ANYFILE_READONLY_SCALE_DB"] else {
            throw XCTSkip("opt-in real-scale preserved reconcile measurement")
        }
        let loaded = try PersistentIndexStore(directory: URL(fileURLWithPath: location)).loadTree()
        var prior = loaded.tree
        guard prior.root == "/", prior.entries.count >= 2_000_000 else {
            throw XCTSkip("requires a 2M+ whole-disk index clone")
        }
        // Disk-loaded manifests only retain 20 diagnostic error samples (untrackedErrors > 0).
        // Simulate the in-process post-scan state where all unreadable paths are tracked.
        var trackedCoverage = prior.coverage
        trackedCoverage.errors = trackedCoverage.samples.count
        prior.adoptScanCoverage(ScanSummary(root: prior.root, startedAt: loaded.manifest.startedAt,
            completedAt: loaded.manifest.completedAt, coverage: trackedCoverage,
            count: prior.entries.count, unreadablePaths: trackedCoverage.samples.map(\.path)))
        let scope = try VolumeEventScope.capture(root: "/", storage: location)
        let roPolicy = ReadOnlyVolumePolicy(scope: scope)
        let roCandidates = roPolicy.candidatePaths
        roPolicy.authorize(proven: Set(roCandidates.filter { prior.hasCompleteReadOnlyCoverage($0) }),
            uncertain: Set(roCandidates.filter { prior.hasKnownUncertainty($0) }))

        let began = Date()
        let plan = PreservedReconcilePlan.capture(root: "/", prior: prior,
            validatedReadOnlyMounts: roPolicy.validatedPaths(), limit: 10_000_000)
        let captureMs = Date().timeIntervalSince(began) * 1000

        let markBegan = Date()
        var marked = 0
        for path in plan.paths {
            if let local = prior.entries.localNode(at: path), let node = UInt32(exactly: local) {
                prior.entries.forEachSubtreePresentNode(at: node) { _ in marked += 1 }
            }
        }
        let markMs = Date().timeIntervalSince(markBegan) * 1000
        let pct = Double(plan.nodeCount) * 100.0 / Double(prior.entries.count)
        print(String(format: "PRESERVED_RECONCILE total=%d preserved=%d (%.2f%%) paths=%d ro_mounts=%d sealed=%d capture_ms=%.2f mark_ms=%.2f",
            prior.entries.count, plan.nodeCount, pct, plan.paths.count, plan.readOnlyMounts.count, plan.sealedAccess.count, captureMs, markMs))
        XCTAssertGreaterThan(plan.nodeCount, 500_000)
        XCTAssertEqual(marked, plan.nodeCount)
        XCTAssertTrue(plan.verify(validatedReadOnlyMounts: roPolicy.validatedPaths(),
            replayedPaths: ["/Users/example/tmp.txt"], shallowDirectories: []))
        // Must NEVER preserve any firmlinked writable directory.
        for alias in WholeDiskLayout.aliases {
            XCTAssertFalse(plan.paths.contains(where: { inside(alias.logical, $0) }),
                "firmlink \(alias.logical) must not be inside a preserved subtree")
        }
    }
}
