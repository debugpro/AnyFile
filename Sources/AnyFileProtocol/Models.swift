import Foundation

// Canonical value types shared by the engine and its lightweight IPC clients.
// Codable field names and saved values remain identical across this module split.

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
    package func addingRetainedBytes(_ bytes: Int) -> SearchMetrics {
        SearchMetrics(preparationMs: preparationMs, scanWallMs: scanWallMs,
            workerScanRankMs: workerScanRankMs, workerFinalizeMs: workerFinalizeMs,
            mergeMs: mergeMs, totalMs: totalMs, retainedBytes: retainedBytes + bytes,
            bitmapChunks: bitmapChunks, sparseChunks: sparseChunks)
    }

    public init(preparationMs: Double,
        scanWallMs: Double,
        workerScanRankMs: Double,
        workerFinalizeMs: Double,
        mergeMs: Double,
        totalMs: Double,
        retainedBytes: Int,
        bitmapChunks: Int,
        sparseChunks: Int) {
        self.preparationMs = preparationMs
        self.scanWallMs = scanWallMs
        self.workerScanRankMs = workerScanRankMs
        self.workerFinalizeMs = workerFinalizeMs
        self.mergeMs = mergeMs
        self.totalMs = totalMs
        self.retainedBytes = retainedBytes
        self.bitmapChunks = bitmapChunks
        self.sparseChunks = sparseChunks
    }
}

public struct ScanIssue: Codable, Equatable {
    public let path: String
    public let message: String

    public init(path: String,
        message: String) {
        self.path = path
        self.message = message
    }
}

public struct ScanCoverage: Codable, Equatable {
    public var errors = 0
    public var samples: [ScanIssue] = []
    public var reachedLimit = false
    public var excludedPaths: [String] = []
    public var isPartial: Bool { errors > 0 || reachedLimit }
    package mutating func record(_ path: String, _ error: Error) {
        errors += 1
        if samples.count < 20 { samples.append(ScanIssue(path: path, message: error.localizedDescription)) }
    }

    public init(errors: Int = 0,
        samples: [ScanIssue] = [],
        reachedLimit: Bool = false,
        excludedPaths: [String] = []) {
        self.errors = errors
        self.samples = samples
        self.reachedLimit = reachedLimit
        self.excludedPaths = excludedPaths
    }
}

public struct IndexManifest: Codable {
    public let formatVersion: Int
    public let token: SnapshotToken
    public let root: String
    public let startedAt: Date
    public let completedAt: Date
    public let entryCount: Int
    public let coverage: ScanCoverage
    public let segment: String
    public let segmentBytes: Int
    public let normalization: String
    public var base: BaseSegmentReference? = nil
    public var deltas: [DeltaReference]? = nil
    package var usesMappedBase: Bool { (4...6).contains(formatVersion) }
    package var deltaTransactions: Int { (deltas ?? []).reduce(0) { $0 + $1.transactionCount } }
    public var storageFiles: [String] { [segment] + (deltas ?? []).filter { !$0.isJournaled }.map(\.file) }
    public var totalSegmentBytes: Int { segmentBytes + (deltas ?? []).reduce(0) { $0 + $1.bytes } }

    public init(formatVersion: Int,
        token: SnapshotToken,
        root: String,
        startedAt: Date,
        completedAt: Date,
        entryCount: Int,
        coverage: ScanCoverage,
        segment: String,
        segmentBytes: Int,
        normalization: String,
        base: BaseSegmentReference? = nil,
        deltas: [DeltaReference]? = nil) {
        self.formatVersion = formatVersion
        self.token = token
        self.root = root
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.entryCount = entryCount
        self.coverage = coverage
        self.segment = segment
        self.segmentBytes = segmentBytes
        self.normalization = normalization
        self.base = base
        self.deltas = deltas
    }
}

public struct BaseSegmentReference: Codable {
    public let token: SnapshotToken
    public let entryCount: Int

    public init(token: SnapshotToken,
        entryCount: Int) {
        self.token = token
        self.entryCount = entryCount
    }
}

public struct DeltaReference: Codable {
    public let file: String
    public let bytes: Int
    public let parent: SnapshotToken
    public let token: SnapshotToken
    public let changeCount: Int
    public let entryCount: Int
    /// Present only for a flat pack of individually validated identity transactions.
    public var transactions: Int? = nil
    /// Small transactions share the manifest's SQLite WAL commit, rather than
    /// creating and synchronizing another inode. Packs remain immutable files.
    public var journal: Bool? = nil
    package var transactionCount: Int { transactions ?? 1 }
    package var isJournaled: Bool { journal == true }

    public init(file: String,
        bytes: Int,
        parent: SnapshotToken,
        token: SnapshotToken,
        changeCount: Int,
        entryCount: Int,
        transactions: Int? = nil,
        journal: Bool? = nil) {
        self.file = file
        self.bytes = bytes
        self.parent = parent
        self.token = token
        self.changeCount = changeCount
        self.entryCount = entryCount
        self.transactions = transactions
        self.journal = journal
    }
}

public struct ReclamationReport: Codable {
    public var removedFiles = 0
    public var removedBytes: Int64 = 0
    public var deferred = false
    public var error: String?
    public var removedJournalRows: Int? = nil
    public var removedJournalBytes: Int? = nil

    public init(removedFiles: Int = 0,
        removedBytes: Int64 = 0,
        deferred: Bool = false,
        error: String? = nil,
        removedJournalRows: Int? = nil,
        removedJournalBytes: Int? = nil) {
        self.removedFiles = removedFiles
        self.removedBytes = removedBytes
        self.deferred = deferred
        self.error = error
        self.removedJournalRows = removedJournalRows
        self.removedJournalBytes = removedJournalBytes
    }
}

public struct StorageWriteReport: Codable {
    public let mode: String
    public let writtenBytes: Int
    public let changedEntries: Int
    public let activeFiles: Int
    public var encodedOperations: Int? = nil
    public var subtreeMoves: Int? = nil
    public var journalBytes: Int? = nil
    public var reclamation = ReclamationReport()

    public init(mode: String,
        writtenBytes: Int,
        changedEntries: Int,
        activeFiles: Int,
        encodedOperations: Int? = nil,
        subtreeMoves: Int? = nil,
        journalBytes: Int? = nil,
        reclamation: ReclamationReport = ReclamationReport()) {
        self.mode = mode
        self.writtenBytes = writtenBytes
        self.changedEntries = changedEntries
        self.activeFiles = activeFiles
        self.encodedOperations = encodedOperations
        self.subtreeMoves = subtreeMoves
        self.journalBytes = journalBytes
        self.reclamation = reclamation
    }
}

public struct ResidentStatus: Codable {
    public var state: String = "starting"
    public var manifest: IndexManifest?
    public var lastError: String?
    public var fullScans: Int = 0
    public var incrementalBatches: Int = 0
    /// Runtime-only diagnostics; these fields are never saved in the index.
    public var memoryPublications: UInt64? = nil
    public var durablePublications: UInt64? = nil
    /// Encoded index payload, excluding SQLite/filesystem write amplification.
    public var indexPayloadBytesWritten: UInt64? = nil
    public var incrementalInspectedEntries: UInt64? = nil
    public var pendingPersistence: Bool? = nil
    public var fullScanAttempts: UInt64? = nil
    public var fullScanReasons: [String: UInt64]? = nil
    public var lastFullScanReason: String? = nil
    public var scopedVolumeRepairs: UInt64? = nil
    public var ignoredTopologyEvents: UInt64? = nil
    /// Bounded runtime diagnostics. Paths are local-only and never persisted.
    public var lastRepairScopes: [String]? = nil
    public var inspectedByDirectory: [String: UInt64]? = nil
    public var otherInspectedEntries: UInt64? = nil
    public var payloadBytesByWriteMode: [String: UInt64]? = nil
    public var staticReadOnlyScopes: [String]? = nil
    public var readOnlyPeriodicSkips: UInt64? = nil
    public var periodicRepairBatches: UInt64? = nil
    public var lastRootValidationFailure: String? = nil
    public var storageReclamationPasses: UInt64? = nil
    /// Bounded runtime records, never part of the durable index schema.
    public var repairEvents: [[String: String]]? = nil
    /// Process I/O observed during each phase; concurrent workers may overlap.
    public var phaseIO: [String: [String: UInt64]]? = nil
    public var lastInspectedEntries: Int = 0
    public var lastUpdateMs: Double = 0
    public var pendingPaths: Int = 0
    public var workingSetRelocations: Int = 0
    public var lastStorageWrite: StorageWriteReport?
    public var memoryUpdate: MemoryUpdateReport?
    public var identitySession: UUID?
    public var startupStageMs: [String: Double]?
    /// First-build progress, separate from readiness/state and never persisted.
    public var startupPhase: String?
    public var recoveryStageMs: [String: Double]?
    public var recoverySearchRows: SearchColumnReuseReport?
    public var recoveryIdentityRows: IdentityBindingReport?
    public var reclamation = ReclamationReport()
    public var recovery = "initial full reconciliation"
    public var durableEventID: UInt64 = 0
    public var durableVolumeCursors: [String: UInt64]?
    public var scannedEntries: Int?
    public var entryLimit: Int?
    public var restoringIdentities: Bool?
    public var reconciling: Bool?
    public var searchableAfterMs: Double?
    public var compacting: Bool?
    public var compressingStorage: Bool?
    public var maintenanceError: String?
    public var resumedFromHistory: Bool?
    public var startupRescanScopes: [String]?
    public var replayingHistory: Bool?
    public var historyReplayMs: Double?
    public var historyInspectedEntries: Int?
    public var storageRelocationFrom: String?
    public var storageRelocationInspectedEntries: Int?
    /// Storage may be replaced without a logical token change during compaction.
    /// Window leases must then refresh so they stop retaining retired pages.
    public var storageRevision: UUID?

    public init(state: String = "starting",
        manifest: IndexManifest? = nil,
        lastError: String? = nil,
        fullScans: Int = 0,
        incrementalBatches: Int = 0,
        lastInspectedEntries: Int = 0,
        lastUpdateMs: Double = 0,
        pendingPaths: Int = 0,
        workingSetRelocations: Int = 0,
        lastStorageWrite: StorageWriteReport? = nil,
        memoryUpdate: MemoryUpdateReport? = nil,
        identitySession: UUID? = nil,
        startupStageMs: [String: Double]? = nil,
        startupPhase: String? = nil,
        recoveryStageMs: [String: Double]? = nil,
        recoverySearchRows: SearchColumnReuseReport? = nil,
        recoveryIdentityRows: IdentityBindingReport? = nil,
        reclamation: ReclamationReport = ReclamationReport(),
        recovery: String = "initial full reconciliation",
        durableEventID: UInt64 = 0,
        durableVolumeCursors: [String: UInt64]? = nil,
        scannedEntries: Int? = nil,
        entryLimit: Int? = nil,
        restoringIdentities: Bool? = nil,
        reconciling: Bool? = nil,
        searchableAfterMs: Double? = nil,
        compacting: Bool? = nil,
        compressingStorage: Bool? = nil,
        maintenanceError: String? = nil,
        resumedFromHistory: Bool? = nil,
        startupRescanScopes: [String]? = nil,
        replayingHistory: Bool? = nil,
        historyReplayMs: Double? = nil,
        historyInspectedEntries: Int? = nil,
        storageRelocationFrom: String? = nil,
        storageRelocationInspectedEntries: Int? = nil,
        storageRevision: UUID? = nil) {
        self.state = state
        self.manifest = manifest
        self.lastError = lastError
        self.fullScans = fullScans
        self.incrementalBatches = incrementalBatches
        self.lastInspectedEntries = lastInspectedEntries
        self.lastUpdateMs = lastUpdateMs
        self.pendingPaths = pendingPaths
        self.workingSetRelocations = workingSetRelocations
        self.lastStorageWrite = lastStorageWrite
        self.memoryUpdate = memoryUpdate
        self.identitySession = identitySession
        self.startupStageMs = startupStageMs
        self.startupPhase = startupPhase
        self.recoveryStageMs = recoveryStageMs
        self.recoverySearchRows = recoverySearchRows
        self.recoveryIdentityRows = recoveryIdentityRows
        self.reclamation = reclamation
        self.recovery = recovery
        self.durableEventID = durableEventID
        self.durableVolumeCursors = durableVolumeCursors
        self.scannedEntries = scannedEntries
        self.entryLimit = entryLimit
        self.restoringIdentities = restoringIdentities
        self.reconciling = reconciling
        self.searchableAfterMs = searchableAfterMs
        self.compacting = compacting
        self.compressingStorage = compressingStorage
        self.maintenanceError = maintenanceError
        self.resumedFromHistory = resumedFromHistory
        self.startupRescanScopes = startupRescanScopes
        self.replayingHistory = replayingHistory
        self.historyReplayMs = historyReplayMs
        self.historyInspectedEntries = historyInspectedEntries
        self.storageRelocationFrom = storageRelocationFrom
        self.storageRelocationInspectedEntries = storageRelocationInspectedEntries
        self.storageRevision = storageRevision
    }
}

/// Durable selection identity within an index lineage, never a filesystem operation capability.
public struct StableEntryID: Hashable, Codable {
    public let session: UUID
    public let value: UInt64

    public init(session: UUID,
        value: UInt64) {
        self.session = session
        self.value = value
    }
}

public struct MemoryUpdateReport: Codable {
    public let pages: Int
    public let reusedPages: Int
    public let rebuiltRows: Int
    public let rebuiltSearchRows: Int

    public init(pages: Int,
        reusedPages: Int,
        rebuiltRows: Int,
        rebuiltSearchRows: Int) {
        self.pages = pages
        self.reusedPages = reusedPages
        self.rebuiltRows = rebuiltRows
        self.rebuiltSearchRows = rebuiltSearchRows
    }
}

public struct SearchColumnReuseReport: Codable {
    public var copiedRows = 0
    public var normalizedRows = 0

    public init(copiedRows: Int = 0,
        normalizedRows: Int = 0) {
        self.copiedRows = copiedRows
        self.normalizedRows = normalizedRows
    }
}

public struct IdentityBindingReport: Codable {
    public var parentRows = 0
    public var pathRows = 0

    public init(parentRows: Int = 0,
        pathRows: Int = 0) {
        self.parentRows = parentRows
        self.pathRows = pathRows
    }
}

public enum BrowseSort: String, Codable, CaseIterable { case name, path, size, modified }
