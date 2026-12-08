import Foundation
import SearchCore

/// Immutable, lossless scan records. Only one block of uncompressed entries is
/// needed while walking; metadata and observations share these encoded bytes.
/// The saved index still uses its existing authenticated record format.
final class CompressedScanRecords {
    private let blocks: [BlockedEntryRecords]
    fileprivate let directoryRows: [UInt64]
    let count: Int
    let encodedBytes: Int
    private let devices: ClosedRange<UInt64>?

    fileprivate init(blocks: [BlockedEntryRecords], directoryRows: [UInt64], count: Int, encodedBytes: Int, devices: ClosedRange<UInt64>?) {
        self.blocks = blocks; self.directoryRows = directoryRows
        self.count = count; self.encodedBytes = encodedBytes; self.devices = devices
    }

    func containsDevice(otherThan device: UInt64) -> Bool {
        guard let devices else { return false }
        return devices.lowerBound != device || devices.upperBound != device
    }

    func metadata(at row: Int) -> EntryMetadata {
        precondition(row >= 0 && row < count)
        return blocks[row / BlockedEntryRecords.blockRows].metadata(at: row % BlockedEntryRecords.blockRows)
    }

    func entry(at row: Int) -> TreeEntry {
        precondition(row >= 0 && row < count)
        return blocks[row / BlockedEntryRecords.blockRows].entry(at: row % BlockedEntryRecords.blockRows)
    }

    func observation(at row: Int) -> EntryObservation {
        // The builder rejects missing observations; the codec validates each
        // finished block before any view is published.
        entry(at: row).observation!
    }
}

struct CompressedScanRecordBuilder {
    private var pending: [TreeEntry] = []
    private var blocks: [[UInt8]] = []
    private var directoryRows: [UInt64] = []
    private var finished = false
    private var lowestDevice = UInt64.max, highestDevice: UInt64 = 0
    private(set) var count = 0

    mutating func append(_ entry: TreeEntry) throws {
        guard !finished, count < Int(UInt32.max) - 1, entry.observation != nil else {
            throw invalidIndex("scan record builder state or missing observation")
        }
        lowestDevice = min(lowestDevice, entry.metadata.device)
        highestDevice = max(highestDevice, entry.metadata.device)
        if count & 63 == 0 { directoryRows.append(0) }
        if entry.metadata.isDirectory { directoryRows[count >> 6] |= UInt64(1) << (count & 63) }
        pending.append(entry); count += 1
        if pending.count == BlockedEntryRecords.blockRows { try flush() }
    }

    private mutating func flush() throws {
        guard !pending.isEmpty else { return }
        // Eleven scalar fields, at most eight bytes each, plus format headers.
        // Retain only the used prefix, not this worst-case scratch capacity.
        var bytes = [UInt8](repeating: 0, count: BlockedEntryRecords.blockRows * 11 * 8 + 512)
        let used: Int
        do {
            used = try BlockedEntryRecords.encode(count: pending.count, entryAt: { pending[$0] }) { offset, data in
                guard offset >= 0, data.count <= bytes.count, offset <= bytes.count - data.count else {
                    throw invalidIndex("scan record block extent")
                }
                bytes.replaceSubrange(offset..<offset + data.count, with: data)
            }
        } catch {
            finished = true
            throw error
        }
        blocks.append(Array(bytes.prefix(used)))
        pending.removeAll(keepingCapacity: true)
    }

    mutating func finish(kinds: ImmutableColumn<UInt8>) throws -> CompressedScanRecords {
        guard !finished, kinds.count == count else { throw invalidIndex("scan record builder state or count") }
        try flush()
        var decoded: [BlockedEntryRecords] = [], bytes = 0
        decoded.reserveCapacity(blocks.count)
        for (index, block) in blocks.enumerated() {
            let start = index * BlockedEntryRecords.blockRows
            decoded.append(try BlockedEntryRecords(bytes: ImmutableColumn(block),
                kinds: kinds.slice(start..<min(count, start + BlockedEntryRecords.blockRows))))
            bytes += block.count
        }
        let result = CompressedScanRecords(blocks: decoded, directoryRows: directoryRows, count: count, encodedBytes: bytes,
            devices: count == 0 ? nil : lowestDevice...highestDevice)
        finished = true
        blocks.removeAll(); pending.removeAll(); directoryRows.removeAll()
        return result
    }
}

/// Internal scan view. Legacy array APIs materialize explicitly; initial mapped
/// publication reads individual records without allocating an all-row array.
struct ScanMetadata: RandomAccessCollection, Equatable {
    typealias Index = Int
    private enum Storage {
        case flat([EntryMetadata])
        case compressed(CompressedScanRecords)
    }
    private let storage: Storage
    init(_ values: [EntryMetadata]) { storage = .flat(values) }
    init(_ records: CompressedScanRecords) { storage = .compressed(records) }
    var startIndex: Int { 0 }
    var endIndex: Int {
        switch storage {
        case .flat(let values): return values.count
        case .compressed(let records): return records.count
        }
    }
    subscript(row: Int) -> EntryMetadata {
        switch storage {
        case .flat(let values): return values[row]
        case .compressed(let records): return records.metadata(at: row)
        }
    }
    var materialized: [EntryMetadata] {
        if case .flat(let values) = storage { return values }
        return Array(self)
    }
    func containsDevice(otherThan device: UInt64) -> Bool {
        switch storage {
        case .flat(let values): return values.contains { $0.device != device }
        case .compressed(let records): return records.containsDevice(otherThan: device)
        }
    }
    /// Parent validation needs one bit, not six decoded metadata fields. Borrow
    /// once for the full pass so per-row checks retain no arrays or owners.
    func withDirectories<T>(_ body: (_ isDirectory: (Int) -> Bool) throws -> T) rethrows -> T {
        switch storage {
        case .flat(let values):
            return try values.withUnsafeBufferPointer { rows in try body { rows[$0].isDirectory } }
        case .compressed(let records):
            return try records.directoryRows.withUnsafeBufferPointer { bits in
                try body { bits[$0 >> 6] & (UInt64(1) << ($0 & 63)) != 0 }
            }
        }
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.elementsEqual(rhs) }
}
