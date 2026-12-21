import Foundation
import Darwin
import SearchCore

enum CommitPoint { case segmentDurable, beforeCommit, afterCommit, beforeReclaim, afterReclaim }

struct RestoredIndex {
    let manifest: IndexManifest
    var tree: IncrementalTree
    let columns: RecoverySearchColumns
    /// V2 base + authoritative tails already contain validated identities and
    /// query views. Legacy callers must restore SQLite identity rows separately.
    let mappedSnapshot: PagedFileIndexSnapshot?
}

/// Immutable preparation, safe to compute away from the writer's serialized queue.
struct PreparedCompaction {
    let token: SnapshotToken
    let root: String
    let count: Int
    let file: StagedSegment
    let mapped: ValidatedMappedBase?
    init(_ snapshot: PagedFileIndexSnapshot, directory: URL, profile: (([String: Double]) -> Void)? = nil) throws {
        token = snapshot.manifest.token; root = snapshot.manifest.root; count = snapshot.count
        if snapshot.manifest.usesMappedBase {
            let began = monotonicMilliseconds()
            guard let identities = snapshot.identities else { throw invalidIndex("mapped compaction missing identities") }
            let source = try MappedBaseSourceAdapter(pages: snapshot.pages, identities: identities, root: root, token: token)
            let adaptedAt = monotonicMilliseconds()
            file = try MappedBaseFormat.stage(source: source, directory: directory, compress: true)
            let writtenAt = monotonicMilliseconds()
            mapped = try MappedBaseFormat.decode(ReadOnlyMapping(url: file.url, expectedBytes: file.byteCount).bytes)
            profile?(["mappedAdapter": adaptedAt - began, "mappedWriteAndSync": writtenAt - adaptedAt,
                "mappedValidation": monotonicMilliseconds() - writtenAt])
        } else {
            file = try Segment.stage(pages: snapshot.pages, root: root, directory: directory, profile: profile)
            mapped = nil
        }
    }
}

struct CompactionInstallation {
    let manifest: IndexManifest
    let restored: RestoredIndex?
}

/// One cooperative writer, immutable generations, and a transactional current manifest.
/// Readers lease publication while opening segments; immutable mappings own their
/// inodes after opening and remain valid if a retired file is unlinked.
public final class PersistentIndexStore {
    public let directory: URL
    public static var defaultDirectory: URL {
        defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    }
    static func defaultDirectory(home: URL) -> URL {
        let preferred = home.appendingPathComponent("Library/Application Support/AnyFile/Index", isDirectory: true)
        let legacy = home.appendingPathComponent("Library/Application Support/EverythingMac/Index", isDirectory: true)
        // Reuse an existing CLI store in place. A name change must not silently
        // abandon its index or relocate files while another helper is using it.
        if !FileManager.default.fileExists(atPath: preferred.path),
           FileManager.default.fileExists(atPath: legacy.appendingPathComponent("manifest.sqlite").path) {
            return legacy
        }
        return preferred
    }
    public init(directory: URL = PersistentIndexStore.defaultDirectory) { self.directory = directory }

    public func status() throws -> IndexManifest {
        let path = directory.appendingPathComponent("manifest.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else {
            throw SearchError.invalidRequest("No saved index at \(directory.path). Run index --root PATH first (use the same --db for all commands).")
        }
        let database = try ManifestDatabase(path: path, writable: false)
        guard let manifest = try database.current() else { throw invalidIndex("no committed generation; run index first") }
        return manifest
    }

    public func load() throws -> FileIndexSnapshot {
        try load(afterManifest: { _ in })
    }

    /// Internal seam to pause a reader after manifest capture for reclamation tests.
    func load(afterManifest: (IndexManifest) throws -> Void) throws -> FileIndexSnapshot {
        try withBaseMapping(afterManifest: afterManifest) { manifest, mapping in
            if manifest.usesMappedBase {
                return try restoreMapped(manifest: manifest, base: MappedBaseFormat.decode(mapping.bytes)).mappedSnapshot!.materialized()
            }
            let base = try decodeLegacy(mapping.bytes, manifest: manifest)
            guard manifest.deltas != nil else { return base.materialized() }
            let tree = try replayTree(base: base, manifest: manifest)
            let packed = try tree.pack(token: manifest.token, startedAt: manifest.startedAt)
            return FileIndexSnapshot(manifest: manifest, search: packed.search, parents: packed.parents, metadata: packed.metadata.materialized)
        }
    }

    /// Resident recovery owns the replayed tree directly, avoiding pack -> decode -> rebuild.
    func loadTree(profile: (([String: Double]) -> Void)? = nil,
                  afterManifest: (IndexManifest) throws -> Void = { _ in }) throws -> RestoredIndex {
        let began = monotonicMilliseconds()
        return try withBaseMapping(afterManifest: afterManifest) { manifest, mapping in
            if manifest.usesMappedBase {
                var stages = ["mappedOpen": monotonicMilliseconds() - began]
                let base = try MappedBaseFormat.decode(mapping.bytes, profile: { stages.merge($0) { _, new in new } })
                let result = try restoreMapped(manifest: manifest, base: base, profile: { stages.merge($0) { _, new in new } })
                profile?(stages)
                return result
            }
            let base = try decodeLegacy(mapping.bytes, manifest: manifest)
            var rows: [UInt32] = [UInt32.max]
            rows.reserveCapacity(base.search.count + 1)
            let tree = try replayTree(base: base, manifest: manifest) { id, row in
                // Base IDs are allocated densely before delta replay. A reused
                // slot can borrow a base name only if its exact bytes still match.
                // Duplicate base paths are rejected by replayTree's count check.
                if id == UInt64(rows.count) { rows.append(UInt32(row)) }
                else { rows[Int(id)] = UInt32(row) }
            }
            return RestoredIndex(manifest: manifest, tree: tree,
                columns: RecoverySearchColumns(source: base.search, rows: rows), mappedSnapshot: nil)
        }
    }

    /// Also used before compaction publication: the base may still be a staging
    /// inode, while all retained tail files already belong to this writer store.
    func restoreMapped(manifest: IndexManifest, base: ValidatedMappedBase,
                       queryBatchByteLimit: Int = 1_048_576,
                       profile: (([String: Double]) -> Void)? = nil) throws -> RestoredIndex {
        let began = monotonicMilliseconds()
        let reference = manifest.base ?? BaseSegmentReference(token: manifest.token, entryCount: manifest.entryCount)
        guard manifest.usesMappedBase, base.token == reference.token, base.count == reference.entryCount else {
            throw invalidIndex("mapped base manifest generation mismatch")
        }
        var tree = try IncrementalTree(manifest: manifest, base: base, storage: directory.path)
        var identities = try EntryIdentities(base: base.identities, entries: tree.entries)
        let pathColumns = try BasePathColumns(root: manifest.root, validated: base.paths)
        let columns = RecoverySearchColumns(source: base.paths.search, rows: [], implicitBaseRows: true)
        var pages = try PagedFileIndexSnapshot.basePages(pathColumns, lineage: tree.entries.lineage,
                                                        recordPage: tree.entries.recordPage)
        var head = IndexManifest(formatVersion: 4, token: base.token, root: manifest.root,
            startedAt: manifest.startedAt, completedAt: manifest.completedAt, entryCount: base.count,
            coverage: manifest.coverage, segment: manifest.segment, segmentBytes: manifest.segmentBytes,
            normalization: manifest.normalization)
        var report = MemoryUpdateReport(pages: pages.count, reusedPages: pages.count, rebuiltRows: 0, rebuiltSearchRows: 0)
        let viewsAt = monotonicMilliseconds()
        var mapMs = 0.0, identityMs = 0.0, queryMs = 0.0
        guard queryBatchByteLimit > 0 else { throw invalidIndex("mapped query batch budget") }
        let deltas = manifest.deltas ?? []
        var queryBaseManifest = head
        // Every identity transition is validated in order. Query pages are not
        // published during restore, so combine adjacent small transactions within
        // a bounded encoded-byte window, even when the entire chain is larger.
        var pendingBytes = 0
        var pendingQueries: [String: TreeEntry?] = [:]
        var pendingAliases = false
        var queryNeedsRebuild = false
        var deferredRepair: DeferredQueryRepair?
        var queryRebuilds = 0, queryLocalRepairs = 0, queryRepairRows = 0
        func deferQueries(_ bytes: ImmutableColumn<UInt8>) throws {
            queryNeedsRebuild = true
            if !pendingAliases {
                var candidate = DeferredQueryRepair(root: manifest.root, byteLimit: queryBatchByteLimit)
                var fits = true
                for path in pendingQueries.keys where fits { fits = candidate.add(relative: path, subtree: false) }
                if fits, try IdentityDelta.visitQueryPathsAfterValidation(bytes, { candidate.add(relative: $0, subtree: $1) }) {
                    deferredRepair = candidate
                }
            }
            pendingQueries.removeAll(); pendingBytes = 0; pendingAliases = false
        }
        func flushQueries() throws {
            guard !queryNeedsRebuild, pendingBytes > 0 else { return }
            let queryBegan = monotonicMilliseconds()
            let prior = PagedFileIndexSnapshot(manifest: queryBaseManifest, pages: pages, memoryUpdate: report)
            let prefix = manifest.root == "/" ? "/" : manifest.root + "/"
            var changes: [DeltaChange] = []
            changes.reserveCapacity(pendingQueries.count)
            for (path, entry) in pendingQueries {
                // Created then removed within this batch: there is no row in
                // its starting query view, but identity transitions still ran.
                if entry == nil && prior.address(atPath: prefix + path) == nil { continue }
                changes.append(DeltaChange(relativePath: path, entry: entry))
            }
            pendingQueries.removeAll()
            changes.sort { recoveryPathPrecedes($0.relativePath, $1.relativePath) }
            let updated = try prior.applying(changes, root: manifest.root, entries: tree.entries)
            pages = updated.pages; report = updated.report
            pendingBytes = 0; pendingQueries.removeAll(); pendingAliases = false
            queryBaseManifest = head
            queryMs += monotonicMilliseconds() - queryBegan
        }
        // Packs map once, then lend slices to the existing identity validator.
        // The same query batching and memory limits apply across pack boundaries.
        let openBegan = monotonicMilliseconds()
        var frames: [DeltaPack.Frame] = []
        let journal = try deltas.contains(where: \.isJournaled) ?
            ManifestDatabase(path: directory.appendingPathComponent("manifest.sqlite").path, writable: false) : nil
        for delta in deltas {
            let bytes = try delta.isJournaled ? journal!.delta(delta) :
                ReadOnlyMapping(url: directory.appendingPathComponent(delta.file), expectedBytes: delta.bytes).bytes
            frames.append(contentsOf: try DeltaPack.frames(bytes, reference: delta))
        }
        mapMs += monotonicMilliseconds() - openBegan
        for frame in frames {
            let delta = frame.reference
            let combineQuery = delta.bytes > 0 && delta.bytes <= queryBatchByteLimit
            if !combineQuery || delta.bytes > queryBatchByteLimit - pendingBytes {
                // Flush before applying the next identity transition: entries
                // must describe exactly the head represented by this batch.
                try flushQueries()
            }
            let deltaBegan = monotonicMilliseconds()
            let mappedAt = monotonicMilliseconds()
            try IdentityDelta.apply(frame.bytes, reference: delta, to: &tree, identities: &identities)
            let appliedAt = monotonicMilliseconds()
            if queryNeedsRebuild {
                // Identity replay still validates every transaction. No query
                // view is published until restore finishes, so a required full
                // traversal can use the final tree regardless of batch bounds.
                if deferredRepair != nil,
                   try !IdentityDelta.visitQueryPathsAfterValidation(frame.bytes, {
                       deferredRepair!.add(relative: $0, subtree: $1)
                   }) { deferredRepair = nil }
            } else if combineQuery {
                pendingBytes += delta.bytes
                if let changes = try IdentityDelta.queryChangesAfterValidation(frame.bytes) {
                    for change in changes {
                        if let index = pendingQueries.index(forKey: change.relativePath),
                           !recoveryPathEqual(pendingQueries[index].key, change.relativePath) { pendingAliases = true }
                        pendingQueries.updateValue(change.entry, forKey: change.relativePath)
                    }
                } else {
                    // A compressed move may cover arbitrarily many paths.
                    // Keep no expanded path set; rebuild once at the end.
                    try deferQueries(frame.bytes)
                }
            } else if let changes = try IdentityDelta.queryChangesAfterValidation(frame.bytes) {
                let prior = PagedFileIndexSnapshot(manifest: head, pages: pages, memoryUpdate: report)
                let updated = try prior.applying(changes, root: manifest.root, entries: tree.entries)
                pages = updated.pages; report = updated.report
            } else {
                try deferQueries(frame.bytes)
            }
            mapMs += mappedAt - deltaBegan
            identityMs += appliedAt - mappedAt
            queryMs += monotonicMilliseconds() - appliedAt
            head = IndexManifest(formatVersion: 4, token: delta.token, root: manifest.root,
                startedAt: manifest.startedAt, completedAt: manifest.completedAt, entryCount: delta.entryCount,
                coverage: manifest.coverage, segment: manifest.segment, segmentBytes: manifest.segmentBytes,
                normalization: manifest.normalization)
            if !combineQuery && !queryNeedsRebuild { queryBaseManifest = head }
        }
        if queryNeedsRebuild {
            let queryBegan = monotonicMilliseconds()
            let prior = PagedFileIndexSnapshot(manifest: queryBaseManifest, pages: pages, memoryUpdate: report)
            if let changes = deferredRepair?.changes(from: prior, tree: tree) {
                let updated = try prior.applying(changes, root: manifest.root, entries: tree.entries)
                pages = updated.pages; report = updated.report
                queryLocalRepairs = 1; queryRepairRows = changes.count
            } else {
                let rebuilt = try PagedFileIndexSnapshot.restoring(tree, columns: columns, capturePaths: false)
                pages = rebuilt.pages
                report = MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: tree.entries.count,
                    rebuiltSearchRows: rebuilt.report.normalizedRows)
                queryRebuilds = 1
            }
            queryMs += monotonicMilliseconds() - queryBegan
        } else {
            try flushQueries()
        }
        guard head.token == manifest.token, identities.token == manifest.token,
              tree.entries.count == manifest.entryCount, pages.reduce(0, { $0 + $1.paths.count }) == manifest.entryCount else {
            throw invalidIndex("mapped replay head mismatch")
        }
        profile?(["mappedViews": viewsAt - began, "tailOpen": mapMs,
            "tailIdentities": identityMs, "tailQueryPages": queryMs,
            "tailQueryRebuilds": Double(queryRebuilds), "tailQueryLocalRepairs": Double(queryLocalRepairs),
            "tailQueryRepairRows": Double(queryRepairRows)])
        return RestoredIndex(manifest: manifest, tree: tree, columns: columns,
            mappedSnapshot: PagedFileIndexSnapshot(manifest: manifest, pages: pages, memoryUpdate: report, identities: identities))
    }

    private func replayTree(base: DecodedSegment, manifest: IndexManifest,
                            onInsert: ((UInt64, Int) -> Void)? = nil) throws -> IncrementalTree {
        var tree = try IncrementalTree(decoded: base, storage: directory.path, onInsert: onInsert)
        guard tree.entries.count == base.manifest.entryCount else { throw invalidIndex("duplicate base entries") }
        for delta in manifest.deltas ?? [] {
            try DeltaSegment.apply(readSegment(delta.file, bytes: delta.bytes), reference: delta, to: &tree)
        }
        guard tree.entries.count == manifest.entryCount else { throw invalidIndex("restored entry count mismatch") }
        // pack() used to check parent completeness. Direct recovery must retain that check.
        try tree.entries.validateHierarchy()
        return tree
    }

    private func withBaseMapping<T>(afterManifest: (IndexManifest) throws -> Void,
                                   body: (IndexManifest, ReadOnlyMapping) throws -> T) throws -> T {
        let lease = try ReaderLease(directory: directory)
        return try withExtendedLifetime(lease) {
            let manifest = try status()
            try afterManifest(manifest)
            let mapping = try ReadOnlyMapping(url: directory.appendingPathComponent(manifest.segment), expectedBytes: manifest.segmentBytes)
            return try body(manifest, mapping)
        }
    }
    private func decodeLegacy(_ bytes: ImmutableColumn<UInt8>, manifest: IndexManifest) throws -> DecodedSegment {
        var baseManifest = manifest
        if let base = manifest.base {
            baseManifest = IndexManifest(formatVersion: 1, token: base.token, root: manifest.root,
                startedAt: manifest.startedAt, completedAt: manifest.completedAt, entryCount: base.entryCount,
                coverage: manifest.coverage, segment: manifest.segment, segmentBytes: manifest.segmentBytes,
                normalization: manifest.normalization)
        }
        return try Segment.decodeView(bytes, manifest: baseManifest)
    }
    private func readSegment(_ name: String, bytes: Int) throws -> Data {
        let url = directory.appendingPathComponent(name)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posixError("Read index segment") }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size == bytes else { throw invalidIndex("segment missing or wrong size") }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// Compact saved data without scanning the source. Fails if a resident writer is active.
    @discardableResult
    public func compact() throws -> (manifest: IndexManifest, reclamation: ReclamationReport) {
        let writer = try IndexWriter(directory: directory)
        if try status().usesMappedBase {
            let loaded = try loadTree()
            guard let snapshot = loaded.mappedSnapshot, let identities = snapshot.identities else {
                throw invalidIndex("mapped compaction missing publication")
            }
            let token = try writer.nextToken()
            var saved = try writer.recoveryHeader()
            saved?.token = token
            let restored = try writer.commitMapped(pages: snapshot.pages, identities: identities,
                root: loaded.tree.root, coverage: loaded.tree.coverage, token: token, startedAt: Date(),
                recovery: saved, mode: "compaction")
            try writer.reclaimMappedDatabase()
            return (restored.manifest, writer.lastWrite!.reclamation)
        }
        let loaded = try load()
        let tree = IncrementalTree(ScannedIndex(snapshot: loaded), storage: writer.storage)
        let token = try writer.nextToken()
        var saved = try writer.recoveryHeader()
        saved?.token = token
        let snapshot = try writer.commit(tree.pack(token: token, startedAt: Date()), mode: "compaction",
            recovery: saved.map { RecoveryUpdate(state: $0) })
        return (snapshot.manifest, writer.lastWrite!.reclamation)
    }

    @discardableResult
    public func rebuild(root: String, limit: Int = 1_000_000, strict: Bool = false,
                        progress: ((Int) -> Void)? = nil) throws -> IndexManifest {
        try rebuild(root: root, limit: limit, strict: strict, progress: progress, checkpoint: { _ in })
    }

    /// Internal fault-injection seam. No production environment variable changes durability.
    @discardableResult
    func rebuild(root: String, limit: Int, strict: Bool, progress: ((Int) -> Void)? = nil,
                 checkpoint: (CommitPoint) throws -> Void) throws -> IndexManifest {
        let writer = try IndexWriter(directory: directory)
        let scanned = try DirectoryIndexer.scan(root: root, excluding: writer.storage, limit: limit, strict: strict,
                                               token: writer.nextToken(), progress: progress)
        return try writer.commit(scanned, checkpoint: checkpoint).manifest
    }
}

/// A lifetime lease: a resident service excludes manual rebuilds between event batches too.
final class IndexWriter {
    let storage: String
    let canonical: URL
    private let lock: Int32
    private let database: ManifestDatabase
    private(set) var lastWrite: StorageWriteReport?
    private(set) var lastUsedDirectTreeSource = false
    private var reclaimedActiveFiles: Set<String>?
    private var lastReclamationAt: Double = 0
    private let reclamationNow: () -> Double
    private(set) var reclamationPasses = 0
    var deltaPackBoundary: SnapshotToken?
    init(directory: URL, reclamationNow: @escaping () -> Double = monotonicMilliseconds) throws {
        self.reclamationNow = reclamationNow
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let resolved = realpath(directory.path, nil) else { throw posixError("Resolve index directory") }
        defer { free(resolved) }
        storage = String(cString: resolved)
        canonical = URL(fileURLWithPath: storage, isDirectory: true)
        let fd = open(canonical.appendingPathComponent("writer.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError("Open index writer lock") }
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw SearchError.invalidRequest("Another index writer is active; stop the resident service before rebuilding") }
            database = try ManifestDatabase(path: canonical.appendingPathComponent("manifest.sqlite").path, writable: true)
        } catch { close(fd); throw error }
        lock = fd
        // New writers establish the reader-lock protocol before creating collectible files.
        _ = try ReaderLease(directory: canonical)
        _ = collectGarbage()
    }
    deinit { flock(lock, LOCK_UN); close(lock) }
    func nextToken() throws -> SnapshotToken {
        let generation = try database.current()?.token.generation ?? 0
        guard generation < UInt64.max else { throw invalidIndex("generation overflow") }
        return SnapshotToken(generation: generation + 1)
    }
    func recoveryHeader() throws -> RecoveryState? { try database.recoveryHeader() }
    /// Explicit compatibility export. Resident recovery uses the mapped snapshot
    /// directly and never constructs these full-path records.
    func recovery(profile: (([String: Double]) -> Void)? = nil) throws -> (RecoveryState, [IdentityRecord])? {
        guard try database.current()?.usesMappedBase == true else { return try database.recovery(profile: profile) }
        guard let state = try database.recoveryHeader() else { return nil }
        let began = monotonicMilliseconds()
        let loaded = try mappedRecovery(expected: state)
        let identities = loaded.mappedSnapshot!.identities!
        var records: [IdentityRecord] = []; records.reserveCapacity(loaded.tree.entries.count)
        try loaded.tree.entries.forEachNode { local, path, _, entry in
            guard let stable = identities.stableID(atLocal: local) else { throw invalidIndex("missing mapped export identity") }
            records.append(IdentityRecord(path: path, id: stable, observation: entry.observation))
        }
        profile?(["mappedIdentityExport": monotonicMilliseconds() - began])
        return (state, records)
    }
    private func mappedRecovery(expected: RecoveryState) throws -> RestoredIndex {
        guard let state = try database.recoveryHeader(), state.version == expected.version,
              state.token == expected.token, state.session == expected.session, state.nextID == expected.nextID,
              state.binding == expected.binding, state.eventID == expected.eventID,
              state.hostScope == expected.hostScope, state.volumeCheckpoint == expected.volumeCheckpoint,
              state.lastFullScan == expected.lastFullScan else { throw invalidIndex("recovery identity state changed") }
        let loaded = try PersistentIndexStore(directory: canonical).loadTree()
        guard let identities = loaded.mappedSnapshot?.identities, identities.token == state.token,
              identities.session == state.session, identities.nextID == state.nextID,
              recoveryPathEqual(loaded.tree.root, state.binding.root) else {
            throw invalidIndex("mapped recovery identity head mismatch")
        }
        return loaded
    }
    func restoreIdentities(state: RecoveryState, tree: inout IncrementalTree,
                           profile: (([String: Double]) -> Void)? = nil,
                           report: ((IdentityBindingReport) -> Void)? = nil) throws -> EntryIdentities {
        guard try database.current()?.usesMappedBase == true else {
            return try database.restoreIdentities(state: state, tree: &tree, profile: profile, report: report)
        }
        let began = monotonicMilliseconds(), loaded = try mappedRecovery(expected: state)
        guard recoveryPathEqual(tree.root, loaded.tree.root), tree.entries.count == loaded.tree.entries.count else {
            throw invalidIndex("mapped recovery tree mismatch")
        }
        // Compatibility callers may supply an independently restored tree. Check
        // its contents before replacing its coordinate space with the mapped one.
        try tree.entries.forEachNode { _, path, _, entry in
            guard observedEqual(loaded.tree.entries[path], entry) else { throw invalidIndex("mapped recovery entry mismatch") }
        }
        tree.entries = loaded.tree.entries
        profile?(["mappedIdentityCompatibility": monotonicMilliseconds() - began])
        report?(IdentityBindingReport(parentRows: tree.entries.count, pathRows: 0))
        return loaded.mappedSnapshot!.identities!
    }
    func savePosition(_ state: RecoveryState, checkpoint: (CommitPoint) throws -> Void = { _ in }) throws {
        try database.execute("BEGIN IMMEDIATE")
        do {
            guard try database.current()?.token == state.token else { throw invalidIndex("checkpoint has a stale snapshot") }
            try database.replaceRecovery(RecoveryUpdate(state: state), storeIdentities: database.current()?.usesMappedBase != true)
            try checkpoint(.beforeCommit); try database.execute("COMMIT")
        } catch { try? database.execute("ROLLBACK"); throw error }
        try checkpoint(.afterCommit)
    }
    func commitIncremental(previous: IncrementalTree, replacement: IncrementalTree, parent: SnapshotToken,
                           token: SnapshotToken, startedAt: Date = Date(),
                           checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> FileIndexSnapshot {
        // Canonical row order must match replay: the same token always identifies the same rows.
        let scanned = try replacement.pack(token: token, startedAt: startedAt)
        guard let current = try database.current(), current.token == parent, current.root == scanned.root,
              previous.root == replacement.root, replacement.root == scanned.root,
              parent.generation < UInt64.max, scanned.search.token.generation == parent.generation + 1 else {
            throw invalidIndex("incremental commit has a stale parent")
        }
        let changes = DeltaSegment.changes(from: previous, to: replacement)
        if current.usesMappedBase {
            guard let snapshot = try PersistentIndexStore(directory: canonical).loadTree().mappedSnapshot else {
                throw invalidIndex("mapped incremental commit missing publication")
            }
            return try commitPaged(previous: snapshot, replacement: replacement, changes: changes,
                token: token, startedAt: startedAt, checkpoint: checkpoint).materialized()
        }
        let bytes = try DeltaSegment.encode(changes, parent: parent, token: scanned.search.token)
        let existing = current.deltas ?? []
        // Bound recovery work as well as bytes. Compaction is an atomic new base generation.
        if CompactionPolicy.requiresCompaction(current, adding: bytes.count) {
            return try commit(scanned, mode: "compaction", checkpoint: checkpoint)
        }
        let name = scanned.search.token.identity.uuidString + ".emdelta"
        try publishFile(bytes, name: name)
        let reference = DeltaReference(file: name, bytes: bytes.count, parent: parent, token: scanned.search.token,
                                       changeCount: changes.count, entryCount: scanned.search.count)
        let manifest = IndexManifest(formatVersion: existing.count >= 32 ? 3 : 2, token: scanned.search.token, root: scanned.root,
            startedAt: scanned.startedAt, completedAt: scanned.completedAt, entryCount: scanned.search.count,
            coverage: scanned.coverage, segment: current.segment, segmentBytes: current.segmentBytes,
            normalization: current.normalization,
            base: current.base ?? BaseSegmentReference(token: current.token, entryCount: current.entryCount),
            deltas: existing + [reference])
        return try publish(manifest, scanned: scanned, mode: "delta", writtenBytes: bytes.count,
                           changedEntries: changes.count, checkpoint: checkpoint)
    }

    private enum ExactMappedDeltaDecision {
        case compaction
        case delta(EncodedDelta)
    }
    private struct DeferredMappedDelta {
        let identities: EntryIdentities
        let recovery: RecoveryUpdate?
        let encoded: EncodedDelta
    }
    /// Counted eligible compaction does not create encoded payload bytes. Keep
    /// the plan/tally/validation in a noninlined scope, draining encoder-only
    /// Foundation temporaries before staging a direct base. Compatibility
    /// fallbacks may still encode first; their Data also dies in this scope.
    /// A small delta result keeps its Data alive normally outside the pool.
    @inline(never) private func exactMappedDeltaDecision(_ changes: some DeltaBatch,
        previous: PagedFileIndexSnapshot, identities: EntryIdentities,
        token: SnapshotToken, current: IndexManifest) throws -> ExactMappedDeltaDecision {
        return try autoreleasepool { () throws -> ExactMappedDeltaDecision in
            switch try IdentityDelta.encodeOrCompact(changes, previous: previous, identities: identities, token: token,
                compactWhen: { CompactionPolicy.requiresCompaction(current, adding: $0) }) {
            case .compaction: return .compaction
            case let .delta(encoded): return .delta(encoded)
            }
        }
    }

    /// Resident fast path: prepare shared memory pages and persist the exact changed paths.
    /// Disk compaction streams existing pages without a flattened snapshot.
    func commitPaged(previous: PagedFileIndexSnapshot, replacement: IncrementalTree, changes: some DeltaBatch,
                     token: SnapshotToken, startedAt: Date = Date(),
                     position: RecoveryPosition? = nil, prepared: PagedFileIndexSnapshot? = nil,
                     checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> PagedFileIndexSnapshot {
        lastUsedDirectTreeSource = false
        guard let current = try database.current(), current.token == previous.manifest.token,
              current.root == replacement.root, current.token.generation < UInt64.max,
              token.generation == current.token.generation + 1 else { throw invalidIndex("paged commit has a stale parent") }
        let mappedRecovery: RecoveryState?
        if current.usesMappedBase {
            guard let prior = previous.identities, prior.token == current.token else {
                throw invalidIndex("mapped update identity generation mismatch")
            }
            mappedRecovery = try database.recoveryHeader()
            if let saved = mappedRecovery {
                guard saved.session == prior.session, saved.nextID == prior.nextID,
                      recoveryPathEqual(saved.binding.root, current.root) else {
                    throw invalidIndex("mapped update recovery identity mismatch")
                }
            }
        } else { mappedRecovery = nil }
        do {
            var changed = Set<String>()
            let packed = changes.count >= 4096 ? try CanonicalPathUniqueness(expectedCount: changes.count) : nil
            var validatedParents = Set<UInt32>()
            var parentLookup = replacement.entries.makePathLookup()
            for index in changes.indices {
                let path = changes.fullPath(at: index, root: replacement.root)
                guard changes.validPath(at: index) else {
                    throw invalidIndex("invalid or duplicate paged change path")
                }
                let unique: Bool
                if let packed {
                    unique = try packed.insert(path, ordinal: index) {
                        changes.fullPath(at: $0, root: replacement.root)
                    }
                } else { unique = changed.insert(path).inserted }
                guard unique else { throw invalidIndex("invalid or duplicate paged change path") }
                guard changes.entry(at: index) != nil else { continue }
                try replacement.entries.validateParents(of: path, lookup: &parentLookup, validated: &validatedParents)
            }
        }
        // Only a concrete complete coordinate batch proves that the immutable
        // final table includes every change. Keep arbitrary/incomplete/wrapped
        // batches on the established page validation path.
        var knownCompactionDecision: Bool?
        var canDeferQueryPages = false
        if prepared == nil, current.usesMappedBase, changes.count >= 4096, let priorIDs = previous.identities,
           previous.count == priorIDs.entryTable.count, previous.manifest.entryCount == previous.count,
           previous.pages.allSatisfy({ $0.entries.lineage == priorIDs.lineage }),
           CanonicalTreeMappedSource.hasStructuralChanges(changes, before: priorIDs.entryTable,
                after: replacement.entries, root: replacement.root) {
            let compact = CompactionPolicy.requiresCompaction(current, adding: 0) ||
                IdentityDelta.uncompressedByteLowerBound(changes).map({ CompactionPolicy.requiresCompaction(current, adding: $0) }) == true
            knownCompactionDecision = compact
            if compact {
                var ids = try priorIDs.applying(changes, root: replacement.root, entries: replacement.entries)
                ids.setToken(token)
                let state: RecoveryState?
                if let position { state = position.state(token: token, identities: ids) }
                else if let old = mappedRecovery {
                    guard old.token == current.token, old.session == ids.session else {
                        throw invalidIndex("mapped update recovery mismatch")
                    }
                    state = RecoveryState(token: token, session: ids.session, nextID: ids.nextID,
                        binding: old.binding, eventID: old.eventID, lastFullScan: old.lastFullScan,
                        hostScope: old.hostScope, volumeCheckpoint: old.volumeCheckpoint)
                } else { state = nil }
                let source = try CanonicalTreeMappedSource(entries: replacement.entries, identities: ids, token: token)
                let result = try commitMapped(source: source, root: replacement.root, coverage: replacement.coverage,
                    startedAt: startedAt, recovery: state, mode: "compaction", checkpoint: checkpoint).mappedSnapshot!
                lastUsedDirectTreeSource = true
                return result
            }
            // The concrete batch above owns both exact immutable views. A
            // record hint, forwarded witness or incomplete/path batch cannot
            // authorize skipping candidate-page validation. Check publication
            // shape as well before deferring it until the encoded-size decision.
            canDeferQueryPages = current.entryCount == previous.count &&
                recoveryPathEqual(previous.manifest.root, replacement.root) &&
                priorIDs.lineage == replacement.entries.lineage
        }
        var deferred: DeferredMappedDelta?
        if canDeferQueryPages, let priorIDs = previous.identities {
            var ids = try priorIDs.applying(changes, root: replacement.root, entries: replacement.entries)
            ids.setToken(token)
            let state: RecoveryState?
            if let position { state = position.state(token: token, identities: ids) }
            else if let old = mappedRecovery {
                guard old.token == current.token, old.session == ids.session else {
                    throw invalidIndex("mapped update recovery mismatch")
                }
                state = RecoveryState(token: token, session: ids.session, nextID: ids.nextID,
                    binding: old.binding, eventID: old.eventID, lastFullScan: old.lastFullScan,
                    hostScope: old.hostScope, volumeCheckpoint: old.volumeCheckpoint)
            } else { state = nil }
            switch try exactMappedDeltaDecision(changes, previous: previous, identities: ids, token: token, current: current) {
            case .compaction:
                let source = try CanonicalTreeMappedSource(entries: replacement.entries, identities: ids, token: token)
                let result = try commitMapped(source: source, root: replacement.root, coverage: replacement.coverage,
                    startedAt: startedAt, recovery: state, mode: "compaction", checkpoint: checkpoint).mappedSnapshot!
                lastUsedDirectTreeSource = true
                return result
            case .delta(let encoded):
                deferred = DeferredMappedDelta(identities: ids, recovery: state.map { RecoveryUpdate(state: $0) }, encoded: encoded)
            }
        }
        if let prepared {
            guard current.usesMappedBase, let ids = prepared.identities, let old = previous.identities,
                  ids.session == old.session, ids.nextID >= old.nextID,
                  ids.entryTable.sameStorageView(as: replacement.entries),
                  ids.token == prepared.manifest.token, recoveryPathEqual(prepared.manifest.root, replacement.root),
                  prepared.pages.allSatisfy({ $0.entries.lineage == ids.lineage }),
                  prepared.count == replacement.entries.count else {
                throw invalidIndex("buffered publication identity mismatch")
            }
        }
        let candidate = try prepared.map { (pages: $0.pages, report: $0.memoryUpdate) } ??
            previous.applying(changes, root: replacement.root, entries: replacement.entries)
        var identities: EntryIdentities?
        let recovery: RecoveryUpdate?
        if let deferred {
            identities = deferred.identities; recovery = deferred.recovery
        } else if current.usesMappedBase {
            identities = try prepared?.identities ?? previous.identities?.applying(changes, root: replacement.root, entries: replacement.entries)
            identities?.setToken(token)
            guard let identities else { throw invalidIndex("mapped update missing identities") }
            if let position { recovery = RecoveryUpdate(state: position.state(token: token, identities: identities)) }
            else if let old = mappedRecovery {
                guard old.token == current.token, old.session == identities.session else { throw invalidIndex("mapped update recovery mismatch") }
                recovery = RecoveryUpdate(state: RecoveryState(token: token, session: identities.session,
                    nextID: identities.nextID, binding: old.binding, eventID: old.eventID,
                    lastFullScan: old.lastFullScan, hostScope: old.hostScope, volumeCheckpoint: old.volumeCheckpoint))
            } else { recovery = nil }
        } else {
            identities = try previous.identities?.applying(changes, root: replacement.root, entries: replacement.entries)
            identities?.setToken(token)
            recovery = try identities.flatMap { ids in try position.map { try RecoveryUpdate.delta(token: token, changes: changes,
                previous: previous.identities!, identities: ids, entries: replacement.entries, position: $0) } }
        }
        guard candidate.pages.reduce(0, { $0 + $1.paths.count }) == replacement.entries.count else { throw invalidIndex("paged change count mismatch") }
        if current.usesMappedBase,
           knownCompactionDecision ?? (CompactionPolicy.requiresCompaction(current, adding: 0) ||
            IdentityDelta.uncompressedByteLowerBound(changes).map({ CompactionPolicy.requiresCompaction(current, adding: $0) }) == true) {
            return try commitMapped(pages: candidate.pages, identities: identities!, root: replacement.root,
                coverage: replacement.coverage, token: token, startedAt: startedAt, recovery: recovery?.state,
                mode: "compaction", checkpoint: checkpoint).mappedSnapshot!
        }
        let encoded: EncodedDelta
        if let deferred { encoded = deferred.encoded }
        else {
            encoded = try current.usesMappedBase ?
                IdentityDelta.encode(changes, previous: previous, identities: identities!, token: token) :
                SubtreeDelta.encode(changes, previous: previous, identities: identities, token: token)
        }
        let bytes = encoded.data
        let existing = current.deltas ?? []
        let manifest: IndexManifest
        if CompactionPolicy.requiresCompaction(current, adding: bytes.count) {
            if current.usesMappedBase {
                return try commitMapped(pages: candidate.pages, identities: identities!, root: replacement.root,
                    coverage: replacement.coverage, token: token, startedAt: startedAt, recovery: recovery?.state,
                    mode: "compaction", checkpoint: checkpoint).mappedSnapshot!
            }
            let file = try Segment.stage(pages: candidate.pages, root: replacement.root, directory: canonical)
            let name = token.identity.uuidString + ".emseg"
            try publishFile(file, name: name)
            manifest = IndexManifest(formatVersion: 1, token: token, root: replacement.root,
                startedAt: startedAt, completedAt: Date(), entryCount: replacement.entries.count,
                coverage: replacement.coverage, segment: name, segmentBytes: file.byteCount,
                normalization: current.normalization)
            try publishManifest(manifest, mode: "compaction", writtenBytes: file.byteCount,
                changedEntries: replacement.entries.count, recovery: recovery, checkpoint: checkpoint)
        } else {
            let name = token.identity.uuidString + ".emdelta"
            let journaled = CompactionPolicy.packsDeltas(current) && bytes.count <= 65_536
            let reference = DeltaReference(file: name, bytes: bytes.count, parent: current.token, token: token,
                changeCount: encoded.operations, entryCount: replacement.entries.count, journal: journaled ? true : nil)
            var references = existing + [reference]
            var writtenBytes = 0
            var packed = false
            // Stage packed payloads in memory until all cascading merges finish so
            // neither a >64 KiB 32nd delta nor an intermediate tier-1 pack is
            // F_FULLFSYNC'd to disk only to be immediately replaced and unlinked.
            var pendingPacks: [String: Data] = [:]
            if CompactionPolicy.packsDeltas(current) {
                while let range = DeltaPack.mergeRange(references, preserving: deltaPackBoundary) {
                    let (data, pack) = try DeltaPack.encode(references[range], directory: canonical) { item in
                        if item.file == name { return ImmutableColumn(Array(bytes)) }
                        if let staged = pendingPacks[item.file] { return ImmutableColumn(Array(staged)) }
                        if item.isJournaled { return try self.database.delta(item) }
                        return try ReadOnlyMapping(url: self.canonical.appendingPathComponent(item.file), expectedBytes: item.bytes).bytes
                    }
                    for item in references[range] { pendingPacks.removeValue(forKey: item.file) }
                    pendingPacks[pack.file] = data
                    references.replaceSubrange(range, with: [pack]); packed = true
                }
            }
            let deltaSurvived = references.contains(where: { $0.file == name })
            if deltaSurvived && !journaled {
                try publishFile(bytes, name: name)
                writtenBytes += bytes.count
            }
            for item in references {
                if let data = pendingPacks[item.file] {
                    try publishFile(data, name: item.file)
                    writtenBytes += data.count
                }
            }
            let journalDelta = journaled && deltaSurvived ? (bytes, reference) : nil
            if journalDelta != nil { writtenBytes += bytes.count }
            manifest = IndexManifest(formatVersion: current.usesMappedBase ?
                (references.contains(where: \.isJournaled) ? 6 : references.contains { $0.transactions != nil } ? 5 : 4) :
                existing.count >= 32 ? 3 : 2, token: token, root: replacement.root,
                startedAt: startedAt, completedAt: Date(), entryCount: replacement.entries.count,
                coverage: replacement.coverage, segment: current.segment, segmentBytes: current.segmentBytes,
                normalization: current.normalization,
                base: current.base ?? BaseSegmentReference(token: current.token, entryCount: current.entryCount), deltas: references)
            try publishManifest(manifest, mode: packed ? "deltaPack" : "delta", writtenBytes: writtenBytes,
                changedEntries: changes.count, recovery: recovery, journalDelta: journalDelta, checkpoint: checkpoint)
            lastWrite?.encodedOperations = encoded.operations; lastWrite?.subtreeMoves = encoded.moves
            lastWrite?.journalBytes = journalDelta?.0.count
        }
        return PagedFileIndexSnapshot(manifest: manifest, pages: candidate.pages, memoryUpdate: candidate.report, identities: identities)
    }

    /// Replace only the base/prefix, keeping all updates committed during preparation.
    /// A superseded prefix is discarded. Logical rows, IDs and event checkpoints do not change.
    func installCompaction(_ prepared: PreparedCompaction,
                           checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> IndexManifest? {
        try installCompactionState(prepared, checkpoint: checkpoint)?.manifest
    }
    func installCompactionState(_ prepared: PreparedCompaction,
                                checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> CompactionInstallation? {
        guard let current = try database.current(), current.root == prepared.root,
              let deltas = current.deltas, let index = deltas.firstIndex(where: { $0.token == prepared.token }),
              deltas[index].entryCount == prepared.count else { return nil }
        let tail = Array(deltas.dropFirst(index + 1))
        let name = prepared.token.identity.uuidString + ".emseg"
        guard current.usesMappedBase == (prepared.mapped != nil) else { return nil }
        let manifest = IndexManifest(formatVersion: current.usesMappedBase ?
            (tail.contains(where: \.isJournaled) ? 6 : tail.contains { $0.transactions != nil } ? 5 : 4) :
            tail.isEmpty ? 1 : tail.count > 32 ? 3 : 2, token: current.token, root: current.root,
            startedAt: current.startedAt, completedAt: current.completedAt, entryCount: current.entryCount,
            coverage: current.coverage, segment: name, segmentBytes: prepared.file.byteCount,
            normalization: current.normalization,
            base: tail.isEmpty ? nil : BaseSegmentReference(token: prepared.token, entryCount: prepared.count),
            deltas: tail.isEmpty ? nil : tail)
        let restored: RestoredIndex?
        if let base = prepared.mapped {
            restored = try PersistentIndexStore(directory: canonical).restoreMapped(manifest: manifest, base: base)
            if let state = try database.recoveryHeader() {
                guard state.token == manifest.token, let identities = restored!.mappedSnapshot?.identities,
                      state.session == identities.session, state.nextID == identities.nextID else {
                    throw invalidIndex("mapped compaction checkpoint mismatch")
                }
            }
        } else { restored = nil }
        try publishFile(prepared.file, name: name)
        try publishManifest(manifest, mode: "backgroundCompaction", writtenBytes: prepared.file.byteCount,
            changedEntries: 0, preserveRecovery: true, checkpoint: checkpoint)
        return CompactionInstallation(manifest: manifest, restored: restored)
    }

    /// Install only if the original base inode is still current. Newly committed
    /// tails are replayed before swapping storage; token, history and IDs stay
    /// unchanged. Existing mappings continue to own the original immutable inode.
    func installStorageCompression(_ prepared: PreparedStorageCompression) throws -> CompactionInstallation? {
        guard let current = try database.current(), current.usesMappedBase,
              current.segment == prepared.sourceName, current.segmentBytes == prepared.file.byteCount else { return nil }
        var original = stat()
        guard lstat(canonical.appendingPathComponent(current.segment).path, &original) == 0,
              original.st_dev == prepared.sourceDevice, original.st_ino == prepared.sourceInode else { return nil }
        let restored = try PersistentIndexStore(directory: canonical).restoreMapped(manifest: current, base: prepared.mapped)
        if let state = try database.recoveryHeader() {
            guard state.token == current.token, let identities = restored.mappedSnapshot?.identities,
                  state.session == identities.session, state.nextID == identities.nextID else {
                throw invalidIndex("compressed storage checkpoint mismatch")
            }
        }
        try publishFile(prepared.file, name: current.segment)
        lastWrite = StorageWriteReport(mode: "filesystemCompression", writtenBytes: prepared.file.byteCount,
            changedEntries: 0, activeFiles: current.storageFiles.count)
        return CompactionInstallation(manifest: current, restored: restored)
    }

    /// Used by initial publication, legacy migration and hard compaction. The
    /// staged base is fully decoded before the atomic manifest/header switch.
    func commitMapped(pages: [FilePage], identities: EntryIdentities, root: String, coverage: ScanCoverage,
                      token: SnapshotToken, startedAt: Date, recovery: RecoveryState?, mode: String = "mappedBase",
                      checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> RestoredIndex {
        let source = try MappedBaseSourceAdapter(pages: pages, identities: identities, root: root, token: token)
        return try commitMapped(source: source, root: root, coverage: coverage,
            startedAt: startedAt, recovery: recovery, mode: mode, checkpoint: checkpoint)
    }
    /// Both initial scan columns and existing publications use the same staging,
    /// full decode and atomic manifest/recovery transaction.
    func commitMapped<S: StreamedMappedBaseSource>(source: S, root: String, coverage: ScanCoverage,
                      startedAt: Date, recovery: RecoveryState?, mode: String = "mappedBase",
                      checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> RestoredIndex {
        let token = source.token
        let current = try database.current()
        let priorGeneration = current?.token.generation ?? 0
        guard priorGeneration < UInt64.max, token.generation == priorGeneration + 1 else { throw invalidIndex("mapped base stale generation") }
        if let recovery {
            guard recovery.token == token, recovery.session == source.stableSession, recovery.nextID == source.nextStableID,
                  recoveryPathEqual(recovery.binding.root, root) else { throw invalidIndex("mapped base recovery head mismatch") }
        }
        // Compress compaction rewrites inline (avoiding an immediate second full-base
        // rewrite + verification read 1s later), while keeping initial mappedBase
        // publication fast so first search results appear before idle compression.
        let file = try MappedBaseFormat.stage(source: source, directory: canonical, compress: mode == "compaction")
        let base = try MappedBaseFormat.decode(ReadOnlyMapping(url: file.url, expectedBytes: file.byteCount).bytes)
        let name = token.identity.uuidString + ".emseg"
        let manifest = IndexManifest(formatVersion: 4, token: token, root: root, startedAt: startedAt,
            completedAt: Date(), entryCount: source.count, coverage: coverage, segment: name,
            segmentBytes: file.byteCount, normalization: "NFC-lowercase-NFC-v1")
        let restored = try PersistentIndexStore(directory: canonical).restoreMapped(manifest: manifest, base: base)
        try publishFile(file, name: name)
        try publishManifest(manifest, mode: mode, writtenBytes: file.byteCount, changedEntries: source.count,
            recovery: recovery.map { RecoveryUpdate(state: $0) }, checkpoint: checkpoint)
        return restored
    }
    /// Removing rows alone leaves SQLite's allocated pages behind. Run only
    /// after a mapped publication is durable, with no writer transaction active.
    func reclaimMappedDatabase() throws {
        guard try database.current()?.usesMappedBase == true else { return }
        let free = try database.scalarInt("PRAGMA freelist_count"), pageSize = try database.scalarInt("PRAGMA page_size")
        guard free > 0, pageSize > 0, free >= 4 * 1024 * 1024 / pageSize else { return }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try database.execute("VACUUM")
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func commit(_ scanned: ScannedIndex, mode: String = "full", recovery: RecoveryUpdate? = nil, checkpoint: (CommitPoint) throws -> Void = { _ in }) throws -> FileIndexSnapshot {
        let bytes = Segment.encode(scanned), name = scanned.search.token.identity.uuidString + ".emseg"
        try publishFile(bytes, name: name)
        let manifest = IndexManifest(formatVersion: 1, token: scanned.search.token, root: scanned.root, startedAt: scanned.startedAt,
            completedAt: scanned.completedAt, entryCount: scanned.search.count, coverage: scanned.coverage,
            segment: name, segmentBytes: bytes.count, normalization: "NFC-lowercase-NFC-v1")
        return try publish(manifest, scanned: scanned, mode: mode, writtenBytes: bytes.count,
                           changedEntries: scanned.search.count, recovery: recovery, checkpoint: checkpoint)
    }
    private func publishFile(_ bytes: Data, name: String) throws {
        let temporary = canonical.appendingPathComponent(name + ".partial"), final = canonical.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writeDurably(bytes, to: temporary)
        guard rename(temporary.path, final.path) == 0 else { throw posixError("Publish immutable segment") }
        try syncDirectory()
    }
    private func publishFile(_ file: StagedSegment, name: String) throws {
        guard recoveryPathEqual(file.url.deletingLastPathComponent().path, canonical.path) else {
            throw invalidIndex("staging segment belongs to another store")
        }
        let temporary = canonical.appendingPathComponent(name + ".partial"), final = canonical.appendingPathComponent(name)
        guard link(file.url.path, temporary.path) == 0 else { throw posixError("Link prepared segment") }
        defer { unlink(temporary.path) }
        guard rename(temporary.path, final.path) == 0 else { throw posixError("Publish prepared segment") }
        try syncDirectory()
    }
    private func syncDirectory() throws {
        let fd = open(storage, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw posixError("Open index directory for synchronization") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posixError("Synchronize segment directory") }
    }
    private func publish(_ manifest: IndexManifest, scanned: ScannedIndex, mode: String, writtenBytes: Int,
                         changedEntries: Int, recovery: RecoveryUpdate? = nil, checkpoint: (CommitPoint) throws -> Void) throws -> FileIndexSnapshot {
        try publishManifest(manifest, mode: mode, writtenBytes: writtenBytes, changedEntries: changedEntries, recovery: recovery, checkpoint: checkpoint)
        return FileIndexSnapshot(manifest: manifest, search: scanned.search, parents: scanned.parents, metadata: scanned.metadata.materialized)
    }
    private func publishManifest(_ manifest: IndexManifest, mode: String, writtenBytes: Int,
                                 changedEntries: Int, recovery: RecoveryUpdate? = nil, preserveRecovery: Bool = false,
                                 journalDelta: (Data, DeltaReference)? = nil,
                                 checkpoint: (CommitPoint) throws -> Void) throws {
        try checkpoint(.segmentDurable)
        try database.execute("BEGIN IMMEDIATE")
        do {
            if let (bytes, reference) = journalDelta { try database.insertDelta(bytes, reference: reference) }
            if !preserveRecovery { try database.replaceRecovery(recovery, storeIdentities: !manifest.usesMappedBase) }
            try database.replace(manifest)
            try checkpoint(.beforeCommit)
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
        try checkpoint(.afterCommit)
        lastWrite = StorageWriteReport(mode: mode, writtenBytes: writtenBytes, changedEntries: changedEntries,
                                       activeFiles: manifest.storageFiles.count)
        try checkpoint(.beforeReclaim)
        // Appending a live delta cannot obsolete an earlier live file/row.
        // Avoid enumerating storage and journal rows on each small commit.
        // Use a 60-minute fallback deadline so it does not collide right before
        // the >=32-minute 32-commit deltaPack reclamation pass.
        let active = Set(manifest.storageFiles + (manifest.deltas ?? []).map(\.file))
        let elapsed = reclamationNow() - lastReclamationAt
        if let previous = reclaimedActiveFiles, previous.isSubset(of: active),
           elapsed >= 0, elapsed < 3_600_000 {
            reclaimedActiveFiles = active
        } else { lastWrite?.reclamation = collectGarbage() }
        try checkpoint(.afterReclaim)
    }

    /// Requires the writer lease. Failure never rolls back an already committed snapshot.
    @discardableResult
    func collectGarbage() -> ReclamationReport {
        reclamationPasses += 1
        reclaimedActiveFiles = nil
        var report = ReclamationReport()
        do {
            let lease: ReaderLease
            do { lease = try ReaderLease(directory: canonical, exclusive: true) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EWOULDBLOCK) {
                report.deferred = true; return report
            }
            try withExtendedLifetime(lease) {
                let manifest = try database.current()
                let active = Set(manifest?.storageFiles ?? [])
                for name in try FileManager.default.contentsOfDirectory(atPath: storage) {
                    guard !active.contains(name), Self.ownedSegmentName(name) else { continue }
                    let path = canonical.appendingPathComponent(name).path
                    var info = stat()
                    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { continue }
                    var stagingFD: Int32 = -1
                    defer { if stagingFD >= 0 { close(stagingFD) } }
                    if name.hasSuffix(".emstage") {
                        // O_RDWR expands UF_COMPRESSED before flock can reject
                        // this active stage, including its published hard link.
                        stagingFD = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                        guard stagingFD >= 0 else { continue }
                        // A stopped service's worker can outlive the writer lease.
                        // Active preparation keeps this per-inode lock until release.
                        guard flock(stagingFD, LOCK_EX | LOCK_NB) == 0 else { continue }
                        var opened = stat()
                        guard fstat(stagingFD, &opened) == 0, opened.st_dev == info.st_dev,
                              opened.st_ino == info.st_ino else { continue }
                    }
                    guard unlink(path) == 0 else { throw posixError("Reclaim obsolete segment") }
                    report.removedFiles += 1; report.removedBytes += info.st_size
                }
                if report.removedFiles > 0 { try syncDirectory() }
                let reclaimed = try database.pruneJournal(keeping: Set((manifest?.deltas ?? []).filter(\.isJournaled).map(\.file)))
                if reclaimed.rows > 0 {
                    report.removedJournalRows = reclaimed.rows
                    report.removedJournalBytes = reclaimed.bytes
                }
                reclaimedActiveFiles = active.union((manifest?.deltas ?? []).map(\.file))
                lastReclamationAt = reclamationNow()
            }
        } catch { report.error = String(describing: error) }
        return report
    }
    private static func ownedSegmentName(_ name: String) -> Bool {
        let pieces = name.split(separator: ".")
        guard pieces.count == 2 || (pieces.count == 3 && pieces[2] == "partial"),
              let uuid = UUID(uuidString: String(pieces[0])), uuid.uuidString == pieces[0] else { return false }
        return pieces[1] == "emseg" || pieces[1] == "emdelta" || pieces[1] == "empack" ||
            (pieces.count == 2 && pieces[1] == "emstage")
    }
}

private func writeDurably(_ data: Data, to url: URL) throws {
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw posixError("Create index segment") }
    defer { close(fd) }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let written = write(fd, bytes.baseAddress!.advanced(by: offset), min(bytes.count - offset, 1 << 20))
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw posixError("Write index segment") }
            offset += written
        }
    }
    guard fsync(fd) == 0, fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError("Synchronize index segment") }
}
