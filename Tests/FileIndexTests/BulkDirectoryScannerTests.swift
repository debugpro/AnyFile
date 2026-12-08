import XCTest
import Foundation
import Darwin
import SearchCore
@testable import FileIndex

final class BulkDirectoryScannerTests: XCTestCase {
    private struct Record: Equatable {
        let kind: UInt8
        let metadata: EntryMetadata
        let observation: EntryObservation?
    }

    private func records(_ scan: ScannedIndex) -> [Data: Record] {
        var paths: [String] = [], result: [Data: Record] = [:]
        for row in 0..<scan.search.count {
            let parent = scan.parents[row]
            XCTAssertTrue(parent == .max || Int(parent) < row)
            let prefix = parent == .max ? scan.root : paths[Int(parent)]
            let path = prefix + "/" + scan.search.name(at: row)
            paths.append(path)
            XCTAssertNil(result.updateValue(Record(kind: scan.search.kind(at: row), metadata: scan.metadata[row],
                observation: scan.observations?[row]), forKey: Data(path.utf8)))
        }
        return result
    }

    func testParallelDirectoriesMatchSerialMetadataCoverageLimitsAndCallerFailures() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/em-prefetch-parity-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for parent in 0..<140 {
            let folder = root.appendingPathComponent("folder-\(parent)/nested/empty")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for child in 0..<(parent % 11) {
                try Data([UInt8(child)]).write(to: folder.deletingLastPathComponent().appendingPathComponent("文件\(child)-cafe\u{301}.txt"))
            }
        }
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: root.path)
        let excluded = root.appendingPathComponent("folder-15").path
        let reference = records(try DirectoryIndexer.scan(root: root.path, excluding: excluded,
            limit: 3000, strict: true, token: SnapshotToken(), traversal: .bulkSerial))
        func run(prepared: Bool, limit: Int, strict: Bool, workers: Int, batchSize: Int,
                 consumer: @escaping (String, UInt32, TreeEntry) throws -> Void) throws -> ScanSummary {
            let preparedAppend: ParallelDirectoryScanner.PreparedAppend? = prepared ? { names, parents, pending in
                for row in parents.indices {
                    XCTAssertEqual(Data(names.name(at: row).utf8), Data(pending[row].name.utf8))
                    XCTAssertEqual(names.kind(at: row), pending[row].entry.kind)
                    try consumer(names.name(at: row), parents[row], pending[row].entry)
                }
            } : nil
            return try ParallelDirectoryScanner.walk(root: root.path, excluding: excluded,
                limit: limit, strict: strict, additionalExclusions: [], allowUnreadableRoot: false,
                workers: workers, progress: nil, batchSize: batchSize,
                appendPrepared: preparedAppend, append: consumer)
        }
        for prepared in [false, true] {
            for (workers, batchSize) in [1, 2, 4, 8, 16].flatMap({ workers in
                [1, 7, 128, 1024].map { (workers, $0) }
            }) {
                for limit in [1, 129, 777, 3000] {
                    var paths: [String] = [], actual: [Data: Record] = [:]
                    let summary = try run(prepared: prepared, limit: limit, strict: false, workers: workers, batchSize: batchSize) { name, parent, entry in
                        XCTAssertTrue(parent == .max || Int(parent) < paths.count)
                        let path = (parent == .max ? root.path : paths[Int(parent)]) + "/" + name
                        paths.append(path)
                        XCTAssertNil(actual.updateValue(Record(kind: entry.kind, metadata: entry.metadata,
                            observation: entry.observation), forKey: Data(path.utf8)))
                    }
                    XCTAssertEqual(summary.count, min(limit, reference.count))
                    XCTAssertEqual(summary.coverage.reachedLimit, limit < reference.count)
                    XCTAssertEqual(summary.coverage.errors, 0)
                    if limit >= reference.count { XCTAssertEqual(actual, reference) }
                }
                for strict in [false, true] {
                    var callbacks = 0
                    XCTAssertThrowsError(try run(prepared: prepared, limit: 3000, strict: strict, workers: workers, batchSize: batchSize) { _, _, _ in
                        callbacks += 1
                        if callbacks == 50 { throw NSError(domain: "parallel-consumer", code: 19) }
                    }) { XCTAssertEqual(($0 as NSError).domain, "parallel-consumer") }
                    XCTAssertEqual(callbacks, 50, "All workers stop before returning a caller failure")
                    XCTAssertThrowsError(try run(prepared: prepared, limit: 129, strict: true, workers: workers, batchSize: batchSize) { _, _, _ in })
                }
            }
        }
    }

    func testPreparedScanReleasesBatchesAndConsumerAfterCompletion() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-prepared-lifetime-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in 0..<12 {
            let directory = root.appendingPathComponent("目录-\(folder)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in 0..<13 { try Data().write(to: directory.appendingPathComponent("文件-\(file).txt")) }
        }
        final class Sentinel {}
        var owner: Sentinel? = Sentinel(); weak var retired = owner
        weak var lastBatch: IndexSnapshot?
        var builder = SnapshotBuilder()
        var consumer: ParallelDirectoryScanner.PreparedAppend? = { [held = owner!] names, parents, _ in
            withExtendedLifetime(held) {}
            lastBatch = names
            try builder.append(contentsOf: names, rows: 0..<parents.count)
        }
        let summary = try ParallelDirectoryScanner.walk(root: root.path, excluding: "/private/tmp/em-no-prepared-storage",
            limit: 1000, strict: true, additionalExclusions: [], allowUnreadableRoot: false,
            workers: 4, progress: nil, batchSize: 7, appendPrepared: consumer) { _, _, _ in
                XCTFail("Prepared scans must use the batch consumer")
            }
        XCTAssertEqual(summary.count, 168)
        XCTAssertEqual(builder.finish().count, 168)
        XCTAssertNil(lastBatch, "The destination columns must not retain prepared batch objects")
        consumer = nil; owner = nil
        XCTAssertNil(retired, "Finished operations must release the consumer's captures")
    }

    func testCompletedReadAheadOperationDoesNotRetainDirectoryReader() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-read-ahead-lifetime-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for row in 0..<129 { try Data().write(to: root.appendingPathComponent("file-\(row).txt")) }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.isSuspended = true
        var reader: DirectoryReadAhead? = try DirectoryReadAhead(path: root.path, expected: nil, queue: queue)
        weak var retired = reader
        let completedOperations = queue.operations
        XCTAssertEqual(completedOperations.count, 1)
        queue.isSuspended = false
        var count = 0
        while try reader!.next() != nil { count += 1 }
        XCTAssertEqual(count, 129)
        queue.waitUntilAllOperationsAreFinished()
        withExtendedLifetime(completedOperations) {
            reader = nil
            XCTAssertNil(retired, "Completed tasks must not retain directory descriptors until the scan's autorelease pool drains")
        }
    }

    func testCooperativeStopKeepsEarlierPermissionCoverage() throws {
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires an unprivileged process") }
        let root = URL(fileURLWithPath: "/private/tmp/em-stopped-coverage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for row in 0..<5 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("dir-\(row)"), withIntermediateDirectories: true)
        }
        let reader = try BulkDirectoryReader(path: root.path)
        let first = try XCTUnwrap(reader.next()).name
        let blocked = root.appendingPathComponent(first).path
        XCTAssertEqual(chmod(blocked, 0), 0)
        defer { _ = chmod(blocked, 0o700) }
        for stopInSplit in [false, true] {
            var callbacks = 0
            let summary = try BulkDirectoryScanner.walk(root: root.path, excluding: "/private/tmp/em-no-storage",
                limit: 100, strict: false, additionalExclusions: [], allowUnreadableRoot: false,
                progress: nil, readAhead: false, split: { _, _, _, _ in
                    if stopInSplit && callbacks == 2 { throw BulkDirectoryScanner.Stop() }
                    return false
                }) { _, _, _ in
                    if !stopInSplit && callbacks == 1 { throw BulkDirectoryScanner.Stop() }
                    callbacks += 1
                }
            XCTAssertEqual(summary.count, stopInSplit ? 2 : 1)
            XCTAssertEqual(summary.coverage.errors, 1)
            XCTAssertEqual(summary.unreadablePaths, [blocked])
        }
    }

    func testSmallDirectoriesNeedNoQueuedReadAndBoundaryCountsRemainComplete() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-small-directories-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for count in [0, 1, 8, 127, 128, 129] {
            let folder = root.appendingPathComponent(String(count))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for row in 0..<count { try Data().write(to: folder.appendingPathComponent("file-\(row).txt")) }
            let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; queue.isSuspended = true
            let reader = try DirectoryReadAhead(path: folder.path, expected: nil, queue: queue)
            XCTAssertEqual(queue.operations.count, count < DirectoryReadAhead.batchSize ? 0 : 1)
            queue.isSuspended = false
            var names = Set<String>()
            while let item = try reader.next() { XCTAssertTrue(names.insert(item.name).inserted) }
            queue.waitUntilAllOperationsAreFinished()
            XCTAssertEqual(names, Set((0..<count).map { "file-\($0).txt" }))
        }
    }

    func testSynchronousTerminalBatchesReleaseDirectoryBeforeChildrenAreVisited() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-early-directory-close-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for count in [0, 1, 127, 128, 129] {
            let folder = root.appendingPathComponent(String(count))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for row in 0..<count { try Data().write(to: folder.appendingPathComponent("file-\(row)")) }
            let reader = try DirectoryReadAhead(path: folder.path, expected: nil, queue: nil)
            XCTAssertEqual(reader.holdsDescriptor, count >= DirectoryReadAhead.batchSize)
            var names = Set<String>()
            while let item = try reader.next() { XCTAssertTrue(names.insert(item.name).inserted) }
            XCTAssertEqual(names.count, count)
            XCTAssertFalse(reader.holdsDescriptor)
        }
    }

    func testReadAheadPreservesSerialRowsLimitsAndCallerErrors() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/em-read-ahead-" + UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for number in 0..<513 {
            let name = number % 3 == 0 ? "nested/文件-\(number).txt" : "file-\(number).txt"
            try Data([UInt8(number % 251)]).write(to: root.appendingPathComponent(name))
        }
        for limit in [1, 127, 128, 129, 600] {
            var expectedNames: [Data] = [], expectedParents: [UInt32] = [], expectedRecords: [Record] = []
            var expectedCoverage: ScanCoverage?
            for enabled in [false, true] {
                var names: [Data] = [], parents: [UInt32] = [], rows: [Record] = []
                let summary = try BulkDirectoryScanner.walk(root: root.path,
                    excluding: root.appendingPathComponent("excluded").path, limit: limit, strict: false,
                    additionalExclusions: [], allowUnreadableRoot: false, progress: nil, readAhead: enabled) {
                    name, parent, entry in
                    XCTAssertTrue(parent == .max || Int(parent) < names.count)
                    names.append(Data(name.utf8)); parents.append(parent)
                    rows.append(Record(kind: entry.kind, metadata: entry.metadata, observation: entry.observation))
                }
                if !enabled {
                    expectedNames = names; expectedParents = parents; expectedRecords = rows
                    expectedCoverage = summary.coverage
                } else {
                    XCTAssertEqual(names, expectedNames); XCTAssertEqual(parents, expectedParents)
                    XCTAssertEqual(rows, expectedRecords); XCTAssertEqual(summary.coverage, expectedCoverage)
                }
            }
        }
        for strict in [false, true] {
            XCTAssertThrowsError(try BulkDirectoryScanner.walk(root: root.path, excluding: "/private/tmp/em-no-storage",
                limit: 1000, strict: strict, additionalExclusions: [], allowUnreadableRoot: false,
                progress: nil, readAhead: true) { _, _, _ in
                    throw NSError(domain: "read-ahead-consumer", code: 17)
                }) { error in
                    XCTAssertEqual((error as NSError).domain, "read-ahead-consumer")
                    XCTAssertEqual((error as NSError).code, 17)
                }
        }
        XCTAssertThrowsError(try BulkDirectoryScanner.walk(root: root.path, excluding: "/private/tmp/em-no-storage",
            limit: 1, strict: true, additionalExclusions: [], allowUnreadableRoot: false,
            progress: nil, readAhead: true) { _, _, _ in })
    }

    func testBulkAndFTSMatchAcrossBatchesUnicodeLinksKindsAndExclusions() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/em-bulk-parity-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), storage = root.appendingPathComponent("excluded/index")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try Data().write(to: storage.appendingPathComponent("do-not-index"))
        try fm.createDirectory(at: root.appendingPathComponent("nested/deep/empty"), withIntermediateDirectories: true)
        for number in 0..<1200 {
            let name = number.isMultiple(of: 3) ? "nested/deep/文件\(number)-cafe\u{301}.TXT" : "photo\(number).JPEG"
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        for name in [".jpg", "..PNG", "...jpeg", ".hidden.HeIc", "image..PNG", "a", "中文🧩", "\u{301}.txt", "empty-file"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        try fm.linkItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("hard-link"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("cycle").path, withDestinationPath: root.path)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("broken").path, withDestinationPath: base.appendingPathComponent("missing").path)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("directory-link").path, withDestinationPath: root.appendingPathComponent("nested").path)
        XCTAssertEqual(mkfifo(root.appendingPathComponent("fifo").path, 0o600), 0)
        let bulk = try DirectoryIndexer.scan(root: root.path, excluding: storage.path, limit: 2000, strict: true,
            token: SnapshotToken(), traversal: .bulk)
        let fts = try DirectoryIndexer.scan(root: root.path, excluding: storage.path, limit: 2000, strict: true,
            token: SnapshotToken(), traversal: .fts)
        XCTAssertEqual(records(bulk), records(fts))
        for scan in [bulk, fts] {
            for row in 0..<scan.search.count where scan.metadata[row].mode & 0o170000 == 0o100000 {
                let name = scan.search.name(at: row)
                let expected: UInt8 = ["png", "jpg", "jpeg", "heic"].contains((name as NSString).pathExtension.lowercased()) ? 4 : 3
                XCTAssertEqual(scan.search.kind(at: row), expected, name)
            }
        }
        XCTAssertEqual(bulk.coverage, fts.coverage)
        XCTAssertGreaterThan(bulk.search.count, 1200)
        let reader = try BulkDirectoryReader(path: root.path)
        while try reader.next() != nil {}
        if geteuid() != 0 { XCTAssertGreaterThan(reader.bulkEntries, 800) }
        XCTAssertLessThan(reader.statEntries, geteuid() == 0 ? 2000 : 10)
    }

    func testDirectoryFallbackKeepsExactMetadataAndDoesNotFollowSymlinks() throws {
        let fm = FileManager.default, root = URL(fileURLWithPath: "/private/tmp/em-bulk-fallback-" + UUID().uuidString)
        try fm.createDirectory(at: root.appendingPathComponent("directory"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("payload".utf8).write(to: root.appendingPathComponent("file"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: root.path)
        let bulk = try BulkDirectoryReader(path: root.path), fallback = try BulkDirectoryReader(path: root.path, bulkEnabled: false)
        func collect(_ reader: BulkDirectoryReader) throws -> [String: EntryObservation] {
            var result: [String: EntryObservation] = [:]
            while let item = try reader.next() {
                XCTAssertEqual(item.error, 0)
                result[item.name] = EntryObservation(try XCTUnwrap(item.info))
            }
            return result
        }
        XCTAssertEqual(try collect(bulk), try collect(fallback))
        XCTAssertEqual(fallback.statEntries, 3)
        XCTAssertEqual(fallback.bulkEntries, 0)
        XCTAssertThrowsError(try BulkDirectoryReader(path: root.appendingPathComponent("loop").path))
    }

    func testDeepTraversalBoundsDescriptorsAndRemapsParentsAcrossFallback() throws {
        let fm = FileManager.default, root = URL(fileURLWithPath: "/private/tmp/em-bulk-depth-" + UUID().uuidString)
        var child = root
        for _ in 0..<80 { child.appendPathComponent("d") }
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: child.appendingPathComponent("leaf"))
        let bulk = try DirectoryIndexer.scan(root: root.path, excluding: "/private/tmp/em-no-scan-storage", limit: 81,
            strict: true, token: SnapshotToken())
        let fts = try DirectoryIndexer.scan(root: root.path, excluding: "/private/tmp/em-no-scan-storage", limit: 81,
            strict: true, token: SnapshotToken(), traversal: .fts)
        XCTAssertEqual(records(bulk), records(fts))
        XCTAssertEqual(bulk.search.count, 81)
        XCTAssertFalse(bulk.coverage.isPartial)
        let limited = try DirectoryIndexer.scan(root: root.path, excluding: "/private/tmp/em-no-scan-storage", limit: 32,
            strict: false, token: SnapshotToken())
        XCTAssertEqual(limited.search.count, 32)
        XCTAssertTrue(limited.coverage.reachedLimit)
        XCTAssertEqual(limited.coverage.errors, 0)
    }

    func testParallelDeepBranchesAndEarlyFallbackKeepEveryParent() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-parallel-depth-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for branch in 0..<8 {
            var child = root.appendingPathComponent("branch-\(branch)")
            for _ in 0..<48 { child.appendPathComponent("d") }
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data().write(to: child.appendingPathComponent("leaf"))
        }
        let storage = "/private/tmp/em-no-scan-storage"
        let reference = records(try DirectoryIndexer.scan(root: root.path, excluding: storage,
            limit: 400, strict: true, token: SnapshotToken(), traversal: .fts))
        let parallel = try DirectoryIndexer.scan(root: root.path, excluding: storage,
            limit: 400, strict: true, token: SnapshotToken())
        XCTAssertEqual(parallel.search.count, 400)
        XCTAssertEqual(records(parallel), reference)
        var paths: [String] = [], actual: [Data: Record] = [:]
        let fallback = try BulkDirectoryScanner.walk(root: root.path, excluding: storage, limit: 400,
            strict: true, additionalExclusions: [], allowUnreadableRoot: false,
            progress: nil, depthLimit: 2) { name, parent, entry in
            XCTAssertTrue(parent == .max || Int(parent) < paths.count)
            let path = (parent == .max ? root.path : paths[Int(parent)]) + "/" + name
            paths.append(path)
            actual[Data(path.utf8)] = Record(kind: entry.kind, metadata: entry.metadata, observation: entry.observation)
        }
        XCTAssertEqual(actual, reference)
        XCTAssertEqual(fallback.count, 400)
        XCTAssertFalse(fallback.coverage.isPartial)
    }

    func testLiveDescriptorLimitFallsBackAcrossWideAncestorsWithoutMissingRows() throws {
        let root = URL(fileURLWithPath: "/private/tmp/em-live-fd-budget-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var child = root
        func firstDirectory(_ path: String) throws -> String {
            let reader = try BulkDirectoryReader(path: path)
            return try XCTUnwrap(reader.next()).name
        }
        // Pick the first actual native entry, so descent happens while each
        // ancestor still has a nonterminal (>128-entry) directory batch.
        for _ in 0..<6 {
            for row in 0..<131 {
                try FileManager.default.createDirectory(at: child.appendingPathComponent("dir-\(row)"), withIntermediateDirectories: true)
            }
            child.appendPathComponent(try firstDirectory(child.path))
        }
        try Data().write(to: child.appendingPathComponent("leaf"))
        let storage = "/private/tmp/em-no-scan-storage"
        let reference = records(try DirectoryIndexer.scan(root: root.path, excluding: storage,
            limit: 1000, strict: true, token: SnapshotToken(), traversal: .fts))
        var paths: [String] = [], actual: [Data: Record] = [:]
        let result = try BulkDirectoryScanner.walk(root: root.path, excluding: storage, limit: 1000,
            strict: true, additionalExclusions: [], allowUnreadableRoot: false,
            progress: nil, readAhead: false, depthLimit: 32, liveDirectoryLimit: 2) { name, parent, entry in
            XCTAssertTrue(parent == .max || Int(parent) < paths.count)
            let path = (parent == .max ? root.path : paths[Int(parent)]) + "/" + name
            paths.append(path)
            XCTAssertNil(actual.updateValue(Record(kind: entry.kind, metadata: entry.metadata,
                observation: entry.observation), forKey: Data(path.utf8)))
        }
        XCTAssertEqual(result.count, 787)
        XCTAssertEqual(actual, reference)
        XCTAssertFalse(result.coverage.isPartial)
    }

    func testReplacedDirectoryDoesNotAttachNewChildrenToOldIdentity() throws {
        let fm = FileManager.default, root = URL(fileURLWithPath: "/private/tmp/em-bulk-replace-" + UUID().uuidString)
        let directory = root.appendingPathComponent("directory")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var expected = stat()
        XCTAssertEqual(lstat(directory.path, &expected), 0)
        try fm.moveItem(at: directory, to: root.appendingPathComponent("old"))
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try BulkDirectoryReader(path: directory.path, expected: expected)) { error in
            XCTAssertEqual((error as NSError).code, Int(ESTALE))
        }
        XCTAssertThrowsError(try BulkDirectoryScanner.walk(root: directory.path, excluding: "/private/tmp/em-no-storage",
            limit: 100, strict: true, additionalExclusions: [], allowUnreadableRoot: false,
            progress: nil, expectedRoot: expected) { _, _, _ in XCTFail("Replaced subtree cannot be attached") }) {
            XCTAssertEqual(($0 as NSError).code, Int(ESTALE))
        }
    }

    func testMountedRootAndFirmlinkDirectoryAttributesMatchLstat() throws {
        // Enumerate only / itself. On modern macOS this includes firmlinks and
        // mounted roots whose bulk attributes describe the underlying entry.
        let reader = try BulkDirectoryReader(path: "/")
        var directoryCount = 0
        while let item = try reader.next() {
            var expected = stat()
            let result = lstat("/" + item.name, &expected)
            if result != 0 { XCTAssertNil(item.info); continue }
            let actual = try XCTUnwrap(item.info)
            XCTAssertEqual(actual.st_dev, expected.st_dev, item.name)
            XCTAssertEqual(actual.st_ino, expected.st_ino, item.name)
            XCTAssertEqual(actual.st_mode, expected.st_mode, item.name)
            XCTAssertEqual(actual.st_nlink, expected.st_nlink, item.name)
            XCTAssertEqual(actual.st_size, expected.st_size, item.name)
            XCTAssertEqual(EntryObservation(actual), EntryObservation(expected), item.name)
            if actual.st_mode & S_IFMT == S_IFDIR { directoryCount += 1 }
        }
        XCTAssertGreaterThan(directoryCount, 0)
        XCTAssertGreaterThanOrEqual(reader.statEntries, directoryCount)
    }

    /// Opt-in measured comparison on the same frozen/read-only directory. Both
    /// backends build the actual search, metadata and identity columns, not just
    /// count readdir entries. Timing is reported, never asserted in a unit test.
    func testMeasuredScanComparisonWhenRequested() throws {
        guard let root = ProcessInfo.processInfo.environment["EM_SCAN_COMPARE_ROOT"] else { throw XCTSkip("opt-in scan benchmark") }
        var reference: [Data: Record]?
        for traversal in [DirectoryIndexer.Traversal.bulkSerial, .bulk, .bulk, .bulkSerial] {
            let start = DispatchTime.now().uptimeNanoseconds
            let scan = try DirectoryIndexer.scan(root: root, excluding: "/private/tmp/em-no-scan-storage", limit: 2_000_000,
                strict: true, token: SnapshotToken(), traversal: traversal)
            let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            print("SCAN_COMPARISON backend=\(traversal) count=\(scan.search.count) milliseconds=\(milliseconds)")
            let result = records(scan)
            if let reference { XCTAssertEqual(result, reference) } else { reference = result }
        }
    }
}
