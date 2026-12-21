import Foundation
import Darwin

/// Owns a read-only mapping of an immutable segment inode. Unlinking a retired
/// segment is safe: the mapping remains valid until its last view is released.
public final class ReadOnlyMapping: @unchecked Sendable {
    fileprivate let address: UnsafeMutableRawPointer
    private let descriptor: Int32
    private let fileOffset: Int
    public let count: Int
    public init(url: URL, expectedBytes: Int) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var retained = false
        defer { if !retained { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard expectedBytes > 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == expectedBytes else {
            throw SearchError.invalidRequest("Invalid immutable segment size or type")
        }
        guard let memory = mmap(nil, expectedBytes, PROT_READ, MAP_PRIVATE, fd, 0), memory != MAP_FAILED else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        address = memory; count = expectedBytes; descriptor = fd; fileOffset = 0; retained = true
    }
    private init(descriptor: Int32, offset: Int, count: Int) throws {
        let fd = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let memory = mmap(nil, count, PROT_READ, MAP_PRIVATE, fd, off_t(offset)), memory != MAP_FAILED else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO); close(fd); throw error
        }
        address = memory; self.count = count; self.descriptor = fd; fileOffset = offset
    }
    fileprivate func section(_ range: Range<Int>) throws -> ImmutableColumn<UInt8> {
        precondition(!range.isEmpty && range.lowerBound >= 0 && range.upperBound <= count)
        let absolute = fileOffset + range.lowerBound, alignment = Int(getpagesize())
        let offset = absolute / alignment * alignment, prefix = absolute - offset
        let clipped = try ReadOnlyMapping(descriptor: descriptor, offset: offset, count: prefix + range.count)
        return clipped.bytes.slice(prefix..<prefix + range.count)
    }
    deinit { munmap(address, count); close(descriptor) }
    public func adviseRandom() {
        _ = madvise(address, count, MADV_RANDOM)
    }
    public var bytes: ImmutableColumn<UInt8> { ImmutableColumn(mapping: self) }
}

/// Zero-based immutable slices. Typed mapped columns require aligned little-endian
/// storage; the unaligned legacy format continues to use owned integer arrays.
/// Unsafe borrows cannot escape. `lower` is always measured in elements.
public struct ImmutableColumn<Element: FixedWidthInteger & Sendable>: RandomAccessCollection, @unchecked Sendable {
    public typealias Index = Int
    private let owned: [Element]?
    private let mapping: ReadOnlyMapping?
    private let lower: Int
    public let count: Int
    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public var isMapped: Bool { mapping != nil }
    /// Hint the VM pager against sequential read-ahead on random-access columns
    /// (especially helpful on UF_COMPRESSED segments where fault-around pulls extra 64 KiB chunks).
    public func adviseRandom() { mapping?.adviseRandom() }
    /// A short slice can still own a much larger backing array. Retention
    /// budgets charge the backing storage, not only the visible element range.
    var ownedStorageBytes: Int { (owned?.capacity ?? 0) * MemoryLayout<Element>.stride }
    public init(_ values: [Element]) { owned = values; mapping = nil; lower = 0; count = values.count }
    private init(owned: [Element]?, mapping: ReadOnlyMapping?, lower: Int, count: Int) {
        self.owned = owned; self.mapping = mapping; self.lower = lower; self.count = count
    }
    @inline(__always) public subscript(_ row: Int) -> Element {
        precondition(row >= 0 && row < count)
        if let owned { return owned[lower + row] }
        return withExtendedLifetime(mapping) {
            mapping!.address.load(fromByteOffset: (lower + row) * MemoryLayout<Element>.stride, as: Element.self)
        }
    }
    public func slice(_ range: Range<Int>) -> Self {
        precondition(range.lowerBound >= 0 && range.upperBound <= count)
        return Self(owned: owned, mapping: mapping, lower: lower + range.lowerBound, count: range.count)
    }
    /// Constant-space proof of the exact same immutable element range. Separate
    /// mappings of the same inode deliberately do not count as shared storage.
    public func sharesStorage(with other: Self) -> Bool {
        guard count == other.count else { return false }
        if count == 0 { return true }
        if let mapping, let right = other.mapping { return mapping === right && lower == other.lower }
        guard owned != nil, other.owned != nil else { return false }
        return withUnsafeBufferPointer { left in
            other.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }
    @inline(__always) public func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<Element>) throws -> R) rethrows -> R {
        if let owned {
            return try owned.withUnsafeBufferPointer { buffer in
                try body(UnsafeBufferPointer(rebasing: buffer[lower..<lower + count]))
            }
        }
        return try withExtendedLifetime(mapping) {
            try body(UnsafeBufferPointer(start: mapping!.address.advanced(by: lower * MemoryLayout<Element>.stride)
                .assumingMemoryBound(to: Element.self), count: count))
        }
    }

    /// The public entry points are restricted to the integer widths used by the
    /// mapped format. Byte slices retain the same inode and mapping, including a
    /// previously clipped mapping's page prefix; no bytes are copied or rebound.
    private static func alignedLittleEndianColumn(_ bytes: ImmutableColumn<UInt8>) throws -> Self {
        let width = MemoryLayout<Element>.stride
        guard bytes.count % width == 0 else {
            throw SearchError.invalidRequest("Truncated little-endian integer column")
        }
        let count = bytes.count / width
        // An empty view needs no address and must not pin an otherwise unused file.
        guard count > 0 else { return Self([]) }
        if let mapping = bytes.mapping {
            guard Element(littleEndian: 1) == 1 else {
                throw SearchError.invalidRequest("Mapped integer columns require a little-endian host")
            }
            guard bytes.lower % width == 0,
                  Int(bitPattern: mapping.address.advanced(by: bytes.lower)) % MemoryLayout<Element>.alignment == 0 else {
                throw SearchError.invalidRequest("Unaligned mapped integer column")
            }
            return Self(owned: nil, mapping: mapping, lower: bytes.lower / width, count: count)
        }
        // Owned byte arrays do not promise integer alignment. Copy only this
        // selected column into aligned storage; never reinterpret their pointer.
        var values = [Element](repeating: 0, count: count)
        values.withUnsafeMutableBytes { output in
            bytes.withUnsafeBytes { output.copyMemory(from: $0) }
        }
        for row in values.indices { values[row] = Element(littleEndian: values[row]) }
        return Self(values)
    }
}

extension ImmutableColumn where Element == UInt32 {
    /// Maps an aligned little-endian byte view without copying. Misaligned mapped
    /// input or partial integers throw; owned input is copied into aligned storage.
    public init(alignedLittleEndian bytes: ImmutableColumn<UInt8>) throws {
        self = try Self.alignedLittleEndianColumn(bytes)
    }
}

extension ImmutableColumn where Element == UInt64 {
    /// Maps an aligned little-endian byte view without copying. Misaligned mapped
    /// input or partial integers throw; owned input is copied into aligned storage.
    public init(alignedLittleEndian bytes: ImmutableColumn<UInt8>) throws {
        self = try Self.alignedLittleEndianColumn(bytes)
    }
}

extension ImmutableColumn where Element == UInt8 {
    fileprivate init(mapping: ReadOnlyMapping) {
        self.init(owned: nil, mapping: mapping, lower: 0, count: mapping.count)
    }
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try withUnsafeBufferPointer { try body(UnsafeRawBufferPointer($0)) }
    }
    public func copiedData() -> Data { withUnsafeBufferPointer { Data(buffer: $0) } }
    /// Keep a new mapping of only this section, on the same already-open inode.
    /// This lets validation/replay discard the full-file mapping and its metadata
    /// pages while search retains only the name-column portion of the file.
    public func retainingMappedRange() throws -> Self {
        guard let mapping, count > 0 else { return self }
        return try mapping.section(lower..<lower + count)
    }
}
