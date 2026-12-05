import SearchCore

/// Explicit little-endian metadata, shared by the legacy and mapped base formats.
/// Optional cold observation bytes keep sorting independent of birth/link data.
final class MappedEntryRecords {
    private let blocked: BlockedEntryRecords?
    var isMapped: Bool { blocked?.bytes.isMapped ?? metadataBytes.isMapped }
    /// Empty for the blocked format; callers use metadata(at:) or withMetadata.
    let metadataBytes: ImmutableColumn<UInt8>
    let kinds: ImmutableColumn<UInt8>
    let observationBytes: ImmutableColumn<UInt8>?
    var count: Int { kinds.count }
    init(metadata: ImmutableColumn<UInt8>, kinds: ImmutableColumn<UInt8>) {
        precondition(metadata.count == kinds.count * 40)
        blocked = nil
        metadataBytes = metadata; self.kinds = kinds; observationBytes = nil
    }
    init(metadata: ImmutableColumn<UInt8>, kinds: ImmutableColumn<UInt8>,
         observations: ImmutableColumn<UInt8>) throws {
        guard metadata.count % 40 == 0, metadata.count / 40 == kinds.count,
              observations.count % 24 == 0, observations.count / 24 == kinds.count else {
            throw invalidIndex("mapped record column lengths")
        }
        try observations.withUnsafeBytes { bytes in
            for row in 0..<kinds.count {
                let offset = row * 24, present = bytes[offset + 18]
                guard present <= 1, (19..<24).allSatisfy({ bytes[offset + $0] == 0 }) else {
                    throw invalidIndex("mapped observation flags or reserved bytes")
                }
                if present == 0 {
                    guard (0..<18).allSatisfy({ bytes[offset + $0] == 0 }) else {
                        throw invalidIndex("noncanonical absent mapped observation")
                    }
                } else {
                    let nanos = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                    guard nanos < 1_000_000_000 else { throw invalidIndex("mapped observation nanoseconds") }
                }
            }
        }
        blocked = nil
        metadataBytes = metadata; self.kinds = kinds; observationBytes = observations
    }
    init(blocked: BlockedEntryRecords) {
        self.blocked = blocked; metadataBytes = ImmutableColumn([])
        kinds = blocked.kinds; observationBytes = nil
    }
    func metadata(at row: Int) -> EntryMetadata {
        if let blocked { return blocked.metadata(at: row) }
        return Self.metadata(in: metadataBytes, at: row)
    }
    func withMetadata<T>(_ body: (_ at: (Int) -> EntryMetadata) throws -> T) rethrows -> T {
        if let blocked { return try blocked.withMetadata(body) }
        return try metadataBytes.withUnsafeBytes { bytes in try body { Self.metadata(in: bytes, at: $0) } }
    }
    func withSortKeys<Key: RecordSortKey, T>(_ type: Key.Type,
        _ body: (_ at: (Int) -> Key) throws -> T) rethrows -> T {
        if let blocked { return try blocked.withSortKeys(type, body) }
        return try metadataBytes.withUnsafeBytes { bytes in
            try body { Key(metadata: Self.metadata(in: bytes, at: $0)) }
        }
    }
    func sortKey<Key: RecordSortKey>(at row: Int, as type: Key.Type) -> Key {
        withSortKeys(type) { $0(row) }
    }
    func entry(at row: Int) -> TreeEntry {
        if let blocked { return blocked.entry(at: row) }
        var result = TreeEntry(kind: kinds[row], metadata: Self.metadata(in: metadataBytes, at: row))
        if let observationBytes {
            result.observation = observationBytes.withUnsafeBytes { bytes in
                let offset = row * 24
                guard bytes[offset + 18] == 1 else { return nil }
                func value<T: FixedWidthInteger>(_ field: Int, _ type: T.Type) -> T {
                    T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + field, as: T.self))
                }
                return EntryObservation(object: ObjectObservation(device: result.metadata.device,
                    inode: result.metadata.inode, birthSeconds: value(0, Int64.self),
                    birthNanoseconds: Int64(value(8, UInt32.self)), generation: value(12, UInt32.self),
                    type: result.metadata.mode & 0o170000), links: value(16, UInt16.self))
            }
        }
        return result
    }
    static func metadata(in column: ImmutableColumn<UInt8>, at row: Int) -> EntryMetadata {
        precondition(row >= 0 && row < column.count / 40)
        return column.withUnsafeBytes { metadata(in: $0, at: row) }
    }
    @inline(__always) static func metadata(in bytes: UnsafeRawBufferPointer, at row: Int) -> EntryMetadata {
        precondition(row >= 0 && row < bytes.count / 40)
        let start = row * 40
        func value<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
            T(littleEndian: bytes.loadUnaligned(fromByteOffset: start + offset, as: T.self))
        }
        return EntryMetadata(device: value(0, UInt64.self), inode: value(8, UInt64.self), size: value(16, UInt64.self),
            modificationSeconds: value(24, Int64.self), modificationNanoseconds: value(32, UInt32.self), mode: value(36, UInt32.self))
    }
}

/// Birth/link observations are absent from legacy base segments. Keep only the
/// additional 24 bytes, separately COW; device/inode/type come from mapped metadata.
struct RecordObservation {
    var seconds: Int64 = 0
    var nanos: UInt32 = 0
    var generation: UInt32 = 0
    var links: UInt16 = 0
    var present = false
    init(_ observation: EntryObservation? = nil) {
        if let observation {
            seconds = observation.object.birthSeconds; nanos = UInt32(observation.object.birthNanoseconds)
            generation = observation.object.generation; links = observation.links; present = true
        }
    }
    func applying(to entry: TreeEntry) -> TreeEntry {
        var value = entry
        value.observation = present ? EntryObservation(object: ObjectObservation(device: entry.metadata.device,
            inode: entry.metadata.inode, birthSeconds: seconds, birthNanoseconds: Int64(nanos),
            generation: generation, type: entry.metadata.mode & 0o170000), links: links) : nil
        return value
    }
}
