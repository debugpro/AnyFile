import Foundation
import Darwin

/// Versioned disk fields use explicit little-endian integers, never Swift object layout.
public struct BinaryWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func integer<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    public mutating func bytes(_ bytes: Data) {
        integer(UInt64(bytes.count)); data.append(bytes)
    }
    public mutating func u32s(_ values: [UInt32]) {
        integer(UInt64(values.count))
        // Supported macOS architectures are little-endian.
        values.withUnsafeBytes { data.append(contentsOf: $0) }
    }
}

public struct BinaryReader {
    private let data: ImmutableColumn<UInt8>
    public private(set) var position = 0
    public var remaining: Int { data.count - position }
    public init(_ data: Data) { self.data = ImmutableColumn(Array(data)) }
    public init(_ data: ImmutableColumn<UInt8>) { self.data = data }
    public mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw SearchError.invalidRequest("Truncated index integer") }
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: T.self) }
        position += size
        return T(littleEndian: value)
    }
    public mutating func bytes() throws -> Data { try byteColumn().copiedData() }
    public mutating func byteColumn() throws -> ImmutableColumn<UInt8> {
        let count = try integer(UInt64.self)
        guard count <= UInt64(remaining) else { throw SearchError.invalidRequest("Invalid index section length") }
        return try takeBytes(Int(count))
    }
    public mutating func takeBytes(_ count: Int) throws -> ImmutableColumn<UInt8> {
        guard count >= 0, count <= remaining else { throw SearchError.invalidRequest("Invalid index byte range") }
        let end = position + count
        defer { position = end }
        return data.slice(position..<end)
    }
    public mutating func u32s() throws -> [UInt32] {
        let count = try integer(UInt64.self)
        guard count <= UInt64(remaining / 4) else { throw SearchError.invalidRequest("Invalid index column length") }
        var values = [UInt32](repeating: 0, count: Int(count))
        let length = Int(count) * 4
        values.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { source in
                if length > 0 { output.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[position..<(position + length)])) }
            }
        }
        position += length
        return values
    }
}

extension IndexSnapshot {
    public func archiveColumns() -> Data {
        if fragments != nil { return materializedColumnsSnapshot().archiveColumns() }
        var out = BinaryWriter()
        out.integer(UInt32(1))
        // Slice offsets are absolute into shared arenas; disk columns are rebased.
        let originalBase = originalOffsets.first!, keyBase = offsets.first!
        out.bytes(originalBytes.slice(Int(originalBase)..<Int(originalOffsets.last!)).copiedData())
        out.u32s(originalOffsets.map { $0 - originalBase })
        let keyBytes = keys.slice(Int(keyBase)..<Int(offsets.last!)).copiedData()
        out.bytes(keyBytes.isEmpty ? Data([0]) : keyBytes)
        out.u32s(offsets.map { $0 - keyBase }); out.bytes(kinds.copiedData())
        return out.data
    }

    /// Validates all ranges before any buffer can reach the C search kernel.
    public static func restoreColumns(_ data: Data, token: SnapshotToken) throws -> IndexSnapshot {
        try restoreColumns(ImmutableColumn(Array(data)), token: token)
    }
    public static func restoreColumns(_ data: ImmutableColumn<UInt8>, token: SnapshotToken) throws -> IndexSnapshot {
        var input = BinaryReader(data)
        guard try input.integer(UInt32.self) == 1 else { throw SearchError.invalidRequest("Unsupported snapshot column version") }
        // Legacy sections can start at an unaligned byte. Keep their aligned
        // owned reader while newer envelopes pass mapped typed views directly.
        let originals = try input.byteColumn(), originalOffsets = try ImmutableColumn(input.u32s())
        let keys = try input.byteColumn()
        let offsets = try ImmutableColumn(input.u32s()), kinds = try input.byteColumn()
        guard input.remaining == 0 else { throw SearchError.invalidRequest("Trailing snapshot column data") }
        return try validatedColumns(originalBytes: originals, originalOffsets: originalOffsets,
                                    keys: keys, offsets: offsets, kinds: kinds, token: token)
    }
}
