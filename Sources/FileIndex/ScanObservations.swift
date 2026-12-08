import Foundation

/// Scans already store device, inode and type in their metadata column. Retain
/// only the additional birth/link fields, without narrowing signed timestamps.
struct ScanObservation {
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let generation: UInt32
    let links: UInt16

    init(_ value: EntryObservation) {
        birthSeconds = value.object.birthSeconds
        birthNanoseconds = value.object.birthNanoseconds
        generation = value.object.generation; links = value.links
    }
    func value(metadata: EntryMetadata) -> EntryObservation {
        EntryObservation(object: ObjectObservation(device: metadata.device, inode: metadata.inode,
            birthSeconds: birthSeconds, birthNanoseconds: birthNanoseconds, generation: generation,
            type: metadata.mode & 0o170000), links: links)
    }
}

/// A value view; metadata and compact observations retain the same immutable
/// COW arrays or encoded records as ScannedIndex. Reading one observation never
/// builds a full copy.
struct ScanObservations: RandomAccessCollection {
    typealias Index = Int
    private enum Storage {
        case legacy([EntryObservation])
        case compact([EntryMetadata], [ScanObservation])
        case compressed(CompressedScanRecords)
    }
    private let storage: Storage
    init(_ values: [EntryObservation]) { storage = .legacy(values) }
    init(metadata: [EntryMetadata], compact: [ScanObservation]) { storage = .compact(metadata, compact) }
    init(_ records: CompressedScanRecords) { storage = .compressed(records) }
    var startIndex: Int { 0 }
    var endIndex: Int {
        switch storage {
        case .legacy(let values): return values.count
        case .compact(_, let values): return values.count
        case .compressed(let records): return records.count
        }
    }
    subscript(row: Int) -> EntryObservation {
        switch storage {
        case .legacy(let values): return values[row]
        case .compact(let metadata, let values): return values[row].value(metadata: metadata[row])
        case .compressed(let records): return records.observation(at: row)
        }
    }
    /// Encoded storage is shared with metadata; charge its full payload here,
    /// rather than implying that observations own a separate compressed copy.
    var columnBytes: Int {
        switch storage {
        case .legacy(let values): return values.count * MemoryLayout<EntryObservation>.stride
        case .compact(_, let values): return values.count * MemoryLayout<ScanObservation>.stride
        case .compressed(let records): return records.encodedBytes
        }
    }
}
