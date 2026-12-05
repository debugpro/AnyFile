import XCTest
import Darwin
import SearchCore
@testable import FileIndex

final class DirectInitialMappedTests: XCTestCase {
    private var directory: URL!, root: URL!, store: PersistentIndexStore!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp/em-direct-initial-" + UUID().uuidString)
        root = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = PersistentIndexStore(directory: directory.appendingPathComponent("index"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func put(_ name: String, _ value: String = "data") throws {
        let path = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: path)
    }
    private func scan(_ writer: IndexWriter) throws -> CanonicalScan {
        try CanonicalScan(DirectoryIndexer.scan(root: root.path, excluding: writer.storage,
            limit: 10000, strict: true, token: writer.nextToken()))
    }
    func testDirectSourceWritesExactlyTheSameBytesAsMutableReference() throws {
        let writer = try IndexWriter(directory: store.directory)
        for populated in [false, true] {
            if populated {
                for i in 0..<120 { try put("folder/file\(i).txt") }
                for name in ["folder.txt", "folder/nested/中文.PNG", "é/\u{301}file", "a-b", "a.b"] { try put(name) }
                try FileManager.default.linkItem(at: root.appendingPathComponent("a-b"), to: root.appendingPathComponent("hardlink"))
                try FileManager.default.createSymbolicLink(atPath: root.path + "/symlink", withDestinationPath: "folder")
            }
            let raw = try DirectoryIndexer.scan(root: root.path, excluding: writer.storage,
                limit: 10000, strict: true, token: writer.nextToken())
            let canonical = try CanonicalScan(raw)
            var nodes: [UInt64] = []
            let tree = IncrementalTree(canonical.scanned, storage: writer.storage, onInsert: { local, _ in nodes.append(local) })
            let pages = try canonical.pages(entries: tree.entries, orderedNodes: nodes)
            let identities = try EntryIdentities(orderedNodes: nodes, entries: tree.entries)
            let reference = try MappedBaseSourceAdapter(pages: pages, identities: identities,
                root: root.path, token: canonical.scanned.search.token)
            let direct = CanonicalMappedBaseSource(canonical, session: identities.session)
            let a = try MappedBaseFormat.stage(source: reference, directory: store.directory)
            let b = try MappedBaseFormat.stage(source: direct, directory: store.directory)
            let ordered = try CanonicalMappedBaseSource(initial: raw, session: identities.session)
            XCTAssertTrue(ordered.searchColumns[0].originalBytes.sharesStorage(with: raw.search.columns.originalBytes))
            XCTAssertTrue(ordered.searchColumns[0].keys.sharesStorage(with: raw.search.columns.keys))
            let c = try MappedBaseFormat.stage(source: ordered, directory: store.directory)
            XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: c.url), "ordered borrowed scan must encode identical bytes")
            _ = try MappedBaseFormat.decode(ReadOnlyMapping(url: c.url, expectedBytes: c.byteCount).bytes)
            XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: b.url), "complete encoded columns, IDs, observations and checksum")
            let decoded = try MappedBaseFormat.decode(ReadOnlyMapping(url: b.url, expectedBytes: b.byteCount).bytes)
            XCTAssertEqual(decoded.count, canonical.scanned.search.count)
            XCTAssertEqual(direct.nextStableID, identities.nextID)
        }
    }

    func testWriterRejectsInvalidSearchPermutationsBeforePublishing() throws {
        struct Permuted: MappedBaseSource {
            let base: CanonicalMappedBaseSource
            let searchRowOrder: [UInt32]?
            var count: Int { base.count }
            var token: SnapshotToken { base.token }
            var stableSession: UUID { base.stableSession }
            var nextStableID: UInt64 { base.nextStableID }
            var searchColumns: [SnapshotColumnViews] { base.searchColumns }
            func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws { try base.forEachRecord(visit) }
        }
        try put("a.txt"); try put("b.txt")
        let writer = try IndexWriter(directory: store.directory)
        let base = CanonicalMappedBaseSource(try scan(writer))
        let old = try writer.commitMapped(source: base, root: root.path, coverage: ScanCoverage(), startedAt: Date(), recovery: nil)
        for order: [UInt32] in [[], [0], [0, 0], [0, 2], [.max, 0], [0, 1, 1]] {
            let malformed = Permuted(base: base, searchRowOrder: order)
            XCTAssertThrowsError(try MappedBaseFormat.stage(source: malformed, directory: store.directory))
            XCTAssertEqual(try store.status().token, old.manifest.token)
            XCTAssertEqual(try store.loadTree().tree.entries.count, 2)
        }
    }

    func testDirectCommitRollbackKeepsPriorPublicationAndCanRetry() throws {
        try put("old.txt")
        let writer = try IndexWriter(directory: store.directory)
        let initial = CanonicalMappedBaseSource(try scan(writer))
        let old = try writer.commitMapped(source: initial, root: root.path, coverage: ScanCoverage(),
            startedAt: Date(), recovery: nil)
        try put("new.txt")
        let next = CanonicalMappedBaseSource(try scan(writer))
        struct Injected: Error {}
        XCTAssertThrowsError(try writer.commitMapped(source: next, root: root.path, coverage: ScanCoverage(),
            startedAt: Date(), recovery: nil, checkpoint: { if $0 == .beforeCommit { throw Injected() } }))
        XCTAssertEqual(try store.status().token, old.manifest.token)
        XCTAssertEqual(try store.loadTree().tree.entries.count, 1)
        let committed = try writer.commitMapped(source: next, root: root.path, coverage: ScanCoverage(),
            startedAt: Date(), recovery: nil)
        XCTAssertEqual(committed.tree.entries.count, 2)
        XCTAssertEqual(old.tree.entries.count, 1)
        XCTAssertEqual(try store.loadTree().mappedSnapshot?.identities?.session, next.stableSession)
    }

    func testResidentInitialMappingKeepsAllCoverageScopesAndContinuesUpdating() throws {
        // The persisted diagnostic list holds at most20 rows. The live initial
        // tree must still remember uncertainty for every later-repaired folder.
        if geteuid() == 0 { throw XCTSkip("requires ordinary directory permissions") }
        try put("stable.txt")
        var denied: [URL] = []
        defer { for path in denied { chmod(path.path, 0o700) } }
        for i in 0..<25 {
            let name = "denied-\(i)"
            try put(name + "/hidden.txt")
            let path = root.appendingPathComponent(name); denied.append(path)
            XCTAssertEqual(chmod(path.path, 0), 0)
        }
        let resident = try ResidentIndex(store: store, root: root.path, limit: 1000, strict: false,
            reconcileSeconds: 3600, backgroundStartup: false, hooks: ResidentTestHooks(suppressNativeEvents: true))
        defer { resident.stop() }
        let (held, state) = try resident.view()
        XCTAssertEqual(state.manifest?.formatVersion, 4)
        XCTAssertEqual(state.startupStageMs?["workingSet"], 0)
        XCTAssertEqual(held.identities?.mappedIdentityRows, held.count)
        XCTAssertEqual(held.identities?.entryTable.mappedRecordRows, held.count)
        XCTAssertEqual(state.manifest?.coverage.errors, 25)
        XCTAssertEqual(state.manifest?.coverage.samples.count, 20)
        let stable = try XCTUnwrap(held.identities?.identity(at: root.path + "/stable.txt"))
        for path in denied {
            XCTAssertEqual(chmod(path.path, 0o700), 0)
            resident.receive([FileEvent(path: path.path, flags: 0)])
        }
        let deadline = Date().addingTimeInterval(20)
        while resident.status().manifest?.coverage.errors != 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let (current, status) = try resident.view()
        XCTAssertEqual(status.manifest?.coverage.errors, 0)
        XCTAssertEqual(current.count, 51)
        XCTAssertEqual(current.identities?.identity(at: root.path + "/stable.txt"), stable)
        XCTAssertEqual(held.count, 26)
        resident.stop()
        let restored = try store.loadTree().mappedSnapshot!
        XCTAssertEqual(restored.count, current.count)
        XCTAssertEqual(restored.identities?.identity(at: root.path + "/stable.txt"), stable)
        for row in 0..<current.count {
            XCTAssertEqual(restored.path(at: row), current.path(at: row))
            XCTAssertEqual(restored.metadata(at: row), current.metadata(at: row))
            XCTAssertEqual(restored.identity(at: row), current.identity(at: row))
            XCTAssertEqual(restored.parentIdentity(at: row), current.parentIdentity(at: row))
        }
    }
}
