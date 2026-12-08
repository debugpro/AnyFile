import Foundation
import CSearchKernels

public struct CompactSearchEngine: SearchEngine {
    public let configuration: EngineConfiguration
    public init(configuration: EngineConfiguration = EngineConfiguration()) { self.configuration = configuration }

    public func search(_ request: SearchRequest, snapshot: IndexSnapshot,
                       cancellation: CancellationToken? = nil) throws -> ResultHandle {
        try search(request, snapshot: snapshot, cancellation: cancellation, pattern: nil)
    }
    /// Complete filename matches in row order, without a ranked prefix.
    public func search(_ pattern: FilenamePattern, snapshot: IndexSnapshot, kind: UInt8? = nil,
                       cancellation: CancellationToken? = nil) throws -> ResultHandle {
        try search(SearchRequest(literal: pattern.candidate, kind: kind, topK: 0), snapshot: snapshot,
                   cancellation: cancellation, pattern: pattern)
    }
    func search(_ request: SearchRequest, snapshot: IndexSnapshot,
                cancellation: CancellationToken?, pattern: FilenamePattern?) throws -> ResultHandle {
        let began=monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let needle=pattern?.candidateBytes ?? Array(normalizedSearchKey(request.literal).utf8)
        let size=configuration.chunkSize
        let count=(snapshot.count+size-1)/size
        let output=UnsafeMutablePointer<UnsafeMutablePointer<EMChunk>?>.allocate(capacity:max(1,count))
        output.initialize(repeating:nil,count:max(1,count))
        defer {
            for i in 0..<count { if let p=output[i] { em_chunk_destroy(p) } }
            output.deinitialize(count:max(1,count));output.deallocate()
        }
        let prepared=monotonicMilliseconds()
        FilenamePattern.withKernelPattern(pattern) { nativePattern in
        if count>0, let fragments = snapshot.fragments {
            fragments.withSearchFragments { sources in
                snapshot.kinds.withUnsafeBufferPointer { kinds in
                    needle.withUnsafeBufferPointer { query in
                        let workers = min(configuration.workers, count)
                        DispatchQueue.concurrentPerform(iterations: workers) { worker in
                            for chunk in stride(from: worker, to: count, by: workers) {
                                if cancellation?.isCancelled == true { break }
                                output[chunk] = em_search_fragments(sources.baseAddress, sources.count, kinds.baseAddress,
                                    UInt32(chunk * size), UInt32(min(snapshot.count, (chunk + 1) * size)),
                                    query.baseAddress, query.count, request.kind.map(Int32.init) ?? -1,
                                    request.topK, configuration.kernel == .simd ? 1 : 0,
                                    configuration.storage == .array ? 1 : 0, cancellation?.pointer, nativePattern)
                            }
                        }
                    }
                }
            }
        } else if count>0 {
            snapshot.keys.withUnsafeBufferPointer { keys in
                snapshot.offsets.withUnsafeBufferPointer { offsets in
                    snapshot.kinds.withUnsafeBufferPointer { kinds in
                        needle.withUnsafeBufferPointer { query in
                            let workers=min(configuration.workers,count)
                            DispatchQueue.concurrentPerform(iterations:workers) { worker in
                                for chunk in stride(from:worker,to:count,by:workers) {
                                    if cancellation?.isCancelled == true { break }
                                    output[chunk]=em_search_chunk(keys.baseAddress,offsets.baseAddress,kinds.baseAddress,
                                        UInt32(chunk*size),UInt32(min(snapshot.count,(chunk+1)*size)),
                                        query.baseAddress,query.count,request.kind.map(Int32.init) ?? -1,
                                        request.topK,configuration.kernel == .simd ? 1:0,
                                        configuration.storage == .array ? 1:0,cancellation?.pointer,nativePattern)
                                }
                            }
                        }
                    }
                }
            }
        }
        }
        let scanned=monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        var chunks:[ChunkMatches]=[]
        var scanSum=0.0,finalizeSum=0.0,bytes=0,bitmaps=0
        chunks.reserveCapacity(count)
        for i in 0..<count {
            guard let p=output[i] else { throw SearchError.allocationFailed }
            if p.pointee.status==1 { throw SearchError.cancelled }
            if p.pointee.status != 0 { throw SearchError.allocationFailed }
            scanSum += p.pointee.scan_rank_ms;finalizeSum += p.pointee.finalize_ms
            bytes += p.pointee.allocated_bytes
            if p.pointee.representation==1 { bitmaps += 1 }
            chunks.append(ChunkMatches(p));output[i]=nil
        }
        // Merge sorted local prefixes with O(chunks + K) temporary storage.
        // Every chunk contributes its local K; no omitted hit can beat global K.
        struct Head { let hit: RankedHit; let chunk: Int; let offset: Int }
        var heap:[Head]=[]
        func push(_ head:Head) {
            heap.append(head)
            var i=heap.count-1
            while i>0 {
                let parent=(i-1)/2
                if !RankedHit.precedes(heap[i].hit,heap[parent].hit) { break }
                heap.swapAt(i,parent);i=parent
            }
        }
        func pop() -> Head {
            let first=heap[0],last=heap.removeLast()
            if !heap.isEmpty {
                heap[0]=last
                var i=0
                while i*2+1<heap.count {
                    var child=i*2+1
                    if child+1<heap.count && RankedHit.precedes(heap[child+1].hit,heap[child].hit) { child += 1 }
                    if !RankedHit.precedes(heap[child].hit,heap[i].hit) { break }
                    heap.swapAt(i,child);i=child
                }
            }
            return first
        }
        for (i,chunk) in chunks.enumerated() where chunk.pointer.pointee.top_count>0 {
            let h=chunk.pointer.pointee.top![0]
            push(Head(hit:RankedHit(entryID:UInt64(h.row)+1,rank:h.rank),chunk:i,offset:0))
        }
        var top:[RankedHit]=[]
        top.reserveCapacity(request.topK)
        while top.count<request.topK && !heap.isEmpty {
            let head=pop();top.append(head.hit)
            let chunk=chunks[head.chunk].pointer.pointee,next=head.offset+1
            if next<chunk.top_count {
                let h=chunk.top![next]
                push(Head(hit:RankedHit(entryID:UInt64(h.row)+1,rank:h.rank),chunk:head.chunk,offset:next))
            }
        }
        let completed=monotonicMilliseconds()
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        let metrics=SearchMetrics(preparationMs:prepared-began,scanWallMs:scanned-prepared,
            workerScanRankMs:scanSum,workerFinalizeMs:finalizeSum,mergeMs:completed-scanned,
            totalMs:completed-began,retainedBytes:bytes+top.count*MemoryLayout<RankedHit>.stride,
            bitmapChunks:bitmaps,sparseChunks:count-bitmaps)
        return ResultHandle(snapshot:snapshot,chunks:chunks,top:top,metrics:metrics)
    }
}
