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
    init(snapshot: IndexSnapshot, chunks: [ChunkMatches], top: [RankedHit], metrics: SearchMetrics) {
        self.snapshot = snapshot; self.chunks = chunks; self.top = top; self.metrics = metrics
        self.totalCount = chunks.reduce(0) { $0 + Int($1.pointer.pointee.count) }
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
