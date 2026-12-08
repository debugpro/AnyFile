import Foundation

/// Ordered immutable segments. Global row IDs are prefix offsets + local IDs;
/// boundaries may change across generations, but never within one snapshot token.
public final class SegmentedIndexSnapshot {
    public let token: SnapshotToken
    public let segments: [IndexSnapshot]
    public let starts: [Int]
    public let count: Int
    public init(segments: [IndexSnapshot], token: SnapshotToken) {
        self.segments = segments; self.token = token
        var offsets: [Int] = [], total = 0
        for segment in segments { offsets.append(total); total += segment.count }
        starts = offsets; count = total
    }
}

public final class SegmentedResultHandle {
    public let snapshot: SegmentedIndexSnapshot
    public var snapshotToken: SnapshotToken { snapshot.token }
    public let totalCount: Int
    public let top: [RankedHit]
    public let metrics: SearchMetrics
    let results: [ResultHandle]
    private let matchStarts: [Int]
    init(snapshot: SegmentedIndexSnapshot, results: [ResultHandle], top: [RankedHit], metrics: SearchMetrics) {
        self.snapshot = snapshot; self.results = results; self.top = top
        var starts = [0]
        for result in results { starts.append(starts.last! + result.totalCount) }
        matchStarts = starts; totalCount = starts.last!
        self.metrics = metrics.addingRetainedBytes(starts.count * MemoryLayout<Int>.stride)
    }
    /// Includes rank/select directories; excludes the shared immutable index.
    public var indexedRetainedBytes: Int {
        metrics.retainedBytes
    }
    public func location(atMatchIndex index: Int) -> (segment: Int, row: Int)? {
        guard index >= 0, index < totalCount else { return nil }
        var low = 0, high = results.count
        while low < high {
            let middle = (low + high) / 2
            if matchStarts[middle] <= index { low = middle + 1 } else { high = middle }
        }
        let segment = low - 1
        guard let row = results[segment].row(atMatchIndex: index - matchStarts[segment]) else { return nil }
        return (segment, Int(row))
    }
    public func matchIndex(segment: Int, row: Int) -> Int? {
        guard segment >= 0, segment < results.count, row >= 0, row < snapshot.segments[segment].count,
              let index = results[segment].matchIndex(ofRow: UInt32(row)) else { return nil }
        return matchStarts[segment] + index
    }
    /// Preserve segment coordinates and exact membership while constructing a
    /// compact unranked subset. No predecessor query or result chain is retained.
    public func selectingMatches(cancellation: CancellationToken? = nil,
                                 where include: (Int, Int) throws -> Bool) throws -> SegmentedResultHandle {
        let began = monotonicMilliseconds()
        var selected: [ResultHandle] = []
        for (segment, result) in results.enumerated() {
            selected.append(try result.selectingMatches(cancellation: cancellation) { try include(segment, $0) })
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let elapsed = monotonicMilliseconds() - began
        let metrics = SearchMetrics(preparationMs: 0, scanWallMs: elapsed, workerScanRankMs: elapsed,
            workerFinalizeMs: 0, mergeMs: 0, totalMs: elapsed,
            retainedBytes: selected.reduce(0) { $0 + $1.metrics.retainedBytes },
            bitmapChunks: selected.reduce(0) { $0 + $1.metrics.bitmapChunks },
            sparseChunks: selected.reduce(0) { $0 + $1.metrics.sparseChunks })
        return SegmentedResultHandle(snapshot: snapshot, results: selected, top: [], metrics: metrics)
    }
    public func selectingMatches(pattern: FilenamePattern, cancellation: CancellationToken? = nil) throws -> SegmentedResultHandle {
        let began = monotonicMilliseconds()
        let selected = try results.map { try $0.selectingMatches(pattern: pattern, cancellation: cancellation) }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let elapsed = monotonicMilliseconds() - began
        return SegmentedResultHandle(snapshot: snapshot, results: selected, top: [], metrics: SearchMetrics(
            preparationMs: 0, scanWallMs: elapsed, workerScanRankMs: elapsed, workerFinalizeMs: 0,
            mergeMs: 0, totalMs: elapsed, retainedBytes: selected.reduce(0) { $0 + $1.metrics.retainedBytes },
            bitmapChunks: selected.reduce(0) { $0 + $1.metrics.bitmapChunks },
            sparseChunks: selected.reduce(0) { $0 + $1.metrics.sparseChunks }))
    }
    public func contains(entryID: UInt64) -> Bool {
        guard entryID > 0, entryID <= snapshot.count else { return false }
        var lo = 0, hi = snapshot.starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if snapshot.starts[mid] < entryID { lo = mid + 1 } else { hi = mid }
        }
        return results[lo - 1].contains(entryID: entryID - UInt64(snapshot.starts[lo - 1]))
    }
    public func makeCursor() -> SegmentedMatchCursor { SegmentedMatchCursor(self) }
    public func allEntryIDs() -> [UInt64] {
        let cursor = makeCursor(); var output: [UInt64] = []; output.reserveCapacity(totalCount)
        while true { let page = cursor.next(limit: 4096); if page.isEmpty { break }; output.append(contentsOf: page) }
        return output
    }
}

public final class SegmentedMatchCursor {
    private let handle: SegmentedResultHandle
    private var segment = 0
    private var cursor: MatchCursor?
    fileprivate init(_ handle: SegmentedResultHandle) { self.handle = handle }
    public func next(limit: Int = 256) -> [UInt64] {
        guard limit > 0 else { return [] }
        let capacity = min(limit, 65_536)
        var result: [UInt64] = []
        while segment < handle.results.count && result.count < capacity {
            if cursor == nil { cursor = handle.results[segment].makeCursor() }
            let local = cursor!.next(limit: capacity - result.count)
            if local.isEmpty { segment += 1; cursor = nil; continue }
            let start = UInt64(handle.snapshot.starts[segment])
            result.append(contentsOf: local.map { $0 + start })
        }
        return result
    }
}

public struct SegmentedSearchEngine {
    public let configuration: EngineConfiguration
    public init(configuration: EngineConfiguration = EngineConfiguration()) { self.configuration = configuration }
    public func search(_ request: SearchRequest, snapshot: SegmentedIndexSnapshot,
                       cancellation: CancellationToken? = nil) throws -> SegmentedResultHandle {
        try search(request, snapshot: snapshot, cancellation: cancellation, pattern: nil)
    }
    /// The pattern is compiled once; each page executes its native plan directly.
    public func search(_ pattern: FilenamePattern, snapshot: SegmentedIndexSnapshot, kind: UInt8? = nil,
                       cancellation: CancellationToken? = nil) throws -> SegmentedResultHandle {
        try search(SearchRequest(literal: pattern.candidate, kind: kind, topK: 0), snapshot: snapshot,
                   cancellation: cancellation, pattern: pattern)
    }
    private func search(_ request: SearchRequest, snapshot: SegmentedIndexSnapshot,
                        cancellation: CancellationToken?, pattern: FilenamePattern?) throws -> SegmentedResultHandle {
        let began = monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let count = snapshot.segments.count
        let outputs = UnsafeMutablePointer<ResultHandle?>.allocate(capacity: max(1, count))
        let errors = UnsafeMutablePointer<Error?>.allocate(capacity: max(1, count))
        outputs.initialize(repeating: nil, count: max(1, count)); errors.initialize(repeating: nil, count: max(1, count))
        defer {
            outputs.deinitialize(count: max(1, count)); outputs.deallocate()
            errors.deinitialize(count: max(1, count)); errors.deallocate()
        }
        let prepared = monotonicMilliseconds()
        let workers = min(configuration.workers, count)
        let engine = CompactSearchEngine(configuration: .init(kernel: configuration.kernel, storage: configuration.storage,
            chunkSize: configuration.chunkSize, workers: 1))
        if workers > 0 {
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for page in stride(from: worker, to: count, by: workers) {
                    if cancellation?.isCancelled == true { break }
                    do { outputs[page] = try engine.search(request, snapshot: snapshot.segments[page], cancellation: cancellation, pattern: pattern) }
                    catch { errors[page] = error; break }
                }
            }
        }
        let scanned = monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        for page in 0..<count { if let error = errors[page] { throw error } }
        var results: [ResultHandle] = []
        for page in 0..<count {
            guard let result = outputs[page] else { throw SearchError.allocationFailed }
            results.append(result)
        }
        struct Head { let hit: RankedHit; let page: Int; let offset: Int }
        var heap: [Head] = []
        func head(_ page: Int, _ offset: Int) -> Head {
            let hit = results[page].top[offset]
            return Head(hit: RankedHit(entryID: hit.entryID + UInt64(snapshot.starts[page]), rank: hit.rank), page: page, offset: offset)
        }
        func push(_ value: Head) {
            heap.append(value); var i = heap.count - 1
            while i > 0 {
                let parent = (i - 1) / 2
                if !RankedHit.precedes(heap[i].hit, heap[parent].hit) { break }
                heap.swapAt(i, parent); i = parent
            }
        }
        func pop() -> Head {
            let first = heap[0], last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last; var i = 0
                while i * 2 + 1 < heap.count {
                    var child = i * 2 + 1
                    if child + 1 < heap.count && RankedHit.precedes(heap[child + 1].hit, heap[child].hit) { child += 1 }
                    if !RankedHit.precedes(heap[child].hit, heap[i].hit) { break }
                    heap.swapAt(i, child); i = child
                }
            }
            return first
        }
        for page in results.indices where !results[page].top.isEmpty { push(head(page, 0)) }
        var top: [RankedHit] = []
        top.reserveCapacity(request.topK)
        while top.count < request.topK && !heap.isEmpty {
            let best = pop(); top.append(best.hit)
            if best.offset + 1 < results[best.page].top.count { push(head(best.page, best.offset + 1)) }
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let completed = monotonicMilliseconds()
        let metrics = SearchMetrics(preparationMs: prepared - began, scanWallMs: scanned - prepared,
            workerScanRankMs: results.reduce(0) { $0 + $1.metrics.workerScanRankMs },
            workerFinalizeMs: results.reduce(0) { $0 + $1.metrics.workerFinalizeMs }, mergeMs: completed - scanned,
            totalMs: completed - began,
            retainedBytes: results.reduce(0) { $0 + $1.metrics.retainedBytes } + top.count * MemoryLayout<RankedHit>.stride,
            bitmapChunks: results.reduce(0) { $0 + $1.metrics.bitmapChunks }, sparseChunks: results.reduce(0) { $0 + $1.metrics.sparseChunks })
        return SegmentedResultHandle(snapshot: snapshot, results: results, top: top, metrics: metrics)
    }
}
