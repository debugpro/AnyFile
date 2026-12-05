import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class DirectoryIndexerTests: XCTestCase {
    private func base() throws -> URL {
        let result = URL(fileURLWithPath: "/private/tmp/em-native-scan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    private func paths(_ scan: ScannedIndex) -> [String] {
        var result: [String] = []
        for row in 0..<scan.search.count {
            let parent = scan.parents[row]
            XCTAssertTrue(parent == .max || Int(parent) < row)
            result.append((parent == .max ? scan.root : result[Int(parent)]) + "/" + scan.search.name(at: row))
        }
        return result
    }

    func testNativeTraversalMatchesPathsMetadataKindsAndObservations() throws {
        let fm = FileManager.default, base = try base(), root = base.appendingPathComponent("source")
        defer { try? fm.removeItem(at: base) }
        let directories = [".hidden", "empty", "nested/deep", "Example.app/Contents"]
        for name in directories { try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let files = [".hidden/secret", "nested/deep/报告2.txt", "Example.app/Contents/data", "photo.JPEG", ".jpg", "\u{301}name.txt", "cafe\u{301}.txt"]
        for name in files { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data().write(to: outside.appendingPathComponent("must-not-follow"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-loop").path, withDestinationPath: root.path)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-outside").path, withDestinationPath: outside.path)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-broken").path, withDestinationPath: base.appendingPathComponent("missing").path)
        try fm.linkItem(at: root.appendingPathComponent("photo.JPEG"), to: root.appendingPathComponent("hardlink"))
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: base.appendingPathComponent("index").path,
            limit: 1000, strict: true, token: SnapshotToken())
        let actual = paths(scan)
        let reference = fm.enumerator(at: root, includingPropertiesForKeys: [])!.allObjects.compactMap { ($0 as? URL)?.path }
        XCTAssertEqual(Set(actual.map { Array($0.utf8) }), Set(reference.map { Array($0.utf8) }))
        XCTAssertEqual(actual.count, reference.count)
        XCTAssertFalse(scan.coverage.isPartial)
        for (row, path) in actual.enumerated() {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(scan.metadata[row], EntryMetadata(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino,
                size: UInt64(max(0, info.st_size)), modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: UInt32(info.st_mtimespec.tv_nsec), mode: UInt32(info.st_mode)))
            XCTAssertEqual(scan.observations?[row], EntryObservation(info))
            let name = scan.search.name(at: row)
            if name == "photo.JPEG" { XCTAssertEqual(scan.search.kind(at: row), 4) }
            if name == ".jpg" || name == "hardlink" { XCTAssertEqual(scan.search.kind(at: row), 3) }
            if name.hasPrefix("link-") { XCTAssertEqual(scan.search.kind(at: row), 2) }
        }
    }

    func testPruningAndExactCapacityDoNotReportFalsePartialCoverage() throws {
        let fm = FileManager.default, base = try base(), root = base.appendingPathComponent("source")
        let excluded = root.appendingPathComponent("index")
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: excluded.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data().write(to: excluded.appendingPathComponent("nested/ignored.txt"))
        try Data().write(to: root.appendingPathComponent("index-neighbour.txt"))
        try Data().write(to: root.appendingPathComponent("visible.txt"))
        let exact = try DirectoryIndexer.scan(root: root.path, excluding: excluded.path, limit: 2, strict: true, token: SnapshotToken())
        XCTAssertEqual(Set(paths(exact)), Set(["index-neighbour.txt", "visible.txt"].map { root.appendingPathComponent($0).path }))
        XCTAssertFalse(exact.coverage.isPartial)
        let limited = try DirectoryIndexer.scan(root: root.path, excluding: excluded.path, limit: 1, strict: false, token: SnapshotToken())
        XCTAssertEqual(limited.search.count, 1)
        XCTAssertTrue(limited.coverage.reachedLimit)
        XCTAssertEqual(limited.coverage.errors, 0)
        XCTAssertThrowsError(try DirectoryIndexer.scan(root: root.path, excluding: excluded.path, limit: 1, strict: true, token: SnapshotToken()))
    }

    func testUnreadableDirectoryRemainsVisibleAndRootPolicyIsPreserved() throws {
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires unprivileged process") }
        let fm = FileManager.default, base = try base(), root = base.appendingPathComponent("source")
        let blocked = root.appendingPathComponent("blocked"), storage = base.appendingPathComponent("index").path
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data().write(to: blocked.appendingPathComponent("hidden"))
        try Data().write(to: root.appendingPathComponent("visible"))
        defer { chmod(blocked.path, 0o700); try? fm.removeItem(at: base) }
        XCTAssertEqual(chmod(blocked.path, 0), 0)
        let scan = try DirectoryIndexer.scan(root: root.path, excluding: storage, limit: 100, strict: false, token: SnapshotToken())
        XCTAssertEqual(Set(paths(scan)), Set([blocked.path, root.appendingPathComponent("visible").path]))
        XCTAssertEqual(scan.coverage.errors, 1)
        XCTAssertEqual(scan.unreadablePaths, [blocked.path])
        XCTAssertThrowsError(try DirectoryIndexer.scan(root: root.path, excluding: storage, limit: 100, strict: true, token: SnapshotToken()))
        XCTAssertThrowsError(try DirectoryIndexer.scan(root: blocked.path, excluding: storage, limit: 100, strict: false, token: SnapshotToken()))
        let partial = try DirectoryIndexer.scan(root: blocked.path, excluding: storage, limit: 100, strict: false,
            token: SnapshotToken(), allowUnreadableRoot: true)
        XCTAssertEqual(partial.search.count, 0)
        XCTAssertEqual(partial.coverage.errors, 1)
        XCTAssertEqual(partial.unreadablePaths, [blocked.path])
        let pruned = try DirectoryIndexer.scan(root: root.path, excluding: storage, limit: 100, strict: true,
            token: SnapshotToken(), additionalExclusions: [blocked.path])
        XCTAssertEqual(paths(pruned), [root.appendingPathComponent("visible").path])
        XCTAssertFalse(pruned.coverage.isPartial)
    }
}
