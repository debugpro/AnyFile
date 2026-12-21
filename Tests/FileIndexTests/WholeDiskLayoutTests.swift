import XCTest
import SearchCore
@testable import FileIndex

final class WholeDiskLayoutTests: XCTestCase {
    func testFirmlinkAliasesDoNotDiscardDataOnlyPathsOrPrefixNeighbours() {
        let aliases = WholeDiskLayout.parse("/Users\tUsers\n/private\tprivate\n/Volumes\tVolumes\n/invalid\t../bad\n")
        XCTAssertEqual(aliases.count, 3)
        XCTAssertEqual(WholeDiskLayout.logicalPath("/System/Volumes/Data/Users/a/file.txt", aliases: aliases), "/Users/a/file.txt")
        XCTAssertEqual(WholeDiskLayout.logicalPath("/System/Volumes/Data/private/tmp/a", aliases: aliases), "/private/tmp/a")
        XCTAssertEqual(WholeDiskLayout.logicalPath("/System/Volumes/Data/Users-other/file", aliases: aliases), "/System/Volumes/Data/Users-other/file")
        XCTAssertEqual(WholeDiskLayout.logicalPath("/System/Volumes/Data/.hidden-only/file", aliases: aliases), "/System/Volumes/Data/.hidden-only/file")
        XCTAssertEqual(WholeDiskLayout.logicalPath("/Volumes/External/file.txt", aliases: aliases), "/Volumes/External/file.txt")
    }

    func testExcludedSubtreesStayExcludedDuringIncrementalAncestorScan() throws {
        let base = URL(fileURLWithPath: "/private/tmp/em-layout-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), hidden = root.appendingPathComponent("parent/physical-alias")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data("duplicate".utf8).write(to: hidden.appendingPathComponent("excluded.txt"))
        try Data("visible".utf8).write(to: root.appendingPathComponent("parent/visible.txt"))
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: base.appendingPathComponent("index").path,
            limit: 100, strict: true, token: SnapshotToken(), additionalExclusions: [hidden.path])
        var tree = IncrementalTree(scan, storage: base.appendingPathComponent("index").path)
        XCTAssertEqual(tree.entries.count, 2)
        XCTAssertNil(tree.normalizedEventPath(hidden.appendingPathComponent("excluded.txt").path))
        try Data("new".utf8).write(to: root.appendingPathComponent("parent/new.txt"))
        _ = try tree.refresh(paths: [root.appendingPathComponent("parent").path], limit: 100)
        XCTAssertEqual(tree.entries.count, 3)
        XCTAssertNil(tree.entries[hidden.path])
        XCTAssertNil(tree.entries[hidden.appendingPathComponent("excluded.txt").path])
    }

    func testInternalSystemHelperVolumesAreExcludedWhileKeepingDataAndUserVolumes() {
        let excluded = WholeDiskLayout.exclusions
        for helper in [
            "/System/Volumes/Update",
            "/System/Volumes/Update/mnt1",
            "/System/Volumes/Update/SFR/mnt1",
            "/System/Volumes/VM/swapfile0",
            "/System/Volumes/Preboot",
            "/System/Volumes/Recovery",
            "/System/Volumes/BaseSystem",
            "/System/Volumes/Hardware",
            "/System/Volumes/iSCPreboot",
            "/System/Volumes/xarts",
            "/System/Volumes/FieldService",
        ] {
            XCTAssertTrue(excluded.contains(where: { inside(helper, $0) }), "expected \(helper) to be excluded")
        }
        // Data-only synthetic.conf targets, external /Volumes mounts, and CoreSimulator mounts remain searchable.
        for retained in [
            "/System/Volumes/Data/nix/store",
            "/Volumes/ExternalSSD/project",
            "/Library/Developer/CoreSimulator/Volumes/iOS_21E213",
        ] {
            XCTAssertFalse(excluded.contains(where: { inside(retained, $0) }), "expected \(retained) to remain searchable")
        }
    }
}
