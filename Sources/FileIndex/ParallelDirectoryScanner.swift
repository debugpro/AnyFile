import Foundation
import Darwin
import SearchCore

/// Bounded subtree jobs. Workers own their traversal state; only appending a row
/// and assigning its global parent coordinate are serialized in bounded batches. No per-file paths
/// or second name/metadata index are retained. Canonical persistence is unchanged.
enum ParallelDirectoryScanner {
    private typealias Stopped = BulkDirectoryScanner.Stop
    private struct Job {
        let path: String
        let parent: UInt32
        let expected: stat?
        let ancestors: [BulkDirectoryScanner.Identity]
        let isRoot: Bool
    }
    struct Pending {
        let name: String
        let parent: UInt32
        let entry: TreeEntry
    }
    typealias PreparedAppend = (IndexSnapshot, [UInt32], [Pending]) throws -> Void

    private final class State {
        let root: String, storage: String, limit: Int, strict: Bool, allowUnreadableRoot: Bool
        let exclusions: [String]
        let progress: ((Int) -> Void)?
        let batchSize: Int
        let queue = OperationQueue()
        let lock = NSLock()
        var append: ((String, UInt32, TreeEntry) throws -> Void)?
        var appendPrepared: PreparedAppend?
        private let preparedToken = SnapshotToken() // Private scratch columns, never published.
        var count = 0, outstanding = 0
        var coverage = ScanCoverage(), unreadablePaths: [String] = []
        var failure: Error?
        var limited = false

        init(root: String, storage: String, limit: Int, strict: Bool, allowUnreadableRoot: Bool,
             exclusions: [String], workers: Int, foreground: Bool, batchSize: Int, progress: ((Int) -> Void)?,
             appendPrepared: PreparedAppend?, append: @escaping (String, UInt32, TreeEntry) throws -> Void) {
            self.root = root; self.storage = storage; self.limit = limit; self.strict = strict
            self.allowUnreadableRoot = allowUnreadableRoot; self.exclusions = exclusions
            self.progress = progress; self.append = append
            self.appendPrepared = appendPrepared
            self.batchSize = batchSize
            queue.maxConcurrentOperationCount = workers
            queue.qualityOfService = foreground ? .userInitiated : .utility
            coverage.excludedPaths = Set([storage] + exclusions).filter { inside($0, root) }.sorted()
        }

        func enqueue(_ job: Job) {
            autoreleasepool {
                queue.addOperation { [weak self] in
                    guard let self else { return }
                    autoreleasepool { self.run(job) }
                }
            }
        }

        func split(path: String, expected: stat, parent: () -> UInt32,
                   ancestry: () -> [BulkDirectoryScanner.Identity], prepare: () throws -> IndexSnapshot?,
                   flush: (IndexSnapshot?) throws -> Void) throws -> Bool {
            lock.lock()
            guard failure == nil, !limited, outstanding < queue.maxConcurrentOperationCount * 2 else {
                lock.unlock(); return false
            }
            let prepared: IndexSnapshot?
            if appendPrepared != nil {
                lock.unlock()
                prepared = try prepare()
                lock.lock()
                guard failure == nil, !limited, outstanding < queue.maxConcurrentOperationCount * 2 else {
                    lock.unlock(); return false
                }
            } else { prepared = nil }
            // Normalize outside the lock, then recheck capacity. Parents need
            // committed coordinates before transferring the subtree to a job.
            do { try flush(prepared) }
            catch { lock.unlock(); throw error }
            let parent = parent()
            outstanding += 1
            lock.unlock()
            enqueue(Job(path: path, parent: parent, expected: expected, ancestors: ancestry(), isRoot: false))
            return true
        }

        /// Called with the append lock held. Within the batch, preceding parents
        /// already have coordinates in rows before their children are visited.
        private func prepare(_ pending: [Pending]) throws -> IndexSnapshot? {
            guard appendPrepared != nil, !pending.isEmpty else { return nil }
            do {
                return try autoreleasepool {
                    var builder = SnapshotBuilder(reserving: pending.count)
                    for item in pending { try builder.append(name: item.name, kind: item.entry.kind) }
                    return builder.finish(token: preparedToken)
                }
            } catch {
                lock.lock(); if failure == nil { failure = error }; lock.unlock()
                throw error
            }
        }

        private func flushLocked(_ pending: inout [Pending], prepared: IndexSnapshot?, rows: inout [UInt32], job: Job) throws {
            guard !pending.isEmpty else { return }
            guard failure == nil, !limited else { throw Stopped() }
            // Filename normalization can bridge through Foundation. A large
            // subtree job must not retain its temporary objects until the whole
            // job ends. Persisted columns own their bytes before this pool drains.
            try autoreleasepool {
                if let appendPrepared {
                    let priorCount = count, allowed = min(pending.count, limit - count)
                    guard let prepared, prepared.count == pending.count else { preconditionFailure("missing prepared scan batch") }
                    var parents: [UInt32] = []
                    parents.reserveCapacity(allowed)
                    for item in pending.prefix(allowed) {
                        parents.append(item.parent == .max ? job.parent : rows[Int(item.parent)])
                        rows.append(UInt32(count)); count += 1
                    }
                    if allowed > 0 {
                        do { try appendPrepared(prepared, parents, pending) }
                        catch { failure = error; throw Stopped() }
                    }
                    if priorCount / 100_000 != count / 100_000 { progress?(count / 100_000 * 100_000) }
                    if allowed < pending.count {
                        limited = true
                        if strict { failure = SearchError.invalidRequest("Directory exceeds --limit") }
                        throw Stopped()
                    }
                    pending.removeAll(keepingCapacity: true)
                    return
                }
                for item in pending {
                    guard count < limit else {
                        limited = true
                        if strict { failure = SearchError.invalidRequest("Directory exceeds --limit") }
                        throw Stopped()
                    }
                    let parent = item.parent == .max ? job.parent : rows[Int(item.parent)]
                    let row = UInt32(count)
                    do { try append!(item.name, parent, item.entry) }
                    catch { failure = error; throw Stopped() }
                    rows.append(row); count += 1
                    if count % 100_000 == 0 { progress?(count) }
                }
                pending.removeAll(keepingCapacity: true)
            }
        }

        func run(_ job: Job) {
            // This worker's local row IDs map to the shared append coordinates.
            // A UInt32 per row replaces any full-path lookup dictionary.
            var rows: [UInt32] = []
            var pending: [Pending] = []
            pending.reserveCapacity(batchSize)
            do {
                let summary = try BulkDirectoryScanner.walk(root: job.path, excluding: storage,
                    limit: limit, strict: strict, additionalExclusions: exclusions,
                    allowUnreadableRoot: job.isRoot ? allowUnreadableRoot : true,
                    progress: nil, readAhead: false, expectedRoot: job.expected, ancestors: job.ancestors,
                    split: { path, expected, parent, ancestry in
                        try self.split(path: path, expected: expected, parent: { rows[Int(parent)] },
                            ancestry: ancestry, prepare: { try self.prepare(pending) },
                            flush: { try self.flushLocked(&pending, prepared: $0, rows: &rows, job: job) })
                    }, depthLimit: 32, liveDirectoryLimit: 4) { name, parent, entry in
                        pending.append(Pending(name: name, parent: parent, entry: entry))
                        if pending.count >= self.batchSize {
                            let prepared = try self.prepare(pending)
                            self.lock.lock()
                            defer { self.lock.unlock() }
                            try self.flushLocked(&pending, prepared: prepared, rows: &rows, job: job)
                        }
                    }
                let prepared = try prepare(pending)
                lock.lock()
                // Merge coverage even if the final short batch hits a shared
                // limit or another worker has already failed.
                do { try flushLocked(&pending, prepared: prepared, rows: &rows, job: job) }
                catch is Stopped { }
                catch { if failure == nil { failure = error } }
                coverage.errors += summary.coverage.errors
                coverage.samples.append(contentsOf: summary.coverage.samples.prefix(max(0, 20 - coverage.samples.count)))
                unreadablePaths.append(contentsOf: summary.unreadablePaths ?? [])
                if summary.coverage.reachedLimit { limited = true }
                lock.unlock()
            } catch is Stopped {
                // A different worker reached the shared limit or failed.
            } catch {
                lock.lock()
                if strict || job.isRoot {
                    if failure == nil { failure = error }
                } else {
                    coverage.record(job.path, error); unreadablePaths.append(job.path)
                }
                lock.unlock()
            }
            lock.lock(); outstanding -= 1; lock.unlock()
        }
    }

    static func walk(root path: String, excluding storage: String, limit: Int, strict: Bool,
                     additionalExclusions: [String], allowUnreadableRoot: Bool,
                     workers: Int = 4, foreground: Bool = false, progress: ((Int) -> Void)?,
                     batchSize: Int = 128,
                     appendPrepared: PreparedAppend? = nil,
                     append: (String, UInt32, TreeEntry) throws -> Void) throws -> ScanSummary {
        guard limit > 0, workers > 0, (1...4096).contains(batchSize) else { throw SearchError.invalidRequest("Invalid scan limits") }
        // A Finder-launched app may inherit a 256-descriptor soft limit. Reserve
        // descriptors for SQLite, event streams and IPC. Terminal directories
        // close before descent; each worker retains at most four live DFS
        // descriptors plus transient FTS descriptors.
        var descriptors = rlimit()
        let workerBudget: Int
        if getrlimit(RLIMIT_NOFILE, &descriptors) == 0 {
            workerBudget = max(1, Int(clamping: descriptors.rlim_cur > 64 ? (descriptors.rlim_cur - 64) / 8 : 0))
        } else { workerBudget = 1 }
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve root") }
        let root = String(cString: resolved); free(resolved)
        let startedAt = Date()
        return try withoutActuallyEscaping(append) { callback in
            let state = State(root: root, storage: storage, limit: limit, strict: strict,
                allowUnreadableRoot: allowUnreadableRoot,
                exclusions: additionalExclusions + (root == "/" ? WholeDiskLayout.exclusions : []),
                workers: min(workers, workerBudget), foreground: foreground, batchSize: batchSize,
                progress: progress, appendPrepared: appendPrepared, append: callback)
            state.outstanding = 1
            state.enqueue(Job(path: root, parent: .max, expected: nil, ancestors: [], isRoot: true))
            // Jobs only add more jobs before completing. No worker waits on
            // another job; callbacks and descriptors cannot outlive this call.
            state.queue.waitUntilAllOperationsAreFinished()
            state.append = nil
            state.appendPrepared = nil
            if let error = state.failure { throw error }
            state.coverage.reachedLimit = state.limited
            return ScanSummary(root: root, startedAt: startedAt, completedAt: Date(), coverage: state.coverage,
                count: state.count, unreadablePaths: state.unreadablePaths)
        }
    }
}
