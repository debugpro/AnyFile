import XCTest
import Foundation
import Darwin
import CoreServices
import SearchCore
@testable import FileIndex

final class DirectoryHistoryTests: XCTestCase {
    var base: URL!, root: URL!, storage: URL!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: "/private/tmp/em-directory-history-" + UUID().uuidString)
        root = base.appendingPathComponent("source"); storage = root.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func put(_ path: String, text: String = "data") throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func scan() throws -> IncrementalTree {
        IncrementalTree(try DirectoryIndexer.scan(root: root.path, excluding: storage.path,
            limit: 5000, strict: true, token: SnapshotToken()), storage: storage.path)
    }
    private func assertMatchesScan(_ tree: IncrementalTree, file: StaticString = #filePath, line: UInt = #line) throws {
        let reference = try scan().entries
        XCTAssertEqual(Set(tree.entries.keys), Set(reference.keys), file: file, line: line)
        for (path, entry) in reference {
            XCTAssertTrue(observedEqual(tree.entries[path], entry), "Entry mismatch: \(path)", file: file, line: line)
        }
    }
    func testPathContainmentUsesSlashBoundaryEvenBeforeCombiningScalars() {
        XCTAssertTrue(inside("/fixture/\u{301}file", "/fixture"))
        XCTAssertTrue(inside("/\u{301}file", "/"))
        XCTAssertTrue(inside("/fixture/e\u{301}/file", "/fixture/é"))
        XCTAssertFalse(inside("/fixture-other/file", "/fixture"))
        XCTAssertFalse(inside("/fixture\u{301}/file", "/fixture"))
    }
    func testParentHistoryRepairsMissingSourcesWithoutScanningUnchangedSubtrees() throws {
        for i in 0..<1000 { try put("stable/file-\(i)") }
        try put("folder/nested/keep.txt"); try put("remove.txt"); try put("index/ignored")
        var tree = try scan(); let held = tree
        let identities = try EntryIdentities(pages: PagedFileIndexSnapshot.build(tree), entries: tree.entries)
        let childID = try XCTUnwrap(identities.identity(at: root.path + "/folder/nested/keep.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder"), to: root.appendingPathComponent("renamed"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("remove.txt"))
        try put("新增/samplefolder123.txt")
        // Model the actual fast-reopen failure: no source rename/delete file events.
        let inspected = try tree.refresh(paths: [root.path + "/renamed", root.path + "/新增"], limit: 5000,
            shallowDirectories: [root.path])
        XCTAssertLessThan(inspected, 30, "Unchanged 1000-file subtree must remain unvisited")
        try assertMatchesScan(tree)
        XCTAssertNil(tree.entries[root.path], "The watched root is not an indexed row")
        XCTAssertNil(tree.entries[storage.path])
        let updated = try identities.applying(DeltaSegment.changes(in: tree, paths: tree.changedPaths),
            root: root.path, entries: tree.entries)
        XCTAssertEqual(updated.path(for: childID), root.path + "/renamed/nested/keep.txt")
        XCTAssertEqual(tree.relocatedSubtrees, 1)
        XCTAssertNotNil(held.entries[root.path + "/folder/nested/keep.txt"])
        XCTAssertNotNil(held.entries[root.path + "/remove.txt"])
        XCTAssertNil(held.entries[root.path + "/renamed"])
        _ = try tree.refresh(paths: [], limit: 5000, shallowDirectories: [root.path])
        XCTAssertTrue(tree.changedPaths.isEmpty)
        try put("renamed/nested/later")
        _ = try tree.refresh(paths: [], limit: 5000, shallowDirectories: [root.path + "/renamed/nested"])
        try assertMatchesScan(tree)
    }
    func testShallowTypeReplacementUnicodeSymlinksAndDeletedDirectories() throws {
        try put("old/child"); try put("type/child"); try put("stable/child")
        var tree = try scan()
        try FileManager.default.removeItem(at: root.appendingPathComponent("old"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("type"))
        try FileManager.default.createSymbolicLink(atPath: root.path + "/type", withDestinationPath: "stable")
        try put("\u{301}组合/file"); try put("é.txt"); try put("stable/new")
        _ = try tree.refresh(paths: [], limit: 5000,
            shallowDirectories: [root.path, root.path + "/old", root.path + "/stable"])
        try assertMatchesScan(tree)
        XCTAssertNil(tree.entries[root.path + "/type/child"])
        XCTAssertNotNil(tree.entries[root.path + "/\u{301}组合/file"])
    }
    func testUnreadableShallowDirectoryPreservesChildrenAndReportsCoverage() throws {
        try put("protected/keep"); try put("accessible/keep")
        var tree = try scan(); let previous = tree.entries
        let path = root.path + "/protected"
        XCTAssertEqual(chmod(path, 0), 0)
        defer { _ = chmod(path, 0o755) }
        guard access(path, R_OK | X_OK) != 0 else { throw XCTSkip("Process can bypass fixture permissions") }
        _ = try tree.refresh(paths: [], limit: 5000, bestEffort: true, shallowDirectories: [path])
        XCTAssertEqual(tree.entries[path + "/keep"], previous[path + "/keep"])
        XCTAssertEqual(tree.entries.count, previous.count)
        XCTAssertTrue(tree.coverage.isPartial)
        XCTAssertTrue(tree.coverage.samples.contains { $0.path == path })
        XCTAssertEqual(chmod(path, 0o755), 0)
        _ = try tree.refresh(paths: [], limit: 5000, bestEffort: true, shallowDirectories: [path])
        XCTAssertFalse(tree.coverage.isPartial)
        try assertMatchesScan(tree)
    }
    func testDirectoryHistoryNeverWeakensRecursiveOrDroppedFlags() {
        let ordinary = FileEvent(path: "/fixture", flags: 0, directoryHistory: true)
        XCTAssertTrue(ordinary.scansChildrenOnly)
        XCTAssertFalse(FileEvent(path: "/fixture", flags: 0).scansChildrenOnly)
        let recursive = FileEvent(path: "/fixture", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), directoryHistory: true)
        XCTAssertFalse(recursive.scansChildrenOnly)
        let dropped = FileEvent(path: "/fixture", flags: UInt32(kFSEventStreamEventFlagKernelDropped), directoryHistory: true)
        XCTAssertTrue(dropped.requiresFullScan)
        XCTAssertFalse(dropped.scansChildrenOnly)
        let directory = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated)
        XCTAssertTrue(FileEvent(path: "/fixture", flags: directory).scansRootChildrenOnly)
        XCTAssertFalse(FileEvent(path: "/fixture", flags: 0).scansRootChildrenOnly)
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagItemRenamed, kFSEventStreamEventFlagItemRemoved,
                     kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagEventIdsWrapped,
                     kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount] {
            XCTAssertFalse(FileEvent(path: "/fixture", flags: directory | UInt32(flag)).scansRootChildrenOnly)
        }
    }
    func testDirectoryHistoryClipsAncestorsButRejectsSiblingsAndPrefixCollisions() throws {
        let observed = try RootBinding.capture(root.path)
        let binding = RootBinding(root: "/fixture/é/\u{301}root", device: observed.device,
            volumeUUID: observed.volumeUUID, journalUUID: observed.journalUUID,
            mount: "/Volumes/Disk", relativeRoot: "folder/é/\u{301}root", object: observed.object)
        for ancestor in ["folder/", "folder/é/", "/folder/é/", "/Volumes/Disk/folder/é/",
                         "/Volumes/Disk/", "/fixture/é/", "/fixture/", "/"] {
            XCTAssertEqual(binding.directoryHistoryPath(ancestor), binding.root, ancestor)
            XCTAssertNil(binding.logicalPath(ancestor), "Only directory history accepts ancestors: \(ancestor)")
        }
        for unrelated in ["folder/é/sibling/", "folder/é-more/", "folder-more/", "/fixture-other/",
                          "/Volumes/Disk-other/", "/unrelated/"] {
            XCTAssertNil(binding.directoryHistoryPath(unrelated), unrelated)
        }
        let descendant = "folder/é/\u{301}root/child"
        XCTAssertEqual(binding.directoryHistoryPath(descendant), binding.root + "/child")
    }
    func testResidentRoutesShallowRootWithoutSweepButHonorsRecursiveRoot() throws {
        try exerciseRootEvent(FileEvent(path: root.path, flags: 0, directoryHistory: true))
    }
    func testResidentRoutesTypedRootWithoutSweepAndPreservesOfflineMoves() throws {
        try exerciseRootEvent(FileEvent(path: root.path,
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated)))
    }
    private func exerciseRootEvent(_ event: FileEvent) throws {
        for i in 0..<100 { try put("stable/file-\(i)") }
        try put("old/child"); try put("removed")
        var hooks = ResidentTestHooks(); hooks.forceVolumeEvents = true; hooks.suppressNativeEvents = true
        let store = PersistentIndexStore(directory: storage)
        let resident = try ResidentIndex(store: store, root: root.path, limit: 5000, strict: true,
            reconcileSeconds: 300, backgroundStartup: false, hooks: hooks, forceReconcile: true)
        defer { resident.stop() }
        let held = try resident.view().0
        let childID = try XCTUnwrap(held.identities?.identity(at: root.path + "/old/child"))
        let scans = resident.status().fullScans
        try FileManager.default.moveItem(at: root.appendingPathComponent("old"), to: root.appendingPathComponent("new"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("removed"))
        resident.receive([event])
        let deadline = Date().addingTimeInterval(5)
        while resident.status().incrementalBatches == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertGreaterThan(resident.status().incrementalBatches, 0)
        XCTAssertNil(resident.status().lastError)
        XCTAssertEqual(resident.status().fullScans, scans)
        XCTAssertLessThan(resident.status().lastInspectedEntries, 20)
        XCTAssertEqual(try store.loadTree().tree.entries, try scan().entries)
        XCTAssertEqual(try resident.view().0.identities?.path(for: childID), root.path + "/new/child")
        XCTAssertEqual(held.identities?.path(for: childID), root.path + "/old/child")
        resident.receive([FileEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), directoryHistory: true)])
        let repairDeadline = Date().addingTimeInterval(5)
        while resident.status().fullScans == scans && Date() < repairDeadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertGreaterThan(resident.status().fullScans, scans)
        XCTAssertEqual(try store.loadTree().tree.entries, try scan().entries)
    }
}
