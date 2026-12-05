import Foundation
import SearchCore

/// Lossless random-access records for the version3 mapped segment. The outer
/// immutable segment authenticates these bytes; this validates shape and domains.
final class BlockedEntryRecords {
    static let blockRows = 128
    private static let fields = 11, headerBytes = 64, fieldBytes = 11
    private static let blockHeaderBytes = fields * fieldBytes
    private static let sign: UInt64 = 1 << 63
    private static let magic = Array("EMMETA01".utf8)
    let bytes: ImmutableColumn<UInt8>
    let kinds: ImmutableColumn<UInt8>
    var count: Int { kinds.count }

    /// One block of scalar scratch and one eight-byte offset per block. The
    /// caller writes only to a disposable staging file and atomically publishes
    /// after success. A callback error leaves an incomplete, unpublished file.
    static func encode(count: Int, entryAt: (Int) throws -> TreeEntry,
                       emit: (Int, Data) throws -> Void) throws -> Int {
        try encode(count: count, forEachEntry: { visit in
            for row in 0..<max(0, count) { try visit(entryAt(row)) }
        }, emit: emit)
    }

    static func encode(count: Int, forEachEntry: (_ visit: (TreeEntry) throws -> Void) throws -> Void,
                       emit: (Int, Data) throws -> Void) throws -> Int {
        // Both callbacks execute synchronously. The dynamic borrow lets the
        // visitor call the writer without Swift treating two nonescaping
        // function arguments as potentially re-entrant accesses to one variable.
        return try withoutActuallyEscaping(emit) { emit in
            guard count >= 0, count < Int(UInt32.max) else { throw invalidIndex("blocked record count") }
            let blocks = (count + blockRows - 1) / blockRows
            var offsets: [UInt64] = []
            offsets.reserveCapacity(blocks + 1)
            var cursor = headerBytes + (blocks + 1) * 8
            var received = 0, entries: [TreeEntry] = []
            entries.reserveCapacity(blockRows)
            // Reuse one transposed scalar block and one byte arena. No small
            // per-record arrays and no Data append for each encoded byte.
            var values = [UInt64](repeating: 0, count: blockRows * fields)
            var block = Data(repeating: 0, count: blockHeaderBytes + blockRows * fields * 8)
            func flush() throws {
                let rows = entries.count
                guard rows > 0 else { return }
                for (row, entry) in entries.enumerated() {
                    let m = entry.metadata
                    guard m.modificationNanoseconds < 1_000_000_000 else { throw invalidIndex("blocked modification nanoseconds") }
                    values[row] = m.device
                    values[blockRows + row] = m.inode
                    values[2 * blockRows + row] = m.size
                    values[3 * blockRows + row] = signed(m.modificationSeconds)
                    values[4 * blockRows + row] = UInt64(m.modificationNanoseconds)
                    values[5 * blockRows + row] = UInt64(m.mode)
                    if let observation = entry.observation {
                        let o = observation.object
                        guard o.device == m.device, o.inode == m.inode, o.type == m.mode & 0o170000,
                              o.birthNanoseconds >= 0, o.birthNanoseconds < 1_000_000_000 else {
                            throw invalidIndex("blocked observation disagrees with record")
                        }
                        values[6 * blockRows + row] = signed(o.birthSeconds)
                        values[7 * blockRows + row] = UInt64(o.birthNanoseconds)
                        values[8 * blockRows + row] = UInt64(o.generation)
                        values[9 * blockRows + row] = UInt64(observation.links)
                        values[10 * blockRows + row] = 1
                    } else {
                        values[6 * blockRows + row] = signed(0)
                        for field in 7...10 { values[field * blockRows + row] = 0 }
                    }
                }
                var used = blockHeaderBytes
                block.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    for field in 0..<fields {
                        var low = UInt64.max, high: UInt64 = 0
                        let start = field * blockRows
                        for row in 0..<rows {
                            let value = values[start + row]
                            low = min(low, value); high = max(high, value)
                        }
                        let width = byteWidth(high - low), header = field * fieldBytes
                        put(low, into: raw, at: header, width: 8)
                        raw[header + 8] = UInt8(width)
                        put(UInt64(used), into: raw, at: header + 9, width: 2)
                        for row in 0..<rows {
                            put(values[start + row] - low, into: raw, at: used, width: width)
                            used += width
                        }
                    }
                }
                offsets.append(UInt64(cursor))
                // Data's COW preserves blocks retained by arbitrary emitters.
                // The production emitter only borrows these bytes for pwrite.
                try emit(cursor, block.prefix(used))
                cursor += used
                entries.removeAll(keepingCapacity: true)
            }
            try forEachEntry { entry in
                guard received < count else { throw invalidIndex("too many blocked records") }
                entries.append(entry); received += 1
                if entries.count == blockRows { try flush() }
            }
            guard received == count else { throw invalidIndex("missing blocked records") }
            try flush()
            offsets.append(UInt64(cursor))
            var table = Data(repeating: 0, count: offsets.count * 8)
            for (index, offset) in offsets.enumerated() { put(offset, into: &table, at: index * 8, width: 8) }
            try emit(headerBytes, table)
            var header = Data(repeating: 0, count: headerBytes)
            header.replaceSubrange(0..<8, with: magic)
            put(1, into: &header, at: 8, width: 4)
            put(UInt64(blockRows), into: &header, at: 12, width: 4)
            put(UInt64(count), into: &header, at: 16, width: 8)
            put(UInt64(blocks), into: &header, at: 24, width: 8)
            put(UInt64(cursor), into: &header, at: 32, width: 8)
            put(UInt64(fields), into: &header, at: 40, width: 4)
            try emit(0, header)
            return cursor
        }
    }

    init(bytes: ImmutableColumn<UInt8>, kinds: ImmutableColumn<UInt8>) throws {
        guard bytes.count >= Self.headerBytes + 8 else { throw invalidIndex("short blocked records") }
        try bytes.withUnsafeBytes { raw in
            guard raw.prefix(8).elementsEqual(Self.magic), Self.load(raw, 8, 4) == 1,
                  Self.load(raw, 12, 4) == UInt64(Self.blockRows),
                  Self.load(raw, 16, 8) == UInt64(kinds.count), kinds.count < Int(UInt32.max),
                  Self.load(raw, 32, 8) == UInt64(raw.count), Self.load(raw, 40, 4) == UInt64(Self.fields),
                  raw[44..<64].allSatisfy({ $0 == 0 }) else { throw invalidIndex("blocked header") }
            let blocks = (kinds.count + Self.blockRows - 1) / Self.blockRows
            let tableEnd = Self.headerBytes + (blocks + 1) * 8
            guard Self.load(raw, 24, 8) == UInt64(blocks), tableEnd <= raw.count else { throw invalidIndex("blocked offsets") }
            var end = tableEnd
            for block in 0..<blocks {
                let startValue = Self.load(raw, Self.headerBytes + block * 8, 8)
                let nextValue = Self.load(raw, Self.headerBytes + (block + 1) * 8, 8)
                guard startValue == UInt64(end), nextValue <= UInt64(raw.count),
                      nextValue >= startValue + UInt64(Self.blockHeaderBytes) else { throw invalidIndex("blocked extent") }
                let start = end, next = Int(nextValue), rows = min(Self.blockRows, kinds.count - block * Self.blockRows)
                var payload = Self.blockHeaderBytes
                for field in 0..<Self.fields {
                    let header = start + field * Self.fieldBytes
                    let base = Self.load(raw, header, 8), width = Int(raw[header + 8])
                    guard width <= 8, Self.load(raw, header + 9, 2) == UInt64(payload),
                          payload + width * rows <= next - start else { throw invalidIndex("blocked field extent") }
                    var smallest = UInt64.max, largest: UInt64 = 0
                    for row in 0..<rows {
                        let delta = Self.load(raw, start + payload + row * width, width)
                        let (value, overflow) = base.addingReportingOverflow(delta)
                        guard !overflow, Self.valid(value, field: field) else { throw invalidIndex("blocked field value") }
                        smallest = min(smallest, delta); largest = max(largest, delta)
                    }
                    guard smallest == 0, Self.byteWidth(largest) == width else { throw invalidIndex("noncanonical blocked field") }
                    payload += width * rows
                }
                guard start + payload == next else { throw invalidIndex("blocked trailing bytes") }
                for row in 0..<rows where Self.value(raw, block: start, row: row, field: 10) == 0 {
                    guard Self.value(raw, block: start, row: row, field: 6) == Self.signed(0),
                          (7...9).allSatisfy({ Self.value(raw, block: start, row: row, field: $0) == 0 }) else {
                        throw invalidIndex("noncanonical absent blocked observation")
                    }
                }
                end = next
            }
            guard end == raw.count, Self.load(raw, Self.headerBytes + blocks * 8, 8) == UInt64(end) else {
                throw invalidIndex("blocked final offset")
            }
        }
        self.bytes = bytes; self.kinds = kinds
    }

    func withMetadata<T>(_ body: (_ at: (Int) -> EntryMetadata) throws -> T) rethrows -> T {
        try bytes.withUnsafeBytes { raw in
            try body { row in
                precondition(row >= 0 && row < self.count)
                let block = Int(Self.load(raw, Self.headerBytes + (row / Self.blockRows) * 8, 8))
                return Self.metadata(raw, block: block, row: row % Self.blockRows)
            }
        }
    }
    func withSortKeys<Key: RecordSortKey, T>(_ type: Key.Type,
        _ body: (_ at: (Int) -> Key) throws -> T) rethrows -> T {
        try bytes.withUnsafeBytes { raw in
            try body { row in
                precondition(row >= 0 && row < self.count)
                let block = Int(Self.load(raw, Self.headerBytes + (row / Self.blockRows) * 8, 8))
                let local = row % Self.blockRows
                return Key.readingBlocked { Self.value(raw, block: block, row: local, field: $0) }
            }
        }
    }
    func metadata(at row: Int) -> EntryMetadata {
        precondition(row >= 0 && row < count)
        return bytes.withUnsafeBytes { raw in
            let block = Int(Self.load(raw, Self.headerBytes + (row / Self.blockRows) * 8, 8))
            return Self.metadata(raw, block: block, row: row % Self.blockRows)
        }
    }
    func entry(at row: Int) -> TreeEntry {
        precondition(row >= 0 && row < count)
        return bytes.withUnsafeBytes { raw in
            let block = Int(Self.load(raw, Self.headerBytes + (row / Self.blockRows) * 8, 8)), local = row % Self.blockRows
            let metadata = Self.metadata(raw, block: block, row: local)
            var entry = TreeEntry(kind: kinds[row], metadata: metadata)
            if Self.value(raw, block: block, row: local, field: 10) != 0 {
                let object = ObjectObservation(device: metadata.device, inode: metadata.inode,
                    birthSeconds: Self.unsigned(Self.value(raw, block: block, row: local, field: 6)),
                    birthNanoseconds: Int64(Self.value(raw, block: block, row: local, field: 7)),
                    generation: UInt32(Self.value(raw, block: block, row: local, field: 8)), type: metadata.mode & 0o170000)
                entry.observation = EntryObservation(object: object, links: UInt16(Self.value(raw, block: block, row: local, field: 9)))
            }
            return entry
        }
    }
    private static func metadata(_ raw: UnsafeRawBufferPointer, block: Int, row: Int) -> EntryMetadata {
        EntryMetadata(device: value(raw, block: block, row: row, field: 0), inode: value(raw, block: block, row: row, field: 1),
            size: value(raw, block: block, row: row, field: 2), modificationSeconds: unsigned(value(raw, block: block, row: row, field: 3)),
            modificationNanoseconds: UInt32(value(raw, block: block, row: row, field: 4)), mode: UInt32(value(raw, block: block, row: row, field: 5)))
    }
    @inline(__always) private static func value(_ raw: UnsafeRawBufferPointer, block: Int, row: Int, field: Int) -> UInt64 {
        let header = block + field * fieldBytes, width = Int(raw[header + 8])
        return load(raw, header, 8) &+ load(raw, block + Int(load(raw, header + 9, 2)) + row * width, width)
    }
    private static func valid(_ value: UInt64, field: Int) -> Bool {
        switch field {
        case 4, 7: return value < 1_000_000_000
        case 5, 8: return value <= UInt64(UInt32.max)
        case 9: return value <= UInt64(UInt16.max)
        case 10: return value <= 1
        default: return true
        }
    }
    private static func signed(_ value: Int64) -> UInt64 { UInt64(bitPattern: value) ^ sign }
    private static func unsigned(_ value: UInt64) -> Int64 { Int64(bitPattern: value ^ sign) }
    private static func byteWidth(_ value: UInt64) -> Int { (64 - value.leadingZeroBitCount + 7) / 8 }
    private static func put(_ value: UInt64, into bytes: inout Data, at offset: Int, width: Int) {
        for byte in 0..<width { bytes[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8)) }
    }
    @inline(__always) private static func put(_ value: UInt64, into bytes: UnsafeMutableRawBufferPointer, at offset: Int, width: Int) {
        for byte in 0..<width { bytes[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8)) }
    }
    @inline(__always) private static func load(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ width: Int) -> UInt64 {
        switch width {
        case 0: return 0
        case 1: return UInt64(raw[offset])
        case 2: return UInt64(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
        case 3: return load(raw, offset, 2) | UInt64(raw[offset + 2]) << 16
        case 4: return UInt64(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        case 5: return load(raw, offset, 4) | UInt64(raw[offset + 4]) << 32
        case 6: return load(raw, offset, 4) | load(raw, offset + 4, 2) << 32
        case 7: return load(raw, offset, 4) | load(raw, offset + 4, 3) << 32
        case 8: return UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        default: preconditionFailure("unvalidated blocked width")
        }
    }
}
