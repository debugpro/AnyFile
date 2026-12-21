import Foundation
import Darwin
import CryptoKit
import SearchCore

struct MappedBaseRecord {
    let row: Int
    let parent: UInt32
    let metadata: EntryMetadata
    let observation: EntryObservation?
    let stableID: UInt64
}

/// Immutable canonical input. The adapter must account for its own local-node to
/// canonical-row translation; it must not hide a full-path dictionary here.
protocol StreamedMappedBaseSource {
    var count: Int { get }
    var token: SnapshotToken { get }
    var stableSession: UUID { get }
    var nextStableID: UInt64 { get }
    func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws
    /// Optional canonical-to-source row permutation of one borrowed scan block.
    var searchRowOrder: [UInt32]? { get }
    func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws
}

/// Compatibility sources can retain borrowed columns. Pure streaming sources
/// need only the scoped visitor, and cannot accidentally expose a whole arena.
protocol MappedBaseSource: StreamedMappedBaseSource {
    var searchColumns: [SnapshotColumnViews] { get }
}
extension StreamedMappedBaseSource {
    var searchRowOrder: [UInt32]? { nil }
}
extension MappedBaseSource {
    func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws {
        for column in searchColumns { try visit(column) }
    }
}

extension MappedBaseFormat {
    static func stage<S: StreamedMappedBaseSource>(source: S, directory: URL, encoding: RecordEncoding = .blocked,
                                         compress: Bool = false) throws -> StagedSegment {
        let mayCompress = compress && encoding == .blocked && FilesystemCompression.supports(directory) &&
            !CompressionControl.shared.isStopping
        // Defer F_FULLFSYNC on the temporary uncompressed staging file when we are
        // about to replace it with a UF_COMPRESSED copy; synchronize if compression
        // is skipped or rejected so durability before publication is unchanged.
        let file = try StagedSegment(directory: directory, sync: !mayCompress,
            rawWrite: { descriptor in try write(source: source, descriptor: descriptor, encoding: encoding) })
        if mayCompress {
            let compressed = file.byteCount >= 4 * 1024 * 1024 &&
                file.tryFilesystemCompression(digestRange: digestRange)
            if !compressed { try file.synchronize() }
        }
        return file
    }

    /// No complete payload allocation. A concrete tree lends its parent-row
    /// bitmap for sparse CSR counters; other sources keep dense counters. That
    /// scratch scope ends before the ID permutation is sorted.
    static func write<S: StreamedMappedBaseSource>(source: S, descriptor: Int32, encoding: RecordEncoding = .blocked) throws -> Int {
        let count = source.count, searchRows = source.searchRowOrder
        guard count >= 0, count < Int(UInt32.max), source.nextStableID > 0 else { throw invalidIndex("mapped source bounds") }
        var rows = 0, names = 0, keys = 0, columnCount = 0
        var permutationColumn: SnapshotColumnViews?
        try source.forEachSearchColumn { column in
            columnCount += 1
            if searchRows != nil {
                guard columnCount == 1 else { throw invalidIndex("mapped search permutation shape") }
                permutationColumn = column
            }
            guard column.originalOffsets.count == column.kinds.count + 1,
                  column.offsets.count == column.kinds.count + 1,
                  column.kinds.count <= count - rows else { throw invalidIndex("mapped source search rows") }
            let originalCount = Int(column.originalOffsets.last! - column.originalOffsets.first!)
            let keyCount = Int(column.offsets.last! - column.offsets.first!)
            guard originalCount <= Int(UInt32.max) - names, keyCount <= Int(UInt32.max) - keys else { throw invalidIndex("mapped source arena overflow") }
            rows += column.kinds.count; names += originalCount; keys += keyCount
        }
        guard rows == count else { throw invalidIndex("mapped source missing search rows") }
        if let searchRows {
            guard columnCount == 1, searchRows.count == count else { throw invalidIndex("mapped search permutation shape") }
            var seen = [UInt64](repeating: 0, count: (count + 63) / 64)
            for row in searchRows {
                guard row < count else { throw invalidIndex("mapped search permutation bounds") }
                let word = Int(row >> 6), bit = UInt64(1) << (row & 63)
                guard seen[word] & bit == 0 else { throw invalidIndex("mapped search permutation duplicate") }
                seen[word] |= bit
            }
        }
        var layout = try layout(rows: count, names: names, keys: max(1, keys), encoding: encoding)
        var byteCount = layout.last!.end
        guard ftruncate(descriptor, 0) == 0, ftruncate(descriptor, off_t(byteCount)) == 0 else { throw posixError("Size mapped staging segment") }
        // The variable-length record payload is last. Its final descriptor and
        // authenticated outer header are written only after successful streaming.
        let outputs = layout.filter { $0.kind != .blockedRecords }.map { MappedSectionOutput(descriptor: descriptor, section: $0) }
        func output(_ section: Section) -> MappedSectionOutput { outputs[Int(section.rawValue) - 1] }

        try output(.originalOffsets).integer(UInt32(0)); try output(.offsets).integer(UInt32(0))
        var originalStart: UInt32 = 0, keyStart: UInt32 = 0
        // Records arrive in a separate pass. Retain one Unicode bit per name,
        // not every materialized name arena, for the parent lookup bitset.
        var unicodeNames = [UInt8](repeating: 0, count: (count + 7) / 8)
        var writtenRows = 0
        if let searchRows {
            let column = permutationColumn!
            let originalsOut = output(.originalBytes), keysOut = output(.keys), kindsOut = output(.kinds)
            let originalOffsetsOut = output(.originalOffsets), offsetsOut = output(.offsets)
            try column.originalBytes.withUnsafeBufferPointer { originalBytes in
                try column.keys.withUnsafeBufferPointer { keyBytes in
                    try column.originalOffsets.withUnsafeBufferPointer { originalOffsets in
                        try column.offsets.withUnsafeBufferPointer { keyOffsets in
                            try column.kinds.withUnsafeBufferPointer { kinds in
                                for original in searchRows {
                                    let row = Int(original)
                                    let a = Int(originalOffsets[row]), b = Int(originalOffsets[row + 1])
                                    let c = Int(keyOffsets[row]), d = Int(keyOffsets[row + 1])
                                    guard a <= b, b <= originalBytes.count, c <= d, d <= keyBytes.count else {
                                        throw invalidIndex("mapped search arena range")
                                    }
                                    try originalsOut.append(UnsafeRawBufferPointer(
                                        start: originalBytes.baseAddress.map { $0.advanced(by: a) }, count: b - a))
                                    try keysOut.append(UnsafeRawBufferPointer(
                                        start: keyBytes.baseAddress.map { $0.advanced(by: c) }, count: d - c))
                                    try kindsOut.integer(kinds[row])
                                    originalStart += UInt32(b - a); keyStart += UInt32(d - c)
                                    try originalOffsetsOut.integer(originalStart)
                                    try offsetsOut.integer(keyStart)
                                    var byte = a
                                    while byte < b && originalBytes[byte] < 128 { byte += 1 }
                                    if byte != b { unicodeNames[writtenRows / 8] |= UInt8(1 << (writtenRows % 8)) }
                                    writtenRows += 1
                                }
                            }
                        }
                    }
                }
            }
        } else {
            try source.forEachSearchColumn { column in
                let a = Int(column.originalOffsets.first!), b = Int(column.originalOffsets.last!)
                let c = Int(column.offsets.first!), d = Int(column.offsets.last!)
                try column.originalBytes.slice(a..<b).withUnsafeBytes(output(.originalBytes).append)
                try column.keys.slice(c..<d).withUnsafeBytes(output(.keys).append)
                try column.kinds.withUnsafeBytes(output(.kinds).append)
                for row in 0..<column.kinds.count {
                    try output(.originalOffsets).integer(originalStart + (column.originalOffsets[row + 1] - UInt32(a)))
                    try output(.offsets).integer(keyStart + (column.offsets[row + 1] - UInt32(c)))
                    let lower = Int(column.originalOffsets[row]), upper = Int(column.originalOffsets[row + 1])
                    if column.originalBytes[lower..<upper].contains(where: { $0 >= 128 }) {
                        unicodeNames[writtenRows / 8] |= UInt8(1 << (writtenRows % 8))
                    }
                    writtenRows += 1
                }
                originalStart += UInt32(b - a); keyStart += UInt32(d - c)
            }
        }
        guard writtenRows == count else { throw invalidIndex("mapped source missing names") }
        if keys == 0 { try output(.keys).integer(UInt8(0)) }
        // Search pages may be materialized only during their scoped visit.
        // Reuse the staged kind bytes when encoding records rather than
        // retaining all of those page arenas until the record pass finishes.
        try output(.kinds).finish()

        var unicode = [UInt8](repeating: 0, count: (count + 8) / 8)
        var increasingIDs = true, previousID: UInt64 = 0
        var minimumID = UInt64.max, maximumID: UInt64 = 0
        // Scope the O(N) scratch so it cannot overlap the identity sort workspace.
        do {
            var cursors = try MappedChildCursors(rowCount: count,
                parentFlags: (source as? CanonicalTreeMappedSource)?.parentRowBitmap())
            let stagedKinds = count > 0 ? try MappedBaseScratchView(descriptor: descriptor,
                section: layout[Int(Section.kinds.rawValue) - 1]) : nil
            var expectedRow = 0
            var metadata = [UInt8](repeating: 0, count: 40), observation = [UInt8](repeating: 0, count: 24)
            func writeRecords(_ visit: (TreeEntry) throws -> Void) throws {
              try source.forEachRecord { record in
                guard record.row == expectedRow, expectedRow < count,
                      record.parent == .max || Int(record.parent) < expectedRow,
                      record.stableID > 0, record.stableID < source.nextStableID else { throw invalidIndex("mapped source record order or identity") }
                let parent = record.parent == .max ? 0 : Int(record.parent) + 1
                if record.stableID <= previousID { increasingIDs = false }
                previousID = record.stableID
                minimumID = Swift.min(minimumID, record.stableID)
                maximumID = Swift.max(maximumID, record.stableID)
                if unicodeNames[expectedRow / 8] & UInt8(1 << (expectedRow % 8)) != 0 {
                    unicode[parent / 8] |= UInt8(1 << (parent % 8))
                }
                try cursors.increment(parent: parent)
                try output(.parents).integer(record.parent)
                try output(.stableIDs).integer(record.stableID)
                if encoding == .flat {
                    metadata.withUnsafeMutableBytes { bytes in
                        MappedBaseIO.store(record.metadata.device, in: bytes, at: 0)
                        MappedBaseIO.store(record.metadata.inode, in: bytes, at: 8)
                        MappedBaseIO.store(record.metadata.size, in: bytes, at: 16)
                        MappedBaseIO.store(record.metadata.modificationSeconds, in: bytes, at: 24)
                        MappedBaseIO.store(record.metadata.modificationNanoseconds, in: bytes, at: 32)
                        MappedBaseIO.store(record.metadata.mode, in: bytes, at: 36)
                    }
                    try metadata.withUnsafeBytes(output(.metadata).append)
                    observation.withUnsafeMutableBytes { bytes in
                        bytes.initializeMemory(as: UInt8.self, repeating: 0)
                        if let observed = record.observation {
                            MappedBaseIO.store(observed.object.birthSeconds, in: bytes, at: 0)
                            MappedBaseIO.store(UInt32(truncatingIfNeeded: observed.object.birthNanoseconds), in: bytes, at: 8)
                            MappedBaseIO.store(observed.object.generation, in: bytes, at: 12)
                            MappedBaseIO.store(observed.links, in: bytes, at: 16)
                            bytes[18] = 1
                        }
                    }
                }
                if let observed = record.observation {
                    guard observed.object.device == record.metadata.device, observed.object.inode == record.metadata.inode,
                          observed.object.type == (record.metadata.mode & 0o170000),
                          observed.object.birthNanoseconds >= 0, observed.object.birthNanoseconds < 1_000_000_000 else {
                        throw invalidIndex("mapped source observation mismatch")
                    }
                }
                if encoding == .flat { try observation.withUnsafeBytes(output(.observations).append) }
                let kind: UInt8 = stagedKinds!.integer(at: expectedRow)
                var entry = TreeEntry(kind: kind, metadata: record.metadata)
                entry.observation = record.observation
                try visit(entry)
                expectedRow += 1
              }
            }
            if encoding == .blocked {
                let start = layout.last!.offset
                let encoded = try BlockedEntryRecords.encode(count: count, forEachEntry: writeRecords, emit: { offset, data in
                    try data.withUnsafeBytes { try MappedBaseIO.write(descriptor, at: start + offset, bytes: $0) }
                })
                layout = try Self.layout(rows: count, names: names, keys: max(1, keys), encoding: encoding, blockedBytes: encoded)
                byteCount = layout.last!.end
            } else { try writeRecords { _ in } }
            guard expectedRow == count else { throw invalidIndex("mapped source missing records") }
            unicodeNames.removeAll(keepingCapacity: false)
            try output(.parents).finish(); try output(.stableIDs).finish()
            try cursors.writeOffsets { try output(.childOffsets).integer($0) }
            if count > 0 {
                let parents = try MappedBaseScratchView(descriptor: descriptor, section: layout[Int(Section.parents.rawValue) - 1])
                var children = [UInt32](repeating: 0, count: count)
                for row in 0..<count {
                    let parentRow: UInt32 = parents.integer(at: row)
                    let parent = parentRow == .max ? 0 : Int(parentRow) + 1
                    let position = try cursors.take(parent: parent)
                    children[Int(position)] = UInt32(row)
                    try output(.positions).integer(position)
                }
                for child in children { try output(.children).integer(child) }
            }
        }
        try unicode.withUnsafeBytes(output(.unicodeParents).append)
        if increasingIDs {
            // Initial canonical IDs are already increasing. Their identity
            // permutation is known without an N-row allocation or a sort.
            for row in 0..<count { try output(.identityRows).integer(UInt32(row)) }
        } else if count > 0 {
            let ids = try MappedBaseScratchView(descriptor: descriptor, section: layout[Int(Section.stableIDs.rawValue) - 1])
            let permutation: [UInt32]
            if let inverse = try DenseIdentityRows.make(count: count, minimum: minimumID, maximum: maximumID,
                valueAt: { row -> UInt64 in ids.integer(at: row) }) {
                permutation = inverse
            } else {
                var sorted = (0..<count).map(UInt32.init)
                sorted.sort { lhs, rhs in
                    let a: UInt64 = ids.integer(at: Int(lhs)), b: UInt64 = ids.integer(at: Int(rhs))
                    return a == b ? lhs < rhs : a < b
                }
                permutation = sorted
            }
            var previous: UInt64 = 0
            for row in permutation {
                let value: UInt64 = ids.integer(at: Int(row))
                guard value > previous else { throw invalidIndex("duplicate mapped source identity") }
                previous = value; try output(.identityRows).integer(row)
            }
        }
        for output in outputs { try output.finish() }
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else { throw posixError("Finalize mapped staging length") }
        let header = try encodeHeader(token: source.token, session: source.stableSession,
            nextID: source.nextStableID, rows: count, layout: layout, encoding: encoding)
        try header.withUnsafeBytes { try MappedBaseIO.write(descriptor, at: 0, bytes: $0) }
        var hash = SHA256(), chunk = [UInt8](repeating: 0, count: 65_536)
        var offset = 0
        while offset < byteCount {
            let amount = min(chunk.count, byteCount - offset)
            try chunk.withUnsafeMutableBytes { bytes in
                let part = UnsafeMutableRawBufferPointer(rebasing: bytes[..<amount])
                try MappedBaseIO.read(descriptor, at: offset, into: part)
                hash.update(bufferPointer: UnsafeRawBufferPointer(part))
            }
            offset += amount
        }
        let digest = Array(hash.finalize())
        try digest.withUnsafeBytes { try MappedBaseIO.write(descriptor, at: digestRange.lowerBound, bytes: $0) }
        // StagedSegment's rawWrite initializer performs fsync + F_FULLFSYNC.
        return byteCount
    }
}

private final class MappedSectionOutput {
    let descriptor: Int32, section: MappedBaseFormat.Descriptor
    private static let capacity = 65_536
    private let buffer: UnsafeMutableRawPointer
    private var buffered = 0, count = 0
    init(descriptor: Int32, section: MappedBaseFormat.Descriptor) {
        self.descriptor = descriptor; self.section = section
        buffer = .allocate(byteCount: Self.capacity, alignment: 8)
    }
    deinit { buffer.deallocate() }
    func append(_ bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count <= section.bytes - count - buffered else { throw invalidIndex("mapped section overflow") }
        var offset = 0
        while offset < bytes.count {
            let amount = min(Self.capacity - buffered, bytes.count - offset)
            buffer.advanced(by: buffered).copyMemory(from: bytes.baseAddress!.advanced(by: offset), byteCount: amount)
            buffered += amount; offset += amount
            if buffered == Self.capacity { try flush() }
        }
    }
    func integer<T: FixedWidthInteger>(_ value: T) throws {
        let size = MemoryLayout<T>.size
        guard size <= section.bytes - count - buffered else { throw invalidIndex("mapped section overflow") }
        if size > Self.capacity - buffered { try flush() }
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes in
            buffer.advanced(by: buffered).copyMemory(from: bytes.baseAddress!, byteCount: size)
        }
        buffered += size
        if buffered == Self.capacity { try flush() }
    }
    private func flush() throws {
        guard buffered > 0 else { return }
        try MappedBaseIO.write(descriptor, at: section.offset + count,
            bytes: UnsafeRawBufferPointer(start: buffer, count: buffered))
        count += buffered; buffered = 0
    }
    func finish() throws {
        try flush()
        guard count == section.bytes else { throw invalidIndex("mapped section underflow") }
    }
}

/// Read only the already-written integer section; no complete staging-file copy.
private final class MappedBaseScratchView {
    private let memory: UnsafeMutableRawPointer, length: Int, prefix: Int, count: Int, width: Int
    init(descriptor: Int32, section: MappedBaseFormat.Descriptor) throws {
        let page = Int(getpagesize()), lower = section.offset / page * page
        prefix = section.offset - lower; length = prefix + section.bytes
        count = section.count; width = section.kind.width
        guard length > 0, let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, off_t(lower)), mapped != MAP_FAILED else {
            throw posixError("Map staging integer column")
        }
        memory = mapped
    }
    func integer<T: FixedWidthInteger>(at row: Int) -> T {
        precondition(row >= 0 && row < count && MemoryLayout<T>.size == width)
        return T(littleEndian: memory.loadUnaligned(fromByteOffset: prefix + row * width, as: T.self))
    }
    deinit { munmap(memory, length) }
}

enum MappedBaseIO {
    static func store<T: FixedWidthInteger>(_ value: T, in bytes: UnsafeMutableRawBufferPointer, at offset: Int) {
        bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self)
    }
    static func write(_ descriptor: Int32, at offset: Int, bytes: UnsafeRawBufferPointer) throws {
        var done = 0
        while done < bytes.count {
            let amount = pwrite(descriptor, bytes.baseAddress! + done, bytes.count - done, off_t(offset + done))
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw posixError("Write mapped base section") }
            done += amount
        }
    }
    static func read(_ descriptor: Int32, at offset: Int, into bytes: UnsafeMutableRawBufferPointer) throws {
        var done = 0
        while done < bytes.count {
            let amount = pread(descriptor, bytes.baseAddress! + done, bytes.count - done, off_t(offset + done))
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw invalidIndex("short read hashing mapped base") }
            done += amount
        }
    }
}
