import Foundation
import SearchCore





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
    let metadata: ScanMetadata
    let observations: ScanObservations?
    private let encodedRecords: CompressedScanRecords?
    /// Transient uncertainty scopes, not part of the on-disk format or IPC diagnostics.
    var unreadablePaths: [String]? = nil

    init(root: String, startedAt: Date, completedAt: Date, coverage: ScanCoverage,
         search: IndexSnapshot, parents: [UInt32], metadata: [EntryMetadata],
         observations: [EntryObservation]? = nil, unreadablePaths: [String]? = nil) {
        self.root = root; self.startedAt = startedAt; self.completedAt = completedAt
        self.coverage = coverage; self.search = search; self.parents = parents; self.metadata = ScanMetadata(metadata)
        encodedRecords = nil
        self.observations = observations.map(ScanObservations.init); self.unreadablePaths = unreadablePaths
    }

    init(root: String, startedAt: Date, completedAt: Date, coverage: ScanCoverage,
         search: IndexSnapshot, parents: [UInt32], metadata: [EntryMetadata],
         compactObservations: [ScanObservation], unreadablePaths: [String]? = nil) {
        self.root = root; self.startedAt = startedAt; self.completedAt = completedAt
        self.coverage = coverage; self.search = search; self.parents = parents; self.metadata = ScanMetadata(metadata)
        encodedRecords = nil
        observations = ScanObservations(metadata: metadata, compact: compactObservations)
        self.unreadablePaths = unreadablePaths
    }

    init(root: String, startedAt: Date, completedAt: Date, coverage: ScanCoverage,
         search: IndexSnapshot, parents: [UInt32], encodedRecords: CompressedScanRecords,
         unreadablePaths: [String]? = nil) {
        precondition(search.count == encodedRecords.count && parents.count == search.count)
        self.root = root; self.startedAt = startedAt; self.completedAt = completedAt
        self.coverage = coverage; self.search = search; self.parents = parents
        self.encodedRecords = encodedRecords
        metadata = ScanMetadata(encodedRecords); observations = ScanObservations(encodedRecords)
        self.unreadablePaths = unreadablePaths
    }

    func entry(at row: Int) -> TreeEntry {
        if let encodedRecords { return encodedRecords.entry(at: row) }
        return TreeEntry(kind: search.kind(at: row), metadata: metadata[row], observation: observations?[row])
    }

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
