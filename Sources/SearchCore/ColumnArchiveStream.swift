import Foundation

/// The existing version-1 column format, emitted without joining the arenas.
/// Borrowed buffers are valid only for the synchronous write callback.
public struct ColumnArchiveStream {
    private let segments: [IndexSnapshot]
    public let count: Int
    public let byteCount: Int
    private let originals: Int
    private let keys: Int
    public init(segments: [IndexSnapshot]) throws {
        var rows: UInt64 = 0, originalBytes: UInt64 = 0, keyBytes: UInt64 = 0
        for snapshot in segments {
            let segment = snapshot.columns
            rows += UInt64(segment.kinds.count)
            originalBytes += UInt64(segment.originalOffsets.last! - segment.originalOffsets.first!)
            keyBytes += UInt64(segment.offsets.last! - segment.offsets.first!)
            guard rows < UInt32.max, originalBytes <= UInt32.max, keyBytes <= UInt32.max else {
                throw SearchError.invalidRequest("Segment column capacity exceeded")
            }
        }
        self.segments = segments; count = Int(rows); originals = Int(originalBytes); keys = Int(keyBytes)
        byteCount = 52 + count * 9 + originals + max(1, keys)
    }
    public func write(to write: (UnsafeRawBufferPointer) throws -> Void) throws {
        func integer<T: FixedWidthInteger>(_ value: T) throws {
            var little = value.littleEndian
            try withUnsafeBytes(of: &little, write)
        }
        func offsets(key: Bool) throws {
            try integer(UInt64(count + 1))
            var chunk: [UInt32] = []; chunk.reserveCapacity(4096)
            var base: UInt32 = 0
            for snapshot in segments {
                let segment = snapshot.columns
                let values = key ? segment.offsets : segment.originalOffsets
                let first = values.first!
                for value in values.dropLast() {
                    chunk.append(base + (value - first))
                    if chunk.count == 4096 {
                        try chunk.withUnsafeBytes(write); chunk.removeAll(keepingCapacity: true)
                    }
                }
                base += values.last! - first
            }
            chunk.append(base)
            try chunk.withUnsafeBytes(write)
        }
        try integer(UInt32(1))
        try integer(UInt64(originals))
        for snapshot in segments {
            let segment = snapshot.columns
            try segment.originalBytes.slice(Int(segment.originalOffsets.first!)..<Int(segment.originalOffsets.last!)).withUnsafeBytes(write)
        }
        try offsets(key: false)
        try integer(UInt64(max(1, keys)))
        if keys == 0 { try integer(UInt8(0)) }
        else {
            for snapshot in segments {
                let segment = snapshot.columns
                try segment.keys.slice(Int(segment.offsets.first!)..<Int(segment.offsets.last!)).withUnsafeBytes(write)
            }
        }
        try offsets(key: true)
        try integer(UInt64(count))
        for segment in segments { try segment.kindColumn.withUnsafeBytes(write) }
    }
}
