import Foundation
import Darwin
import SearchCore

public enum DirectoryIndexer {
    enum Traversal { case bulk, bulkSerial, fts }

    static func scan(root path: String, excluding storage: String, limit: Int, strict: Bool,
                     token: SnapshotToken, additionalExclusions: [String] = [], allowUnreadableRoot: Bool = false,
                     traversal: Traversal = .bulk,
                     progress: ((Int) -> Void)? = nil) throws -> ScannedIndex {
        var builder = SnapshotBuilder(), parents: [UInt32] = []
        var records = CompressedScanRecordBuilder()
        let summary = try walk(root: path, excluding: storage, limit: limit, strict: strict,
            additionalExclusions: additionalExclusions, allowUnreadableRoot: allowUnreadableRoot,
            traversal: traversal, foreground: true, progress: progress,
            appendPrepared: { names, globalParents, pending in
                try builder.append(contentsOf: names, rows: 0..<globalParents.count)
                parents.append(contentsOf: globalParents)
                for item in pending.prefix(globalParents.count) {
                    try records.append(item.entry)
                }
            }) { name, parent, entry in
            try builder.append(name: name, kind: entry.kind)
            parents.append(parent); try records.append(entry)
        }
        let search = builder.finish(token: token)
        let encoded = try records.finish(kinds: search.columns.kinds)
        return ScannedIndex(root: summary.root, startedAt: summary.startedAt, completedAt: summary.completedAt,
            coverage: summary.coverage, search: search, parents: parents, encodedRecords: encoded,
            unreadablePaths: summary.unreadablePaths)
    }

    static func referencedScan(root path: String, excluding storage: String, limit: Int, strict: Bool,
                               reference: EntryTable, additionalExclusions: [String] = [], allowUnreadableRoot: Bool = false,
                               capacityHint: Int? = nil, progress: ((Int) -> Void)? = nil) throws -> ReferencedScan {
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve reference scan root") }
        let canonicalPath = String(cString: resolved); free(resolved)
        let isRoot = recoveryPathEqual(canonicalPath, reference.root)
        let coordinate = isRoot ? 0 : reference.localNode(at: canonicalPath).map(UInt32.init) ?? .max
        var builder = ReferencedScanBuilder(reference: reference, rootNode: coordinate,
            capacityHint: capacityHint ?? (isRoot ? reference.count : 0))
        let summary = try walk(root: path, excluding: storage, limit: limit, strict: strict,
            additionalExclusions: additionalExclusions, allowUnreadableRoot: allowUnreadableRoot, progress: progress) {
            try builder.append(name: $0, parent: $1, entry: $2)
        }
        guard recoveryPathEqual(summary.root, canonicalPath), inside(summary.root, reference.root) else { throw invalidIndex("reference scan root changed") }
        return try builder.finish(summary: summary)
    }

    private static func walk(root path: String, excluding storage: String, limit: Int, strict: Bool,
                             additionalExclusions: [String] = [], allowUnreadableRoot: Bool = false,
                             traversal: Traversal = .bulk, foreground: Bool = false, progress: ((Int) -> Void)? = nil,
                             appendPrepared: ParallelDirectoryScanner.PreparedAppend? = nil,
                             append: (String, UInt32, TreeEntry) throws -> Void) throws -> ScanSummary {
        guard limit > 0 else { throw SearchError.invalidRequest("--limit must be positive") }
        switch traversal {
        case .bulk:
            return try ParallelDirectoryScanner.walk(root: path, excluding: storage, limit: limit, strict: strict,
                additionalExclusions: additionalExclusions, allowUnreadableRoot: allowUnreadableRoot,
                workers: min(foreground ? 8 : 4, ProcessInfo.processInfo.activeProcessorCount),
                foreground: foreground, progress: progress, appendPrepared: appendPrepared, append: append)
        case .bulkSerial:
            return try BulkDirectoryScanner.walk(root: path, excluding: storage, limit: limit, strict: strict,
                additionalExclusions: additionalExclusions, allowUnreadableRoot: allowUnreadableRoot,
                progress: progress, append: append)
        case .fts:
            return try walkFTS(root: path, excluding: storage, limit: limit, strict: strict,
                additionalExclusions: additionalExclusions, allowUnreadableRoot: allowUnreadableRoot,
                progress: progress, append: append)
        }
    }

    static func walkFTS(root path: String, excluding storage: String, limit: Int, strict: Bool,
                             additionalExclusions: [String] = [], allowUnreadableRoot: Bool = false,
                             progress: ((Int) -> Void)? = nil,
                             append: (String, UInt32, TreeEntry) throws -> Void) throws -> ScanSummary {
        // A zero remaining capacity is used by the bounded-depth bulk fallback:
        // still inspect whether the subtree is empty before reporting a limit.
        guard limit >= 0 else { throw SearchError.invalidRequest("--limit must be positive") }
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve root") }
        defer { free(resolved) }
        let rootPath = String(cString: resolved)
        guard rootPath != storage, !rootPath.hasPrefix(storage + "/") else {
            throw SearchError.invalidRequest("The index root cannot be inside its own storage directory")
        }
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else { throw posixError("Read root metadata") }
        guard rootStat.st_mode & S_IFMT == S_IFDIR else { throw SearchError.invalidRequest("Root must be a directory") }
        let startedAt = Date()
        var coverage = ScanCoverage()
        var unreadablePaths: [String] = []
        func record(_ path: String, _ error: Error) { coverage.record(path, error); unreadablePaths.append(path) }
        let exclusions = Set([storage] + additionalExclusions + (rootPath == "/" ? WholeDiskLayout.exclusions : []))
        coverage.excludedPaths = exclusions.filter { inside($0, rootPath) }.sorted()
        // Physical traversal returns lstat metadata with each entry. NOCHDIR is
        // essential: indexing runs beside searches and must not change process cwd.
        // Do not use XDEV: whole-disk scans must still visit mounted volumes.
        var roots: [UnsafeMutablePointer<CChar>?] = [resolved, nil]
        guard let traversal = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw posixError("Enumerate root") }
        defer { fts_close(traversal) }
        var count = 0
        while true {
            errno = 0
            guard let node = fts_read(traversal) else {
                if errno != 0 { throw posixError("Read directory traversal") }
                break
            }
            let visit = Int32(node.pointee.fts_info), isRoot = node.pointee.fts_level == 0
            if visit == FTS_DP { continue }
            let item = String(cString: node.pointee.fts_path)
            if !isRoot && exclusions.contains(where: { inside(item, $0) }) {
                if visit == FTS_D, fts_set(traversal, node, FTS_SKIP) != 0 { throw posixError("Exclude directory") }
                continue
            }
            if visit == FTS_ERR || visit == FTS_DNR || visit == FTS_NS || visit == FTS_DC || visit == FTS_NSOK {
                let code = visit == FTS_DC ? ELOOP : node.pointee.fts_errno
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code == 0 ? EIO : code),
                    userInfo: [NSLocalizedDescriptionKey: "Read directory entry: \(String(cString: strerror(code == 0 ? EIO : code)))"])
                if strict || (isRoot && !allowUnreadableRoot) { throw error }
                record(item, error)
                continue
            }
            guard let statPointer = node.pointee.fts_statp else { throw invalidIndex("missing traversal metadata") }
            let info = statPointer.pointee, mode = info.st_mode & S_IFMT
            if isRoot {
                guard visit == FTS_D, mode == S_IFDIR else { throw invalidIndex("root changed during scan") }
                node.pointee.fts_number = -1
                continue
            }
            if count >= limit {
                if strict { throw SearchError.invalidRequest("Directory exceeds --limit") }
                coverage.reachedLimit = true; break
            }
            // fts_number is application-owned and initialized to zero. Keep the
            // parent row on the traversal node instead of a full-path dictionary.
            let parentNumber = node.pointee.fts_parent.pointee.fts_number
            guard parentNumber == -1 || (parentNumber > 0 && parentNumber <= count) else {
                let error = SearchError.invalidRequest("Parent was not indexed; directory may have moved during scan")
                if strict { throw error }
                record(item, error)
                if visit == FTS_D, fts_set(traversal, node, FTS_SKIP) != 0 { throw posixError("Skip unindexed directory") }
                continue
            }
            let parent = parentNumber == -1 ? UInt32.max : UInt32(parentNumber - 1)
            let name = String(decoding: item.utf8.suffix(Int(node.pointee.fts_namelen)), as: UTF8.self)
            if mode == S_IFDIR { node.pointee.fts_number = count + 1 }
            let kind = FileEntryKind.classify(mode: UInt32(info.st_mode), name: name)
            let metadata = EntryMetadata(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino),
                size: UInt64(max(0, info.st_size)), modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: UInt32(info.st_mtimespec.tv_nsec), mode: UInt32(info.st_mode))
            do { try append(name, parent, TreeEntry(kind: kind, metadata: metadata, observation: EntryObservation(info))) }
            catch is BulkDirectoryScanner.Stop { break }
            count += 1
            if count % 100_000 == 0 { progress?(count) }
        }
        return ScanSummary(root: rootPath, startedAt: startedAt, completedAt: Date(), coverage: coverage,
                           count: count, unreadablePaths: unreadablePaths)
    }
}

func posixError(_ operation: String) -> NSError {
    let code = errno
    return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(code)))"])
}
