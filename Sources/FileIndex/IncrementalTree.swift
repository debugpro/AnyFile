import Foundation
import Darwin
import SearchCore

struct TreeEntry: Equatable {
    let metadata: EntryMetadata
    private var birthSeconds: Int64 = 0
    private var birthNanoseconds: Int64 = 0
    private var generation: UInt32 = 0
    private var links: UInt16 = 0
    let kind: UInt8
    private var observed = false
    // The observation's device/inode/type are already present in metadata.
    // Keep one copy; this record is 64 bytes instead of a nested optional object.
    var observation: EntryObservation? {
        get {
            guard observed else { return nil }
            return EntryObservation(object: ObjectObservation(device: metadata.device, inode: metadata.inode,
                birthSeconds: birthSeconds, birthNanoseconds: birthNanoseconds, generation: generation,
                type: metadata.mode & 0o170000), links: links)
        }
        set {
            if let value = newValue {
                // Untrusted persisted observations are checked by restoreObservation
                // before reaching this setter. Scanner observations come from one stat.
                precondition(value.object.device == metadata.device && value.object.inode == metadata.inode &&
                    value.object.type == metadata.mode & 0o170000, "observation belongs to a different object")
                birthSeconds = value.object.birthSeconds; birthNanoseconds = value.object.birthNanoseconds
                generation = value.object.generation; links = value.links; observed = true
            } else {
                birthSeconds = 0; birthNanoseconds = 0; generation = 0; links = 0; observed = false
            }
        }
    }
    init(kind: UInt8, metadata: EntryMetadata, observation: EntryObservation? = nil) {
        self.kind = kind; self.metadata = metadata; self.observation = observation
    }
    // Search segments store metadata only; observations are persisted separately with identities.
    static func == (lhs: TreeEntry, rhs: TreeEntry) -> Bool { lhs.kind == rhs.kind && lhs.metadata == rhs.metadata }
}

/// Paged compact working tree; explicit pack remains the full-sort reference/compaction path.
struct IncrementalTree {
    let root: String
    let storage: String
    var entries: EntryTable
    var coverage: ScanCoverage
    private var unreadablePaths: Set<String>
    private var untrackedErrors: Int
    private var pathChanges = ChangePathCapture()
    var changedPaths: Set<String> { pathChanges.paths }
    var requiresCoordinateChanges: Bool { pathChanges.requiresComparison }
    var capturedChangePathBytes: Int { pathChanges.utf8Bytes }
    private(set) var relocatedSubtrees = 0
    private(set) var recordReconciliationHint: RecordReconciliationHint?

    /// The durable transaction has consumed this batch. Drop its full paths and
    /// hash capacity instead of retaining them until another refresh. Keep the
    /// relocation diagnostic; the next refresh resets it independently.
    mutating func discardCommittedChanges() {
        pathChanges = ChangePathCapture()
        recordReconciliationHint = nil
    }

    /// A freshly mapped initial publication must retain every transient denied
    /// scope from its scan, not only the twenty persisted diagnostic samples.
    mutating func adoptScanCoverage(_ scan: ScanSummary) {
        precondition(recoveryPathEqual(root, scan.root))
        coverage = scan.coverage
        unreadablePaths = Set(scan.unreadablePaths ?? scan.coverage.samples.map(\.path))
        untrackedErrors = max(0, coverage.errors - unreadablePaths.count)
    }

    init(_ scanned: ScannedIndex, storage: String, paths suppliedPaths: [String]? = nil,
         onInsert: ((UInt64, Int) -> Void)? = nil) {
        root = scanned.root; self.storage = storage; coverage = scanned.coverage
        unreadablePaths = Set(scanned.unreadablePaths ?? scanned.coverage.samples.map(\.path))
        untrackedErrors = max(0, scanned.coverage.errors - unreadablePaths.count)
        precondition(suppliedPaths == nil || suppliedPaths!.count == scanned.search.count)
        entries = EntryTable(root: root)
        var nodes: [UInt64] = []; nodes.reserveCapacity(scanned.search.count)
        for row in 0..<scanned.search.count {
            let parent = scanned.parents[row]
            nodes.append(entries.insert(name: scanned.search.name(at: row),
                entry: TreeEntry(kind: scanned.search.kind(at: row), metadata: scanned.metadata[row], observation: scanned.observations?[row]),
                parent: parent == UInt32.max ? 0 : nodes[Int(parent)]))
            onInsert?(nodes.last!, row)
        }
    }

    init(decoded: DecodedSegment, storage: String, onInsert: ((UInt64, Int) -> Void)? = nil) throws {
        root = decoded.manifest.root; self.storage = storage; coverage = decoded.manifest.coverage
        unreadablePaths = Set(coverage.samples.map(\.path))
        untrackedErrors = max(0, coverage.errors - unreadablePaths.count)
        entries = try EntryTable(decoded: decoded)
        if let onInsert { for row in 0..<decoded.search.count { onInsert(UInt64(row + 1), row) } }
    }
    init(manifest: IndexManifest, base: ValidatedMappedBase, storage: String) throws {
        root = manifest.root; self.storage = storage; coverage = manifest.coverage
        unreadablePaths = Set(coverage.samples.map(\.path))
        untrackedErrors = max(0, coverage.errors - unreadablePaths.count)
        entries = try EntryTable(root: root, base: base.hierarchy, records: base.records, identities: base.identities)
    }

    /// Apply a full scan to the newest published tree, keeping its local coordinate
    /// space and immutable backing for unchanged rows. Only row coordinates and a
    /// seen bitmap cover the whole scan; full paths are retained only for changes.
    init(reconciling scanned: ScannedIndex, previous: IncrementalTree) throws {
        try self.init(reconciling: .full(scanned), previous: previous)
    }

    init(reconciling scan: DirectoryScan, previous: IncrementalTree, captureChangedPaths: Bool = true,
         changeBudget: ChangePathBudget? = nil) throws {
        let scanned = scan.summary
        guard recoveryPathEqual(scanned.root, previous.root) else {
            throw invalidIndex("reconciliation scan root mismatch")
        }
        self = previous
        recordReconciliationHint = nil
        coverage = scanned.coverage
        unreadablePaths = Set(scanned.unreadablePaths ?? scanned.coverage.samples.map(\.path))
        untrackedErrors = max(0, coverage.errors - unreadablePaths.count)
        pathChanges = ChangePathCapture(budget: changeBudget); relocatedSubtrees = 0
        var rows: [UInt32] = []; rows.reserveCapacity(scanned.count)
        var seen = [UInt64](repeating: 0, count: (entries.coordinateLimit + 63) / 64)
        // A bounded selector is useful only when the existing coordinate graph
        // survives unchanged. Allocation waits for the first changed record.
        let selectorWords = (previous.entries.coordinateLimit + 63) / 64
        var recordOnly = (!captureChangedPaths || changeBudget != nil) &&
            scanned.count == previous.entries.count && selectorWords <= 1_048_576
        var dirtyWords: [UInt64]?
        var dirtyCount = 0
        try scan.forEachRow { name, parentRow, entry in
            let row = rows.count
            guard parentRow == UInt32.max || Int(parentRow) < row else {
                throw invalidIndex("reconciliation parent order")
            }
            let parent = parentRow == UInt32.max ? 0 : rows[Int(parentRow)]
            guard parent == 0 || entries.entry(atNode: UInt64(parent))?.metadata.isDirectory == true else {
                throw invalidIndex("reconciliation parent is not a directory")
            }
            guard IdentityNode.validName(name) else { throw invalidIndex("reconciliation name") }
            let update = entries.reconcile(name: name, entry: entry, parent: parent)
            let word = Int(update.id >> 6), bit = UInt64(1) << (update.id & 63)
            if word >= seen.count { seen.append(contentsOf: repeatElement(0, count: word + 1 - seen.count)) }
            guard seen[word] & bit == 0 else { throw invalidIndex("duplicate reconciliation edge") }
            seen[word] |= bit; rows.append(update.id)
            if captureChangedPaths && update.changed && !pathChanges.requiresComparison {
                pathChanges.insert(entries.path(atNode: UInt64(update.id))!)
            }
            if recordOnly && update.changed {
                if let old = previous.entries.entry(atNode: UInt64(update.id)),
                   old.metadata.isDirectory == entry.metadata.isDirectory, word < selectorWords {
                    if dirtyWords == nil { dirtyWords = [UInt64](repeating: 0, count: selectorWords) }
                    if dirtyWords![word] & bit == 0 { dirtyWords![word] |= bit; dirtyCount += 1 }
                } else { recordOnly = false; dirtyWords = nil }
            }
        }
        // Defer removals until all scan coordinates are bound. Deleted slots cannot
        // be recycled into the seen set during the scan; the old view stays intact.
        previous.entries.forEachPresentNode { id in
            guard seen[Int(id >> 6)] & (UInt64(1) << (id & 63)) == 0 else { return }
            recordOnly = false; dirtyWords = nil
            if captureChangedPaths && !pathChanges.requiresComparison {
                pathChanges.insert(previous.entries.path(atNode: UInt64(id))!)
            }
            entries.remove(atNode: id)
        }
        if recordOnly {
            recordReconciliationHint = RecordReconciliationHint(before: previous.entries, after: entries,
                words: dirtyWords ?? [], changedCount: dirtyCount)
        }
    }

    func normalizedEventPath(_ raw: String) -> String? {
        var path = root == "/" ? WholeDiskLayout.logicalPath(raw) : raw
        if path.hasPrefix("/System/Volumes/Data/"), !inside(path, root) {
            path = String(path.dropFirst("/System/Volumes/Data".count))
        }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard inside(path, root), !inside(path, storage), !coverage.excludedPaths.contains(where: { inside(path, $0) }) else { return nil }
        return path
    }

    /// Reconcile paths, including whole subtrees on directory events/renames. No symlink traversal.
    /// On any failure the caller discards this copy and keeps the published snapshot.
    mutating func refresh(paths: Set<String>, limit: Int, bestEffort: Bool = false,
                          shallowDirectories: Set<String> = [], relocatingStorageFrom previousStorage: String? = nil,
                          changeBudget: ChangePathBudget? = nil) throws -> Int {
        // A refresh can change paths or recycle slots. Drop the captured after
        // view before mutation and let the complete reconciliation route compare
        // the final generation, including every late event.
        recordReconciliationHint = nil
        let before = entries
        pathChanges = ChangePathCapture(budget: changeBudget)
        relocatedSubtrees = 0
        var paths = paths, directoryMetadata = Set<String>()
        if let previousStorage {
            guard previousStorage != storage, previousStorage != root, storage != root else {
                throw invalidIndex("invalid storage relocation")
            }
            // The destination may have been an ordinary, indexed folder before
            // the move. Remove those rows even though live events now exclude it.
            coverage.excludedPaths.removeAll { recoveryPathEqual($0, previousStorage) }
            if inside(storage, root), !coverage.excludedPaths.contains(storage) { coverage.excludedPaths.append(storage) }
            coverage.excludedPaths.sort()
            removeSubtreeEntries(at: storage)
            mergeIssues(scope: storage, paths: [], samples: [])
            // The source is no longer excluded. It may be absent, reused by the
            // user, or retained as a cross-volume backup; inspect that scope only.
            if let previous = normalizedEventPath(previousStorage) { paths.insert(previous) }
        }
        let shallowInspected = try expandDirectoryHistory(shallowDirectories, paths: &paths,
            metadata: &directoryMetadata, bestEffort: bestEffort)
        var scopes = Set<String>()
        func enclosingScope(_ path: String) -> String {
            var scope = path
            var parent = (scope as NSString).deletingLastPathComponent
            while parent != root && inside(parent, root) {
                var info = stat()
                if entries[parent]?.metadata.isDirectory != true || lstat(parent, &info) != 0 || info.st_mode & S_IFMT != S_IFDIR {
                    scope = parent
                }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return scope
        }
        for path in paths { scopes.insert(enclosingScope(path)) }
        // A replayed source event may describe an already-completed move whose
        // destination callback is still pending. Discover it before dropping the
        // source's identity. Validate the full observation, never inode alone;
        // hard links, unsupported volumes and inaccessible paths fall back to the
        // normal event-driven refresh. Only affected entries incur this lookup.
        for source in Array(scopes) {
            var info = stat()
            guard lstat(source, &info) != 0, errno == ENOENT || errno == ENOTDIR,
                  let observation = before[source]?.observation,
                  let resolved = MovedEntryResolver.path(for: observation, missingPath: source),
                  let destination = normalizedEventPath(resolved), destination != source, destination != root,
                  lstat(destination, &info) == 0 else { continue }
            let current = EntryObservation(info)
            guard current.canCorrelateMove, current.object == observation.object else { continue }
            scopes.insert(enclosingScope(destination))
        }
        let sorted = scopes.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var selected: [String] = []
        for path in sorted {
            if selected.last.map({ inside(path, $0) }) != true { selected.append(path) }
        }
        // Correlate only unique, observed directory moves whose old path is gone.
        // We still scan the destination; moving the cached edge is not evidence that
        // descendants were unchanged while the service was catching up.
        var missing: [ObjectObservation: [String]] = [:], added: [ObjectObservation: [String]] = [:]
        for path in selected {
            var info = stat()
            if lstat(path, &info) != 0 {
                if (errno == ENOENT || errno == ENOTDIR), let observed = before[path]?.observation,
                   observed.object.type == UInt32(S_IFDIR), observed.canCorrelateMove {
                    missing[observed.object, default: []].append(path)
                }
            } else if before[path] == nil, info.st_mode & S_IFMT == S_IFDIR {
                let observed = EntryObservation(info)
                if observed.canCorrelateMove { added[observed.object, default: []].append(path) }
            }
        }
        for (object, sources) in missing {
            guard sources.count == 1, let destinations = added[object], destinations.count == 1 else { continue }
            let source = sources[0], destination = destinations[0]
            let oldPaths = pathChanges.budget == nil ? entries.subtree(at: source) : []
            let oldEntries = entries
            do {
                try entries.moveSubtree(from: source, to: destination)
                if pathChanges.budget == nil {
                    pathChanges.formUnion(oldPaths)
                    pathChanges.formUnion(oldPaths.map { destination + $0.dropFirst(source.count) })
                } else if !pathChanges.requiresComparison {
                    let complete = oldEntries.visitSubtreePaths(at: source) { path in
                        pathChanges.insert(path)
                        if !pathChanges.requiresComparison {
                            pathChanges.insert(destination + path.dropFirst(source.count))
                        }
                        return !pathChanges.requiresComparison
                    }
                    if !complete && !pathChanges.requiresComparison { pathChanges.spill() }
                }
                relocatedSubtrees += 1
            } catch { /* Normal subtree reconciliation remains the conservative fallback. */ }
        }
        var inspected = shallowInspected
        for path in selected {
            guard path != root else { throw invalidIndex("root event requires reconciliation") }
            var info = stat()
            if lstat(path, &info) != 0 {
                if errno == ENOENT || errno == ENOTDIR {
                    removeSubtreeEntries(at: path)
                    if bestEffort { mergeIssues(scope: path, paths: [], samples: []) }
                    continue
                }
                if bestEffort && (errno == EACCES || errno == EPERM) {
                    let issue = ScanIssue(path: path, message: posixError("Refresh \(path)").localizedDescription)
                    mergeIssues(scope: path, paths: [path], samples: [issue]); continue
                }
                throw posixError("Refresh \(path)")
            }
            inspected += 1
            if info.st_mode & S_IFMT == S_IFDIR {
                inspected += try refreshDirectory(path, info: info, limit: limit, bestEffort: bestEffort)
            } else {
                if bestEffort && entries.count >= limit && entries.subtreeNodes(at: path).isEmpty {
                    coverage.reachedLimit = true; continue
                }
                removeSubtreeEntries(at: path, keepingRoot: true)
                set(path, Self.entry(path, info))
                if bestEffort { mergeIssues(scope: path, paths: [], samples: []) }
                guard entries.count <= limit else { throw invalidIndex("incremental update exceeds --limit") }
            }
        }
        // A child create/delete changes its parents' metadata even if the OS sends
        // only a file event. Refresh ancestor metadata without enumerating siblings.
        // Recursive scopes already reconcile their complete metadata. Discard
        // shallow observations superseded by a move/removal in this same batch.
        var ancestors = Set(directoryMetadata.filter { path in !selected.contains(where: { inside(path, $0) }) })
        for path in selected {
            var parent = (path as NSString).deletingLastPathComponent
            while parent != root && inside(parent, root) {
                ancestors.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        for parent in ancestors {
            var info = stat()
            if lstat(parent, &info) != 0 {
                if bestEffort && (errno == EACCES || errno == EPERM) {
                    mergeIssues(scope: parent, paths: [parent], samples: [ScanIssue(path: parent, message: posixError("Refresh parent metadata").localizedDescription)])
                    continue
                }
                throw posixError("Refresh parent metadata")
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw invalidIndex("parent changed during reconciliation") }
            set(parent, Self.entry(parent, info)); inspected += 1
        }
        let after = entries
        pathChanges.retain { !observedEqual(before[$0], after[$0]) }
        return inspected
    }

    /// Preserve the original path semantics for unbounded callers. Bounded
    /// refreshes retain only temporary UInt32 coordinates for deletion, and
    /// stop expanding paths as soon as the complete-comparison route is needed.
    private mutating func removeSubtreeEntries(at path: String, keepingRoot: Bool = false) {
        if pathChanges.budget == nil {
            for key in entries.subtree(at: path) where !keepingRoot || key != path { set(key, nil) }
            return
        }
        let captured = entries
        let ids = captured.subtreeNodes(at: path)
        guard !ids.isEmpty else { return }
        let root = captured.localNode(at: path).map(UInt32.init)
        if root == nil { pathChanges.spill() }
        else if let actual = captured.pathUTF8(atNode: UInt64(root!)), !recoveryPathEqual(actual, path) {
            pathChanges.spill()
        }
        for id in ids where !keepingRoot || id != root {
            if !pathChanges.requiresComparison, let oldPath = captured.pathUTF8(atNode: UInt64(id)) {
                pathChanges.insert(oldPath)
            }
            entries.remove(atNode: id)
        }
    }

    /// Directory-level history can retain a parent change after a short-lived
    /// file's individual creation/removal has been coalesced away. Compare only
    /// direct children; unchanged subtrees never enter the recursive refresh.
    private mutating func expandDirectoryHistory(_ directories: Set<String>, paths: inout Set<String>,
                                                 metadata: inout Set<String>, bestEffort: Bool) throws -> Int {
        var inspected = 0
        for directory in directories.sorted(by: recoveryPathPrecedes) {
            guard normalizedEventPath(directory) != nil,
                  !paths.contains(where: { inside(directory, $0) }) else { continue }
            var info = stat()
            if lstat(directory, &info) != 0 {
                let code = errno
                if directory != root && (code == ENOENT || code == ENOTDIR) { paths.insert(directory); continue }
                let error = posixError("Inspect history directory")
                if !bestEffort { throw error }
                recordShallowIssue(directory, error); continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                if directory == root { throw invalidIndex("history root is no longer a directory") }
                paths.insert(directory); continue
            }
            let parent: UInt32
            if directory == root { parent = 0 }
            else if let node = entries.localNode(at: directory),
                    let old = entries.entry(atNode: node), old.metadata.isDirectory,
                    old.observation?.object == EntryObservation(info).object {
                parent = UInt32(node)
                metadata.insert(directory)
            } else { paths.insert(directory); continue }
            var unseen = Set(entries.directChildNodes(of: directory))
            do {
                let reader = try BulkDirectoryReader(path: directory, expected: info)
                while let item = try reader.next() {
                    inspected += 1
                    let path = (directory == "/" ? "" : directory) + "/" + item.name
                    guard normalizedEventPath(path) != nil else { continue }
                    let node = entries.childNode(name: item.name, parent: parent)
                    if item.error == ENOENT || item.error == ENOTDIR { continue }
                    if let node { unseen.remove(node) }
                    guard item.error == 0, let observed = item.info else {
                        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(item.error == 0 ? EIO : item.error),
                            userInfo: [NSLocalizedDescriptionKey: "Read history directory child"])
                        if !bestEffort { throw error }
                        recordShallowIssue(path, error); continue
                    }
                    let entry = TreeEntry(kind: FileEntryKind.classify(mode: UInt32(observed.st_mode), name: item.name),
                        metadata: EntryMetadata(device: UInt64(UInt32(bitPattern: observed.st_dev)), inode: UInt64(observed.st_ino),
                            size: UInt64(max(0, observed.st_size)), modificationSeconds: Int64(observed.st_mtimespec.tv_sec),
                            modificationNanoseconds: UInt32(observed.st_mtimespec.tv_nsec), mode: UInt32(observed.st_mode)),
                        observation: EntryObservation(observed))
                    let old = node.flatMap { entries.entry(atNode: UInt64($0)) }
                    if !entry.metadata.isDirectory { clearShallowIssue(path) }
                    guard !observedEqual(old, entry) else { continue }
                    if let old, old.metadata.isDirectory, entry.metadata.isDirectory,
                       old.observation?.object == entry.observation?.object {
                        // A child directory's own metadata changed. Its child
                        // changes have their own directory event, or MustScanSubDirs.
                        metadata.insert(path)
                    } else { paths.insert(path) }
                }
                for node in unseen {
                    if let path = entries.path(atNode: UInt64(node)) { paths.insert(path) }
                }
                clearShallowIssue(directory)
            } catch {
                if !bestEffort { throw error }
                // An incomplete listing is never evidence that unseen children
                // were deleted. Keep all prior coverage below this directory.
                recordShallowIssue(directory, error)
            }
        }
        return inspected
    }

    private mutating func recordShallowIssue(_ path: String, _ error: Error) {
        if unreadablePaths.insert(path).inserted {
            coverage.errors = untrackedErrors + unreadablePaths.count
            if coverage.samples.count < 20 { coverage.samples.append(ScanIssue(path: path, message: error.localizedDescription)) }
        }
    }
    private mutating func clearShallowIssue(_ path: String) {
        guard unreadablePaths.remove(path) != nil else { return }
        coverage.errors = untrackedErrors + unreadablePaths.count
        coverage.samples.removeAll { recoveryPathEqual($0.path, path) }
    }

    private mutating func refreshDirectory(_ path: String, info: stat, limit: Int, bestEffort: Bool) throws -> Int {
        let oldNodes = entries.subtreeNodes(at: path)
        let outsideCount = entries.count - oldNodes.count
        if outsideCount >= limit && bestEffort { coverage.reachedLimit = true; return 0 }
        guard outsideCount < limit else { throw invalidIndex("incremental update exceeds --limit") }
        let scan = try DirectoryIndexer.referencedScan(root: path, excluding: storage,
            limit: max(1, limit - outsideCount - 1), strict: !bestEffort, reference: entries,
            additionalExclusions: coverage.excludedPaths, allowUnreadableRoot: bestEffort,
            capacityHint: max(0, oldNodes.count - 1))
        guard recoveryPathEqual(scan.summary.root, path) else { throw invalidIndex("directory changed during reconciliation") }
        let uncertain = scan.summary.unreadablePaths ?? []
        let preserveAll = bestEffort && (scan.summary.coverage.reachedLimit || uncertain.contains(path))
        // Build on shared coordinates. Unchanged names and records remain mapped;
        // only changed paths are expanded for the existing atomic commit interface.
        var candidate = entries
        var changes = ChangePathCapture(budget: pathChanges.budget)
        if pathChanges.requiresComparison { changes.spill() }
        let rootEntry = Self.entry(path, info)
        if !observedEqual(candidate[path], rootEntry) { candidate[path] = rootEntry; changes.insert(path) }
        guard let rootNode = candidate.localNode(at: path).map(UInt32.init) else { throw invalidIndex("missing subtree root") }
        var seen = [UInt64](repeating: 0, count: (candidate.coordinateLimit + 63) / 64)
        func mark(_ id: UInt32) throws {
            let word = Int(id >> 6), bit = UInt64(1) << (id & 63)
            if word >= seen.count { seen.append(contentsOf: repeatElement(0, count: word + 1 - seen.count)) }
            guard seen[word] & bit == 0 else { throw invalidIndex("duplicate subtree scan edge") }
            seen[word] |= bit
        }
        try mark(rootNode)
        var rows: [UInt32] = []; rows.reserveCapacity(scan.summary.count)
        try scan.forEachRow { name, parentRow, entry in
            guard parentRow == .max || Int(parentRow) < rows.count, IdentityNode.validName(name) else {
                throw invalidIndex("invalid subtree scan parent/name")
            }
            let parent = parentRow == .max ? rootNode : rows[Int(parentRow)]
            guard candidate.entry(atNode: UInt64(parent))?.metadata.isDirectory == true else {
                throw invalidIndex("subtree scan parent is not a directory")
            }
            let update = candidate.reconcile(name: name, entry: entry, parent: parent)
            try mark(update.id); rows.append(update.id)
            if update.changed && !changes.requiresComparison { changes.insert(candidate.path(atNode: UInt64(update.id))!) }
        }
        var removed: [UInt32] = []
        if !preserveAll {
            for id in oldNodes where seen[Int(id >> 6)] & (UInt64(1) << (id & 63)) == 0 {
                if bestEffort && !uncertain.isEmpty {
                    let oldPath = entries.path(atNode: UInt64(id))!
                    if uncertain.contains(where: { inside(oldPath, $0) }) { continue }
                }
                removed.append(id)
            }
        }
        if candidate.count - removed.count > limit {
            if bestEffort { coverage.reachedLimit = true; return 0 }
            throw invalidIndex("incremental update exceeds --limit")
        }
        // Do not recycle removed coordinates until all scanned rows have been bound.
        for id in removed {
            if !changes.requiresComparison { changes.insert(entries.path(atNode: UInt64(id))!) }
            candidate.remove(atNode: id)
        }
        entries = candidate; pathChanges.merge(changes)
        if bestEffort {
            if scan.summary.coverage.reachedLimit { coverage.reachedLimit = true }
            else { mergeIssues(scope: path, paths: uncertain, samples: scan.summary.coverage.samples) }
        }
        return scan.summary.count
    }

    private mutating func mergeIssues(scope: String, paths: [String], samples: [ScanIssue]) {
        if unreadablePaths.isEmpty && paths.isEmpty && coverage.errors == 0 { return }
        unreadablePaths = Set(unreadablePaths.filter { !inside($0, scope) })
        unreadablePaths.formUnion(paths)
        coverage.errors = untrackedErrors + unreadablePaths.count
        var messages = Dictionary(coverage.samples.filter { !inside($0.path, scope) }.map { ($0.path, $0) }, uniquingKeysWith: { _, last in last })
        for sample in samples { messages[sample.path] = sample }
        coverage.samples = Array(messages.values.sorted { $0.path < $1.path }.prefix(20))
    }

    private mutating func set(_ path: String, _ entry: TreeEntry?) {
        if !observedEqual(entries[path], entry) { entries[path] = entry; pathChanges.insert(path) }
    }

    private static func entry(_ path: String, _ info: stat) -> TreeEntry {
        let mode = info.st_mode & S_IFMT
        let kind: UInt8 = mode == S_IFDIR ? 1 : mode == S_IFLNK ? 2 : mode == S_IFREG ?
            (["png", "jpg", "jpeg", "heic"].contains((path as NSString).pathExtension.lowercased()) ? 4 : 3) : 0
        return TreeEntry(kind: kind, metadata: EntryMetadata(device: UInt64(UInt32(bitPattern: info.st_dev)),
            inode: UInt64(info.st_ino), size: UInt64(max(0, info.st_size)), modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: UInt32(info.st_mtimespec.tv_nsec), mode: UInt32(info.st_mode)), observation: EntryObservation(info))
    }

    func pack(token: SnapshotToken, startedAt: Date) throws -> ScannedIndex {
        var builder = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = []
        var rows: [String: UInt32] = [root: UInt32.max]
        for (path, entry) in entries.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
            guard let parent = rows[(path as NSString).deletingLastPathComponent] else {
                throw invalidIndex("missing parent while packing \(path)")
            }
            if entry.metadata.isDirectory { rows[path] = UInt32(metadata.count) }
            try builder.append(name: (path as NSString).lastPathComponent, kind: entry.kind)
            parents.append(parent); metadata.append(entry.metadata)
        }
        return ScannedIndex(root: root, startedAt: startedAt, completedAt: Date(), coverage: coverage,
                            search: builder.finish(token: token), parents: parents, metadata: metadata)
    }
}

func observedEqual(_ a: TreeEntry?, _ b: TreeEntry?) -> Bool {
    a == b && a?.observation == b?.observation
}

/// Only the reconciliation producer in this file can issue a selector. Strong
/// before/after views invalidate it after any later semantic table mutation.
final class RecordReconciliationHint {
    private let before: EntryTable
    private let after: EntryTable
    private let words: [UInt64]
    let changedCount: Int
    fileprivate init(before: EntryTable, after: EntryTable, words: [UInt64], changedCount: Int) {
        self.before = before; self.after = after; self.words = words; self.changedCount = changedCount
    }
    func matches(before old: EntryTable, after new: EntryTable) -> Bool {
        before.sameStorageView(as: old) && after.sameStorageView(as: new)
    }
    func contains(_ local: UInt32) -> Bool {
        let word = Int(local >> 6)
        return word < words.count && words[word] & (UInt64(1) << (local & 63)) != 0
    }
}

func inside(_ path: String, _ directory: String) -> Bool {
    if path == directory { return true }
    let prefix = directory == "/" ? "/" : directory + "/"
    // A filename may begin with a combining scalar, joining the preceding
    // slash into one Swift Character. Filesystem separators are bytes, not
    // grapheme boundaries. Preserve the existing canonical-equivalence case.
    return path.hasPrefix(prefix) || path.utf8.starts(with: prefix.utf8)
}
