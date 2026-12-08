import Foundation
import CSearchKernels

/// Immutable selected positions in a shared sort order. Dense membership uses
/// native rank/select bits; no source match handle or prior query is retained.
public final class OrderedMatchSelection {
    private let order: [UInt32]
    fileprivate let chunks: [ChunkMatches]
    private let starts: [Int]
    public let totalCount: Int
    /// Includes the shared order once; this is not unique physical heap usage.
    public let retainedBytes: Int

    fileprivate init(order: [UInt32], chunks: [ChunkMatches]) {
        self.order = order; self.chunks = chunks
        var starts = [0]
        for chunk in chunks { starts.append(starts.last! + Int(chunk.pointer.pointee.count)) }
        self.starts = starts; totalCount = starts.last!
        retainedBytes = order.count * 4 + starts.count * MemoryLayout<Int>.stride +
            chunks.reduce(0) { $0 + $1.pointer.pointee.allocated_bytes }
    }
    public func coordinate(at index: Int) -> UInt32? {
        guard index >= 0, index < totalCount else { return nil }
        var low = 0, high = chunks.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= index { low = middle + 1 } else { high = middle }
        }
        let chunk = low - 1
        var position: UInt32 = 0
        guard em_chunk_select(chunks[chunk].pointer, UInt64(index - starts[chunk]), &position) != 0 else { return nil }
        return order[Int(position)]
    }
    public func firstIndex(of coordinate: UInt32) -> Int? {
        guard let position = order.firstIndex(of: coordinate) else { return nil }
        var low = 0, high = chunks.count
        while low < high {
            let middle = (low + high) / 2
            if chunks[middle].pointer.pointee.end <= UInt32(position) { low = middle + 1 } else { high = middle }
        }
        var rank: UInt64 = 0
        guard low < chunks.count, em_chunk_rank(chunks[low].pointer, UInt32(position), &rank) != 0 else { return nil }
        return starts[low] + Int(rank)
    }
    public func makeCursor() -> OrderedMatchCursor { OrderedMatchCursor(self) }
    fileprivate func coordinate(atPosition position: UInt32) -> UInt32 { order[Int(position)] }
}

public final class OrderedMatchCursor {
    private let selection: OrderedMatchSelection
    private var chunk = 0
    private var position: UInt32 = 0
    fileprivate init(_ selection: OrderedMatchSelection) { self.selection = selection }
    public func next(limit: Int = 256) -> [UInt32] {
        guard limit > 0 else { return [] }
        let capacity = min(limit, 65_536)
        var positions = [UInt32](repeating: 0, count: capacity), written = 0
        positions.withUnsafeMutableBufferPointer { output in
            while chunk < selection.chunks.count, written < capacity {
                let current = selection.chunks[chunk].pointer
                let count = em_chunk_next(current, &position, output.baseAddress!.advanced(by: written), capacity - written)
                written += count
                if count == 0 || position >= current.pointee.end { chunk += 1 }
            }
        }
        return positions.prefix(written).map { selection.coordinate(atPosition: $0) }
    }
}

extension SegmentedResultHandle {
    /// Exact proof over the same immutable logical layout, independent of query
    /// syntax. This permits a sorted subset to cover unrelated later predicates.
    public func isSubset(of coverage: SegmentedResultHandle, cancellation: CancellationToken? = nil) throws -> Bool {
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        guard snapshot === coverage.snapshot, results.count == coverage.results.count else { return false }
        if totalCount > coverage.totalCount { return false }
        for (selected, covered) in zip(results, coverage.results) {
            guard selected.chunks.count == covered.chunks.count else { return false }
            for (a, b) in zip(selected.chunks, covered.chunks) {
                let answer = em_chunk_is_subset(a.pointer, b.pointer, cancellation?.pointer)
                if answer == -1 { throw SearchError.cancelled }
                guard answer == 1 else { return false }
            }
        }
        return true
    }
    /// Gather membership into a validated page/row order, without re-running
    /// matching or calling Swift once per filename. Production pages use 12 bits.
    public func selectingOrder(_ order: [UInt32], rowBits: Int = 12,
                               cancellation: CancellationToken? = nil) throws -> OrderedMatchSelection {
        guard (1..<32).contains(rowBits), order.count < Int(UInt32.max),
              results.allSatisfy({ $0.snapshot.count <= 1 << rowBits &&
                  ($0.chunks.isEmpty && $0.snapshot.count == 0 ||
                   $0.chunks.count == 1 && $0.chunks[0].pointer.pointee.start == 0) }) else {
            throw SearchError.invalidRequest("Sort order requires single-chunk logical pages")
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        defer { withExtendedLifetime(self) {} }
        let sources = results.map { $0.chunks.first.map { UnsafePointer($0.pointer) } }
        let chunkSize = 65_536, count = (order.count + chunkSize - 1) / chunkSize
        let output = UnsafeMutablePointer<UnsafeMutablePointer<EMChunk>?>.allocate(capacity: max(1, count))
        output.initialize(repeating: nil, count: max(1, count))
        defer {
            for index in 0..<count { if let chunk = output[index] { em_chunk_destroy(chunk) } }
            output.deinitialize(count: max(1, count)); output.deallocate()
        }
        sources.withUnsafeBufferPointer { sources in
            order.withUnsafeBufferPointer { coordinates in
                DispatchQueue.concurrentPerform(iterations: min(4, count)) { worker in
                    for index in stride(from: worker, to: count, by: min(4, count)) {
                        if cancellation?.isCancelled == true { break }
                        output[index] = em_ordered_chunk(sources.baseAddress, sources.count,
                            coordinates.baseAddress, coordinates.count, UInt32(index * chunkSize),
                            UInt32(min(order.count, (index + 1) * chunkSize)), UInt32(rowBits), cancellation?.pointer)
                    }
                }
            }
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        var chunks: [ChunkMatches] = []
        for index in 0..<count {
            guard let chunk = output[index] else { throw SearchError.allocationFailed }
            if chunk.pointee.status == 1 { throw SearchError.cancelled }
            if chunk.pointee.status == 3 { throw SearchError.invalidRequest("Sort coordinate outside logical page") }
            guard chunk.pointee.status == 0 else { throw SearchError.allocationFailed }
            chunks.append(ChunkMatches(chunk)); output[index] = nil
        }
        return OrderedMatchSelection(order: order, chunks: chunks)
    }
}
