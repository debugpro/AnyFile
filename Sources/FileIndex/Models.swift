import Foundation
import SearchCore

public struct ScanIssue: Codable, Equatable {
    public let path: String
    public let message: String
}

public struct ScanCoverage: Codable, Equatable {
    public var errors = 0
    public var samples: [ScanIssue] = []
    public var reachedLimit = false
    public var excludedPaths: [String] = []
    public var isPartial: Bool { errors > 0 || reachedLimit }
    mutating func record(_ path: String, _ error: Error) {
        errors += 1
        if samples.count < 20 { samples.append(ScanIssue(path: path, message: error.localizedDescription)) }
    }
}

public struct EntryMetadata: Equatable {
    /// Observed identity only: inode can be reused and multiple paths can share it.
    public let device: UInt64
    public let inode: UInt64
    public let size: UInt64
    public let modificationSeconds: Int64
    public let modificationNanoseconds: UInt32
    public let mode: UInt32
    public var isDirectory: Bool { mode & 0o170000 == 0o040000 }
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
    public var storageFiles: [String] { [segment] + (deltas ?? []).map(\.file) }
    public var totalSegmentBytes: Int { segmentBytes + (deltas ?? []).reduce(0) { $0 + $1.bytes } }
}

public struct BaseSegmentReference: Codable {
    public let token: SnapshotToken
    public let entryCount: Int
}

public struct DeltaReference: Codable {
    public let file: String
    public let bytes: Int
    public let parent: SnapshotToken
    public let token: SnapshotToken
    public let changeCount: Int
    public let entryCount: Int
}

public struct ReclamationReport: Codable {
    public var removedFiles = 0
    public var removedBytes: Int64 = 0
    public var deferred = false
    public var error: String?
}

public struct StorageWriteReport: Codable {
    public let mode: String
    public let writtenBytes: Int
    public let changedEntries: Int
    public let activeFiles: Int
    public var encodedOperations: Int? = nil
    public var subtreeMoves: Int? = nil
    public var reclamation = ReclamationReport()
}

public final class FileIndexSnapshot {
    public let manifest: IndexManifest
    public let search: IndexSnapshot
    public let parents: [UInt32]
    public let metadata: [EntryMetadata]
    init(manifest: IndexManifest, search: IndexSnapshot, parents: [UInt32], metadata: [EntryMetadata]) {
        self.manifest = manifest; self.search = search; self.parents = parents; self.metadata = metadata
    }
    public func path(at row: Int) -> String {
        precondition((0..<search.count).contains(row))
        var components: [String] = [], current = UInt32(row)
        while current != UInt32.max {
            components.append(search.name(at: Int(current)))
            current = parents[Int(current)]
        }
        let prefix = manifest.root == "/" ? "" : manifest.root
        return prefix + "/" + components.reversed().joined(separator: "/")
    }
}

struct ScannedIndex {
    let root: String
    let startedAt: Date
    let completedAt: Date
    let coverage: ScanCoverage
    let search: IndexSnapshot
    let parents: [UInt32]
    let metadata: [EntryMetadata]
    var observations: [EntryObservation]? = nil
    /// Transient uncertainty scopes, not part of the on-disk format or IPC diagnostics.
    var unreadablePaths: [String]? = nil
}

func invalidIndex(_ reason: String) -> SearchError {
    .invalidRequest("Index error: \(reason). Rebuild with the index command if needed.")
}


extension ScannedIndex {
    init(snapshot: FileIndexSnapshot) {
        self.init(root: snapshot.manifest.root, startedAt: snapshot.manifest.startedAt,
            completedAt: snapshot.manifest.completedAt, coverage: snapshot.manifest.coverage,
            search: snapshot.search, parents: snapshot.parents, metadata: snapshot.metadata)
    }
}
