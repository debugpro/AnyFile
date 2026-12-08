import Foundation
import SearchCore

/// Transient scan data only. Rows borrow names from one captured COW generation
/// when the bytes are identical; new spellings live in a contiguous UTF-8 arena.
/// Records retain the existing lossless block codec, including absent observations.
final class ReferencedChanges: RandomAccessCollection {
    typealias Index = Int
    typealias Element = ReferencedScan.ChangedRow
    fileprivate static let literalBit: UInt64 = 1 << 63
    static let batchRows = BlockedEntryRecords.blockRows * 16
    private let reference: EntryTable
    private let rows: [UInt32]
    private let names: [UInt64]
    private let nameBytes: [UInt8]
    private let blocks: [BlockedEntryRecords]
    let encodedRecordBytes: Int
    var startIndex: Int { 0 }
    var endIndex: Int { rows.count }
    var literalNameBytes: Int { nameBytes.count }
    var storageBytes: Int { rows.count * 4 + names.count * 8 + nameBytes.count + encodedRecordBytes + rows.count }
    func row(at index: Int) -> Int { Int(rows[index]) }

    fileprivate init(reference: EntryTable, rows: [UInt32], names: [UInt64], nameBytes: [UInt8],
                     blocks: [BlockedEntryRecords], encodedRecordBytes: Int) {
        self.reference = reference; self.rows = rows; self.names = names
        self.nameBytes = nameBytes; self.blocks = blocks; self.encodedRecordBytes = encodedRecordBytes
    }

    subscript(index: Int) -> Element {
        precondition(index >= 0 && index < count)
        let token = names[index]
        let name: String
        if token & Self.literalBit == 0 {
            // The builder verified this exact immutable generation and spelling.
            name = reference.edge(atNode: token)!.name
        } else {
            let offset = Int(token & ~Self.literalBit)
            let length = nameBytes.withUnsafeBytes {
                Int(UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))
            }
            name = String(decoding: nameBytes[(offset + 8)..<(offset + 8 + length)], as: UTF8.self)
        }
        let record = blocks[index / Self.batchRows].entry(at: index % Self.batchRows)
        return Element(row: Int(rows[index]), name: name, entry: record)
    }
}

struct ReferencedChangesBuilder {
    private let reference: EntryTable
    private var rows: [UInt32] = [], names: [UInt64] = []
    private var nameBytes: [UInt8] = []
    private var pending: [TreeEntry] = []
    private var blocks: [BlockedEntryRecords] = []
    private var encodedBytes = 0
    private var finished = false
    init(reference: EntryTable) { self.reference = reference }

    mutating func append(row: Int, name: String, borrowedName: UInt32?, entry: TreeEntry) throws {
        guard !finished, let coordinate = UInt32(exactly: row), coordinate != .max,
              rows.last.map({ $0 < coordinate }) ?? true, IdentityNode.validName(name) else {
            throw invalidIndex("reference change builder row/name/state")
        }
        do {
            let token: UInt64
            if let borrowedName {
                guard borrowedName != 0, borrowedName != .max,
                      reference.nameBytesEqual(name, at: borrowedName) else { throw invalidIndex("reference borrowed name") }
                token = UInt64(borrowedName)
            } else {
                let offset = nameBytes.count
                let (headerEnd, overflow) = offset.addingReportingOverflow(8)
                let (_, lengthOverflow) = headerEnd.addingReportingOverflow(name.utf8.count)
                guard !overflow, !lengthOverflow else { throw invalidIndex("reference name arena capacity") }
                var length = UInt64(name.utf8.count).littleEndian
                withUnsafeBytes(of: &length) { nameBytes.append(contentsOf: $0) }
                nameBytes.append(contentsOf: name.utf8)
                token = ReferencedChanges.literalBit | UInt64(offset)
            }
            rows.append(coordinate); names.append(token); pending.append(entry)
            if pending.count == ReferencedChanges.batchRows { try flush() }
        } catch { finished = true; throw error }
    }

    private mutating func flush() throws {
        guard !pending.isEmpty else { return }
        // Bounded sixteen-block batch amortizes encoder setup and immutable objects.
        // 96 bytes/row plus 4 KiB covers eleven full-width fields and headers.
        var bytes = [UInt8](repeating: 0, count: ReferencedChanges.batchRows * 96 + 4096)
        let used = try BlockedEntryRecords.encode(count: pending.count, entryAt: { pending[$0] }) { offset, data in
            guard offset >= 0, data.count <= bytes.count, offset <= bytes.count - data.count else {
                throw invalidIndex("reference record block extent")
            }
            bytes.replaceSubrange(offset..<offset + data.count, with: data)
        }
        let block = try BlockedEntryRecords(bytes: ImmutableColumn(Array(bytes.prefix(used))),
            kinds: ImmutableColumn(pending.map(\.kind)))
        blocks.append(block); encodedBytes += used
        pending.removeAll(keepingCapacity: true)
    }

    mutating func finish() throws -> ReferencedChanges {
        guard !finished else { throw invalidIndex("reference change builder finished") }
        do {
            try flush()
            let result = ReferencedChanges(reference: reference, rows: rows, names: names, nameBytes: nameBytes,
                blocks: blocks, encodedRecordBytes: encodedBytes)
            finished = true; rows = []; names = []; nameBytes = []; blocks = []; pending = []
            return result
        } catch { finished = true; throw error }
    }
}
