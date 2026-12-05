import Foundation
import CSearchKernels

public enum SearchError: Error, CustomStringConvertible {
    case invalidRequest(String), capacityExceeded, cancelled, allocationFailed
    public var description: String {
        switch self {
        case .invalidRequest(let message): return message
        case .capacityExceeded: return "Prototype segment exceeds 32-bit capacity"
        case .cancelled: return "Search cancelled; no partial result was published"
        case .allocationFailed: return "Cannot allocate search buffers"
        }
    }
}

public struct SnapshotToken: Hashable, Codable {
    public let identity: UUID
    public let generation: UInt64
    public init(identity: UUID = UUID(), generation: UInt64 = 1) {
        self.identity = identity; self.generation = generation
    }
}

/// Phase-one semantics: literal NFC + lowercase basename matching. No query syntax.
public struct SearchRequest {
    public let literal: String
    public let kind: UInt8?
    public let topK: Int
    public init(literal: String, kind: UInt8? = nil, topK: Int = 100) throws {
        guard (0...10_000).contains(topK) else { throw SearchError.invalidRequest("topK must be 0...10000") }
        self.literal = literal; self.kind = kind; self.topK = topK
    }
}

public struct RankedHit: Equatable, Codable {
    /// Stable only within the immutable phase-one snapshot. Row zero has ID one.
    public let entryID: UInt64
    public let rank: UInt32
    public init(entryID: UInt64, rank: UInt32) { self.entryID = entryID; self.rank = rank }
    public static func precedes(_ a: RankedHit, _ b: RankedHit) -> Bool {
        a.rank == b.rank ? a.entryID < b.entryID : a.rank > b.rank
    }
}

public struct SearchMetrics: Codable {
    public let preparationMs: Double
    public let scanWallMs: Double
    /// Sum of worker CPU-wall intervals, not elapsed latency when parallel.
    public let workerScanRankMs: Double
    public let workerFinalizeMs: Double
    public let mergeMs: Double
    public let totalMs: Double
    public let retainedBytes: Int
    public let bitmapChunks: Int
    public let sparseChunks: Int
}

public final class CancellationToken: @unchecked Sendable {
    let pointer: OpaquePointer
    public init() throws {
        guard let p = em_cancel_create() else { throw SearchError.allocationFailed }; pointer = p
    }
    public func cancel() { em_cancel_set(pointer) }
    public var isCancelled: Bool { em_cancelled(pointer) != 0 }
    deinit { em_cancel_destroy(pointer) }
}

public enum KernelMode: String, Codable { case scalar, simd }
public enum ResultStorage: String, Codable { case adaptive, array }

public struct EngineConfiguration {
    public let kernel: KernelMode
    public let storage: ResultStorage
    public let chunkSize: Int
    public let workers: Int
    public init(kernel: KernelMode = .simd, storage: ResultStorage = .adaptive,
                chunkSize: Int = 65_536, workers: Int = ProcessInfo.processInfo.activeProcessorCount) {
        self.kernel = kernel; self.storage = storage
        self.chunkSize = max(64, min(chunkSize, 1_048_576))
        self.workers = max(1, min(workers, 64))
    }
}

public protocol SearchEngine {
    func search(_ request: SearchRequest, snapshot: IndexSnapshot, cancellation: CancellationToken?) throws -> ResultHandle
}

@inline(__always) public func monotonicMilliseconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
}

public func normalizedSearchKey(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping
}
