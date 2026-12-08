import Foundation
import CSearchKernels

final class ChunkMatches {
    let pointer: UnsafeMutablePointer<EMChunk>
    init(_ p: UnsafeMutablePointer<EMChunk>) { pointer = p }
    deinit { em_chunk_destroy(pointer) }
}

/// Complete matches plus an exact ranked prefix; remaining matches have ID order.
public final class ResultHandle {
    public let snapshot: IndexSnapshot
    public var snapshotToken: SnapshotToken { snapshot.token }
    public let totalCount: Int
    public let top: [RankedHit]
    public let metrics: SearchMetrics
    let chunks: [ChunkMatches]
    private let matchStarts: [Int]
    init(snapshot: IndexSnapshot, chunks: [ChunkMatches], top: [RankedHit], metrics: SearchMetrics) {
        self.snapshot = snapshot; self.chunks = chunks; self.top = top
        var starts = [0]
        for chunk in chunks { starts.append(starts.last! + Int(chunk.pointer.pointee.count)) }
        matchStarts = starts; totalCount = starts.last!
        self.metrics = metrics.addingRetainedBytes(starts.count * MemoryLayout<Int>.stride)
    }
    func row(atMatchIndex index: Int) -> UInt32? {
        guard index >= 0, index < totalCount else { return nil }
        var low = 0, high = chunks.count
        while low < high {
            let middle = (low + high) / 2
            if matchStarts[middle] <= index { low = middle + 1 } else { high = middle }
        }
        let chunk = low - 1
        var row: UInt32 = 0
        guard em_chunk_select(chunks[chunk].pointer, UInt64(index - matchStarts[chunk]), &row) != 0 else { return nil }
        return row
    }
    func matchIndex(ofRow row: UInt32) -> Int? {
        guard row < snapshot.count else { return nil }
        var low = 0, high = chunks.count
        while low < high {
            let middle = (low + high) / 2
            if chunks[middle].pointer.pointee.end <= row { low = middle + 1 } else { high = middle }
        }
        var ordinal: UInt64 = 0
        guard low < chunks.count, em_chunk_rank(chunks[low].pointer, row, &ordinal) != 0 else { return nil }
        return matchStarts[low] + Int(ordinal)
    }
    /// Unranked immutable subset. Scratch is bounded by one configured chunk,
    /// never the full result; the new handle does not retain its predecessor.
    func selectingMatches(cancellation: CancellationToken?, where include: (Int) throws -> Bool) throws -> ResultHandle {
        let began = monotonicMilliseconds()
        var selectedChunks: [ChunkMatches] = [], bytes = 0, bitmaps = 0
        for chunk in chunks {
            if cancellation?.isCancelled == true { throw SearchError.cancelled }
            var selected: [UInt32] = [], cursor = chunk.pointer.pointee.start
            var batch = [UInt32](repeating: 0, count: 4096)
            while true {
                let count = batch.withUnsafeMutableBufferPointer {
                    em_chunk_next(chunk.pointer, &cursor, $0.baseAddress!, $0.count)
                }
                if count == 0 { break }
                if cancellation?.isCancelled == true { throw SearchError.cancelled }
                for row in batch.prefix(count) { if try include(Int(row)) { selected.append(row) } }
            }
            let pointer = selected.withUnsafeBufferPointer {
                em_chunk_from_rows(chunk.pointer.pointee.start, chunk.pointer.pointee.end, $0.baseAddress, $0.count, cancellation?.pointer)
            }
            guard let pointer else { throw SearchError.allocationFailed }
            let owner = ChunkMatches(pointer)
            if pointer.pointee.status == 1 { throw SearchError.cancelled }
            guard pointer.pointee.status == 0 else { throw SearchError.allocationFailed }
            selectedChunks.append(owner); bytes += pointer.pointee.allocated_bytes
            if pointer.pointee.representation == 1 { bitmaps += 1 }
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let elapsed = monotonicMilliseconds() - began
        return ResultHandle(snapshot: snapshot, chunks: selectedChunks, top: [], metrics: SearchMetrics(
            preparationMs: 0, scanWallMs: elapsed, workerScanRankMs: elapsed, workerFinalizeMs: 0,
            mergeMs: 0, totalMs: elapsed, retainedBytes: bytes, bitmapChunks: bitmaps,
            sparseChunks: selectedChunks.count - bitmaps))
    }
    /// Native intersection visits only selected rows, retaining adaptive result
    /// storage and borrowing the filename plan once per page. Fragment addresses
    /// gather directly from immutable source columns, without Swift row callbacks.
    public func selectingMatches(pattern: FilenamePattern, cancellation: CancellationToken? = nil) throws -> ResultHandle {
        let began = monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        var selected: [ChunkMatches] = [], bytes = 0, bitmaps = 0
        func append(keys: UnsafePointer<UInt8>?, offsets: UnsafePointer<UInt32>?,
                    sources: UnsafeBufferPointer<EMSearchFragment>, addresses: UnsafePointer<UInt32>?,
                    pattern: UnsafePointer<EMFilenamePattern>?) throws {
            for chunk in chunks {
                if cancellation?.isCancelled == true { throw SearchError.cancelled }
                guard let pointer = em_filter_filename_chunk(chunk.pointer, keys, offsets,
                    sources.baseAddress, sources.count, addresses, pattern, 1, cancellation?.pointer) else {
                    throw SearchError.allocationFailed
                }
                let owner = ChunkMatches(pointer)
                if pointer.pointee.status == 1 { throw SearchError.cancelled }
                guard pointer.pointee.status == 0 else { throw SearchError.allocationFailed }
                selected.append(owner); bytes += pointer.pointee.allocated_bytes
                if pointer.pointee.representation == 1 { bitmaps += 1 }
            }
        }
        try FilenamePattern.withKernelPattern(pattern) { native in
            if let fragments = snapshot.fragments {
                try fragments.withSearchFragments { sources in
                    try fragments.addresses.withUnsafeBufferPointer { addresses in
                        try append(keys: nil, offsets: nil, sources: sources, addresses: addresses.baseAddress, pattern: native)
                    }
                }
            } else {
                try snapshot.keys.withUnsafeBufferPointer { keys in
                    try snapshot.offsets.withUnsafeBufferPointer { offsets in
                        try append(keys: keys.baseAddress, offsets: offsets.baseAddress,
                            sources: UnsafeBufferPointer(start: nil, count: 0), addresses: nil, pattern: native)
                    }
                }
            }
        }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let elapsed = monotonicMilliseconds() - began
        return ResultHandle(snapshot: snapshot, chunks: selected, top: [], metrics: SearchMetrics(
            preparationMs: 0, scanWallMs: elapsed, workerScanRankMs: elapsed, workerFinalizeMs: 0,
            mergeMs: 0, totalMs: elapsed, retainedBytes: bytes, bitmapChunks: bitmaps,
            sparseChunks: selected.count - bitmaps))
    }
    public func contains(entryID: UInt64) -> Bool {
        guard entryID > 0, entryID <= snapshot.count else { return false }
        let row = UInt32(entryID-1)
        var lo=0, hi=chunks.count
        while lo<hi {
            let mid=(lo+hi)/2
            if chunks[mid].pointer.pointee.end <= row { lo=mid+1 } else { hi=mid }
        }
        return lo<chunks.count && em_chunk_contains(chunks[lo].pointer, row) != 0
    }
    public func makeCursor() -> MatchCursor { MatchCursor(handle: self) }
    /// Explicit convenience for validation/export. Regular search never calls this.
    public func allEntryIDs() -> [UInt64] {
        var output: [UInt64] = []; output.reserveCapacity(totalCount)
        let cursor = makeCursor()
        while true { let page=cursor.next(limit: 4096); if page.isEmpty { break }; output.append(contentsOf: page) }
        return output
    }
}

/// Single-consumer cursor. Retains its snapshot; pages are ID ordered, not rank ordered.
public final class MatchCursor {
    private let handle: ResultHandle
    private var chunkIndex = 0
    private var row: UInt32 = 0
    fileprivate init(handle: ResultHandle) { self.handle = handle }
    public func next(limit: Int = 256) -> [UInt64] {
        guard limit > 0 else { return [] }
        let cap=min(limit,65_536)
        var rows=[UInt32](repeating:0,count:cap), written=0
        rows.withUnsafeMutableBufferPointer { buffer in
            while chunkIndex<handle.chunks.count && written<cap {
                let chunk=handle.chunks[chunkIndex].pointer
                let n=em_chunk_next(chunk,&row,buffer.baseAddress!.advanced(by:written),cap-written)
                written += n
                if n==0 || row>=chunk.pointee.end { chunkIndex += 1 }
            }
        }
        return rows.prefix(written).map { UInt64($0)+1 }
    }
}
