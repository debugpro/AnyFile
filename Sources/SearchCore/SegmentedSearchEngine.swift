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
    fileprivate let results: [ResultHandle]
    init(snapshot: SegmentedIndexSnapshot, results: [ResultHandle], top: [RankedHit], metrics: SearchMetrics) {
        self.snapshot = snapshot; self.results = results; self.top = top; self.metrics = metrics
        totalCount = results.reduce(0) { $0 + $1.totalCount }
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
                    do { outputs[page] = try engine.search(request, snapshot: snapshot.segments[page], cancellation: cancellation) }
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
