import Foundation
import AnyFileProtocol
import Darwin

/// Read-only views for column-oriented storage. Row slices keep absolute offsets
/// into their shared byte arenas: write first..<last bytes and subtract first
/// from each offset when emitting a standalone column. No column is copied.
public struct SnapshotColumnViews: Sendable {
    public let originalBytes: ImmutableColumn<UInt8>
    public let originalOffsets: ImmutableColumn<UInt32>
    public let keys: ImmutableColumn<UInt8>
    public let offsets: ImmutableColumn<UInt32>
    public let kinds: ImmutableColumn<UInt8>
}

/// Immutable columns; all unsafe borrows are scoped to the owning snapshot.
public final class IndexSnapshot: @unchecked Sendable {
    public let token: SnapshotToken
    let fragments: SnapshotFragments?
    public var count: Int { kinds.count }
    let originalBytes: ImmutableColumn<UInt8>
    let originalOffsets: ImmutableColumn<UInt32>
    let keys: ImmutableColumn<UInt8>
    let offsets: ImmutableColumn<UInt32>
    let kinds: ImmutableColumn<UInt8>
    public var columnBytes: Int {
        if let fragments {
            return (0..<count).reduce(count * 9 + 8) { total, row in
                let value = fragments.resolve(row)
                return total + value.source.nameByteCount(at: value.row) + value.source.keyByteCount(at: value.row)
            }
        }
        return Int(originalOffsets.last! - originalOffsets.first!) + Int(offsets.last! - offsets.first!) + 4 * (originalOffsets.count + offsets.count) + kinds.count
    }
    init(token: SnapshotToken, originalBytes: [UInt8], originalOffsets: [UInt32],
                     keys: [UInt8], offsets: [UInt32], kinds: [UInt8]) {
        self.token = token; fragments = nil; self.originalBytes = ImmutableColumn(originalBytes); self.originalOffsets = ImmutableColumn(originalOffsets)
        self.keys = ImmutableColumn(keys); self.offsets = ImmutableColumn(offsets); self.kinds = ImmutableColumn(kinds)
    }
    init(token: SnapshotToken, originalBytes: ImmutableColumn<UInt8>, originalOffsets: ImmutableColumn<UInt32>,
         keys: ImmutableColumn<UInt8>, offsets: ImmutableColumn<UInt32>, kinds: ImmutableColumn<UInt8>) {
        self.token = token; fragments = nil; self.originalBytes = originalBytes; self.originalOffsets = originalOffsets
        self.keys = keys; self.offsets = offsets; self.kinds = kinds
    }
    init(token: SnapshotToken, fragments: SnapshotFragments, kinds: [UInt8]) {
        self.token = token; self.fragments = fragments; self.kinds = ImmutableColumn(kinds)
        originalBytes = ImmutableColumn([]); originalOffsets = ImmutableColumn([0])
        keys = ImmutableColumn([0]); offsets = ImmutableColumn([0])
    }
    /// Explicit compatibility/export view. Composite pages are bounded at
    /// construction; streaming writers must request one page at a time.
    public var columns: SnapshotColumnViews {
        if fragments != nil { return materializedColumnsSnapshot().columns }
        return SnapshotColumnViews(originalBytes: originalBytes, originalOffsets: originalOffsets,
                            keys: keys, offsets: offsets, kinds: kinds)
    }
    /// Construct a complete, rebased snapshot from immutable columns. All offset
    /// and NUL checks run before an address can reach the C search kernel. Mapped
    /// integers already enforce alignment at their construction boundary. Empty
    /// keys receive a one-byte sentinel; every other input column stays shared.
    public static func validatedColumns(originalBytes: ImmutableColumn<UInt8>,
                                        originalOffsets: ImmutableColumn<UInt32>,
                                        keys inputKeys: ImmutableColumn<UInt8>, offsets: ImmutableColumn<UInt32>,
                                        kinds: ImmutableColumn<UInt8>, token: SnapshotToken) throws -> IndexSnapshot {
        var keys = inputKeys
        guard kinds.count < Int(UInt32.max),
              originalOffsets.count == kinds.count + 1, offsets.count == kinds.count + 1,
              originalOffsets.first == 0, offsets.first == 0,
              UInt64(originalBytes.count) == UInt64(originalOffsets.last!),
              UInt64(offsets.last!) <= UInt64(keys.count),
              keys.count == Int(offsets.last!) || (offsets.last == 0 && keys.elementsEqual([0])) else {
            throw SearchError.invalidRequest("Invalid snapshot column shape")
        }
        for row in 0..<kinds.count {
            guard originalOffsets[row] <= originalOffsets[row + 1], offsets[row] <= offsets[row + 1] else {
                throw SearchError.invalidRequest("Invalid snapshot offsets")
            }
        }
        // Monotonicity and the last offsets now bound every intermediate access.
        let originalNUL = originalBytes.withUnsafeBufferPointer {
            !$0.isEmpty && memchr($0.baseAddress!, 0, $0.count) != nil
        }
        let keyNUL = keys.withUnsafeBufferPointer {
            offsets.last! > 0 && memchr($0.baseAddress!, 0, Int(offsets.last!)) != nil
        }
        guard !originalNUL, !keyNUL else { throw SearchError.invalidRequest("NUL in snapshot names") }
        if keys.isEmpty { keys = ImmutableColumn([0]) }
        return IndexSnapshot(token: token, originalBytes: originalBytes, originalOffsets: originalOffsets,
                             keys: keys, offsets: offsets, kinds: kinds)
    }
    public var hasMappedNames: Bool { fragments.map { $0.sources.allSatisfy(\.hasMappedNames) } ?? (originalBytes.isMapped && keys.isMapped) }
    /// Contiguous validated rows share their byte arenas and offset arrays. Offset
    /// values remain absolute into the retained arenas, including in the C kernel.
    public func slicing(rows: Range<Int>, token: SnapshotToken = SnapshotToken()) throws -> IndexSnapshot {
        guard rows.lowerBound >= 0, rows.upperBound <= count else { throw SearchError.invalidRequest("Snapshot slice outside bounds") }
        if let fragments {
            return try IndexSnapshot.composing(sources: fragments.sources, addresses: Array(fragments.addresses[rows]),
                kinds: Array(kinds[rows]), token: token)
        }
        return IndexSnapshot(token: token, originalBytes: originalBytes, originalOffsets: originalOffsets.slice(rows.lowerBound..<rows.upperBound + 1),
            keys: keys, offsets: offsets.slice(rows.lowerBound..<rows.upperBound + 1), kinds: kinds.slice(rows))
    }
    /// Names and normalized keys are exactly this base range, not merely the same
    /// row count. Kind-only edits may use another kind column without changing it.
    public func sharesNameSlice(of base: IndexSnapshot, rows: Range<Int>) -> Bool {
        guard fragments == nil, base.fragments == nil,
              rows.lowerBound >= 0, rows.upperBound <= base.count, rows.count == count else { return false }
        return originalBytes.sharesStorage(with: base.originalBytes) && keys.sharesStorage(with: base.keys) &&
            originalOffsets.sharesStorage(with: base.originalOffsets.slice(rows.lowerBound..<rows.upperBound + 1)) &&
            offsets.sharesStorage(with: base.offsets.slice(rows.lowerBound..<rows.upperBound + 1))
    }
    public func name(at row: Int) -> String {
        if let fragments { let value = fragments.resolve(row); return value.source.name(at: value.row) }
        precondition((0..<count).contains(row))
        return originalBytes.withUnsafeBufferPointer { String(decoding: $0[Int(originalOffsets[originalOffsets.startIndex + row])..<Int(originalOffsets[originalOffsets.startIndex + row+1])], as: UTF8.self) }
    }
    public func key(at row: Int) -> String {
        if let fragments { let value = fragments.resolve(row); return value.source.key(at: value.row) }
        precondition((0..<count).contains(row))
        return keys.withUnsafeBufferPointer { String(decoding: $0[Int(offsets[offsets.startIndex + row])..<Int(offsets[offsets.startIndex + row+1])], as: UTF8.self) }
    }
    public func kind(at row: Int) -> UInt8 { kinds[row] }
    public func nameByteCount(at row: Int) -> Int {
        if let fragments { let value = fragments.resolve(row); return value.source.nameByteCount(at: value.row) }
        return Int(originalOffsets[originalOffsets.startIndex + row + 1] - originalOffsets[originalOffsets.startIndex + row])
    }
    public func withOriginalNameBytes<R>(at row: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if let fragments { let value = fragments.resolve(row); return try value.source.withOriginalNameBytes(at: value.row, body) }
        let start = Int(originalOffsets[originalOffsets.startIndex + row])
        return try originalBytes.withUnsafeBufferPointer {
            try body(UnsafeBufferPointer(rebasing: $0[start..<start + nameByteCount(at: row)]))
        }
    }
    /// Immutable view used by mapped file records without retaining name offsets.
    public var kindColumn: ImmutableColumn<UInt8> { kinds }

    /// Exact bytes, not Swift's canonical-equivalent String equality.
    public func hasName(_ name: String, at row: Int) -> Bool {
        var name = name
        return name.withUTF8 { hasName(utf8: $0, at: row) }
    }

    /// The caller's buffer is borrowed only during this exact-byte comparison.
    public func hasName(utf8 bytes: UnsafeBufferPointer<UInt8>, at row: Int) -> Bool {
        guard (0..<count).contains(row) else { return false }
        if let fragments { let value = fragments.resolve(row); return value.source.hasName(utf8: bytes, at: value.row) }
        guard (0..<count).contains(row) else { return false }
        let start = Int(originalOffsets[originalOffsets.startIndex + row]), length = Int(originalOffsets[originalOffsets.startIndex + row + 1]) - start
        guard length == bytes.count else { return false }
        return length == 0 || originalBytes.withUnsafeBufferPointer {
            memcmp($0.baseAddress! + start, bytes.baseAddress!, length) == 0
        }
    }
    /// Lexicographic original UTF-8 bytes, without decoding a temporary String.
    /// This is disk/path order, distinct from normalized natural name sorting.
    public func compareOriginalName(at row: Int, utf8 bytes: UnsafeBufferPointer<UInt8>) -> Int {
        if let fragments { let value = fragments.resolve(row); return value.source.compareOriginalName(at: value.row, utf8: bytes) }
        precondition((0..<count).contains(row))
        let start = Int(originalOffsets[originalOffsets.startIndex + row])
        let length = Int(originalOffsets[originalOffsets.startIndex + row + 1]) - start
        let common = min(length, bytes.count)
        if common > 0 {
            let order = originalBytes.withUnsafeBufferPointer { memcmp($0.baseAddress! + start, bytes.baseAddress!, common) }
            if order != 0 { return Int(order) }
        }
        return length == bytes.count ? 0 : length < bytes.count ? -1 : 1
    }

    /// Copies existing columns in the requested order without decoding or normalizing names.
    /// Useful for canonical disk order and bounded memory pages after a single scan.
    public func selecting<S: Sequence>(rows: S, token: SnapshotToken = SnapshotToken()) throws -> IndexSnapshot where S.Element == Int {
        if fragments != nil {
            var builder = SnapshotBuilder()
            for row in rows { try builder.append(copying: self, row: row) }
            return builder.finish(token: token)
        }
        var originals: [UInt8] = [], originalStarts: [UInt32] = [0]
        var selectedKeys: [UInt8] = [], keyStarts: [UInt32] = [0], selectedKinds: [UInt8] = []
        for row in rows {
            guard (0..<count).contains(row) else { throw SearchError.invalidRequest("Snapshot row outside bounds") }
            let name = originalBytes[Int(originalOffsets[originalOffsets.startIndex + row])..<Int(originalOffsets[originalOffsets.startIndex + row + 1])]
            let key = keys[Int(offsets[offsets.startIndex + row])..<Int(offsets[offsets.startIndex + row + 1])]
            guard selectedKinds.count < Int(UInt32.max) - 1,
                  name.count <= Int(UInt32.max) - originals.count,
                  key.count <= Int(UInt32.max) - selectedKeys.count else { throw SearchError.capacityExceeded }
            originalBytes.withUnsafeBufferPointer { originals.append(contentsOf: $0[name.startIndex..<name.endIndex]) }
            keys.withUnsafeBufferPointer { selectedKeys.append(contentsOf: $0[key.startIndex..<key.endIndex]) }; selectedKinds.append(kinds[row])
            originalStarts.append(UInt32(originals.count)); keyStarts.append(UInt32(selectedKeys.count))
        }
        return IndexSnapshot(token: token, originalBytes: originals, originalOffsets: originalStarts,
            keys: selectedKeys.isEmpty ? [0] : selectedKeys, offsets: keyStarts, kinds: selectedKinds)
    }
}

public struct SnapshotBuilder {
    private var originals: [UInt8] = [], originalOffsets: [UInt32] = [0]
    private var keys: [UInt8] = [], offsets: [UInt32] = [0], kinds: [UInt8] = []
    public init(reserving count: Int = 0) {
        let safeCount = max(0, min(count, 20_000_000))
        kinds.reserveCapacity(safeCount); offsets.reserveCapacity(safeCount+1); originalOffsets.reserveCapacity(safeCount+1)
    }
    public mutating func append(name: String, kind: UInt8 = 0) throws {
        var borrowedName = name
        try borrowedName.withUTF8 { bytes in
            var ascii = true, uppercase = false
            for byte in bytes {
                guard byte != 0 else { throw SearchError.invalidRequest("Names cannot contain NUL") }
                if byte >= 128 { ascii = false }
                if byte >= 65 && byte <= 90 { uppercase = true }
            }
            guard kinds.count < Int(UInt32.max)-1,
                  bytes.count <= Int(UInt32.max)-originals.count else { throw SearchError.capacityExceeded }
            if ascii {
                // NFC leaves ASCII unchanged and Unicode lowercasing only maps
                // A...Z here. Skip Foundation bridging and temporary byte arrays
                // for the common filename case while preserving exact keys.
                guard bytes.count <= Int(UInt32.max)-keys.count else { throw SearchError.capacityExceeded }
                originals.append(contentsOf: bytes)
                let start = keys.count
                keys.append(contentsOf: bytes)
                if uppercase {
                    keys.withUnsafeMutableBufferPointer { output in
                        for index in start..<output.count {
                            let byte = output[index]
                            if byte >= 65 && byte <= 90 { output[index] = byte + 32 }
                        }
                    }
                }
            } else {
                var normalized = normalizedSearchKey(name)
                try normalized.withUTF8 { normalizedBytes in
                    guard normalizedBytes.count <= Int(UInt32.max)-keys.count else { throw SearchError.capacityExceeded }
                    originals.append(contentsOf: bytes); keys.append(contentsOf: normalizedBytes)
                }
            }
        }
        originalOffsets.append(UInt32(originals.count)); offsets.append(UInt32(keys.count)); kinds.append(kind)
    }
    /// Append a prepared contiguous block with one capacity check and scoped
    /// byte borrows. Offsets are rebased; no strings are decoded or normalized.
    public mutating func append(contentsOf source: IndexSnapshot, rows: Range<Int>) throws {
        guard rows.lowerBound >= 0, rows.upperBound <= source.count else {
            throw SearchError.invalidRequest("Snapshot rows outside bounds")
        }
        if rows.isEmpty { return }
        guard rows.count <= Int(UInt32.max) - 1 - kinds.count else { throw SearchError.capacityExceeded }
        if source.fragments != nil {
            var names = 0, keyBytes = 0
            for row in rows {
                names += source.nameByteCount(at: row); keyBytes += source.keyByteCount(at: row)
                guard names <= Int(UInt32.max) - originals.count,
                      keyBytes <= Int(UInt32.max) - keys.count else { throw SearchError.capacityExceeded }
            }
            for row in rows { try append(copying: source, row: row) }
            return
        }
        let firstName = Int(source.originalOffsets[rows.lowerBound]), lastName = Int(source.originalOffsets[rows.upperBound])
        let firstKey = Int(source.offsets[rows.lowerBound]), lastKey = Int(source.offsets[rows.upperBound])
        guard rows.count <= Int(UInt32.max) - 1 - kinds.count,
              lastName - firstName <= Int(UInt32.max) - originals.count,
              lastKey - firstKey <= Int(UInt32.max) - keys.count else { throw SearchError.capacityExceeded }
        let nameBase = UInt32(originals.count), keyBase = UInt32(keys.count)
        source.originalBytes.withUnsafeBufferPointer { originals.append(contentsOf: $0[firstName..<lastName]) }
        source.keys.withUnsafeBufferPointer { keys.append(contentsOf: $0[firstKey..<lastKey]) }
        source.originalOffsets.withUnsafeBufferPointer { input in
            for row in rows { originalOffsets.append(nameBase + (input[row + 1] - UInt32(firstName))) }
        }
        source.offsets.withUnsafeBufferPointer { input in
            for row in rows { offsets.append(keyBase + (input[row + 1] - UInt32(firstKey))) }
        }
        source.kinds.withUnsafeBufferPointer { kinds.append(contentsOf: $0[rows]) }
    }

    /// Copy one validated immutable row; metadata replay can supply a newer kind.
    public mutating func append(copying source: IndexSnapshot, row: Int, kind: UInt8? = nil) throws {
        guard (0..<source.count).contains(row) else { throw SearchError.invalidRequest("Snapshot row outside bounds") }
        if let fragments = source.fragments {
            let value = fragments.resolve(row)
            try append(copying: value.source, row: value.row, kind: kind ?? source.kind(at: row))
            return
        }
        let name = source.originalBytes[Int(source.originalOffsets[source.originalOffsets.startIndex + row])..<Int(source.originalOffsets[source.originalOffsets.startIndex + row + 1])]
        let key = source.keys[Int(source.offsets[source.offsets.startIndex + row])..<Int(source.offsets[source.offsets.startIndex + row + 1])]
        guard kinds.count < Int(UInt32.max) - 1,
              name.count <= Int(UInt32.max) - originals.count,
              key.count <= Int(UInt32.max) - keys.count else { throw SearchError.capacityExceeded }
        source.originalBytes.withUnsafeBufferPointer { originals.append(contentsOf: $0[name.startIndex..<name.endIndex]) }
        source.keys.withUnsafeBufferPointer { keys.append(contentsOf: $0[key.startIndex..<key.endIndex]) }
        originalOffsets.append(UInt32(originals.count)); offsets.append(UInt32(keys.count)); kinds.append(kind ?? source.kinds[row])
    }
    public func finish(token: SnapshotToken = SnapshotToken()) -> IndexSnapshot {
        IndexSnapshot(token: token, originalBytes: originals, originalOffsets: originalOffsets,
                      keys: keys.isEmpty ? [0] : keys, offsets: offsets, kinds: kinds)
    }
}
