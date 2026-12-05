/// Numeric sort projections decode only fields needed by their key. They never
/// manufacture partial EntryMetadata or retain an expanded per-record cache.
protocol RecordSortKey: Comparable {
    init(metadata: EntryMetadata)
    static func readingBlocked(_ field: (Int) -> UInt64) -> Self
}

struct SizeSortKey: RecordSortKey {
    let value: UInt64
    init(metadata: EntryMetadata) { value = metadata.isDirectory ? 0 : metadata.size }
    private init(_ value: UInt64) { self.value = value }
    static func readingBlocked(_ field: (Int) -> UInt64) -> Self {
        Self(field(5) & 0o170000 == 0o040000 ? 0 : field(2))
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

struct ModificationKey: RecordSortKey {
    let seconds: Int64
    let nanoseconds: UInt32
    init(seconds: Int64, nanoseconds: UInt32) { self.seconds = seconds; self.nanoseconds = nanoseconds }
    init(metadata: EntryMetadata) {
        seconds = metadata.modificationSeconds; nanoseconds = metadata.modificationNanoseconds
    }
    static func readingBlocked(_ field: (Int) -> UInt64) -> Self {
        Self(seconds: Int64(bitPattern: field(3) ^ (UInt64(1) << 63)), nanoseconds: UInt32(field(4)))
    }
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.seconds == rhs.seconds ? lhs.nanoseconds < rhs.nanoseconds : lhs.seconds < rhs.seconds
    }
}
