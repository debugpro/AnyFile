import XCTest
import Darwin
@testable import SearchCore

final class TypedMappedColumnsTests: XCTestCase {
    private func encoded<T: FixedWidthInteger>(_ values: [T]) -> [UInt8] {
        values.flatMap { value in
            var little = value.littleEndian
            return withUnsafeBytes(of: &little) { Array($0) }
        }
    }

    private func withMappedBytes(_ bytes: [UInt8], _ body: (ReadOnlyMapping) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(bytes).write(to: file)
        try body(ReadOnlyMapping(url: file, expectedBytes: bytes.count))
    }

    private func checkMappedValues<T: FixedWidthInteger & Sendable>(
        _ values: [T], make: (ImmutableColumn<UInt8>) throws -> ImmutableColumn<T>
    ) throws {
        let prefix = 16, payload = encoded(values)
        try withMappedBytes([UInt8](repeating: 0xa5, count: prefix) + payload + [0xff]) { mapping in
            let bytes = mapping.bytes.slice(prefix..<prefix + payload.count)
            let column = try make(bytes)
            XCTAssertTrue(column.isMapped)
            XCTAssertEqual(column.startIndex, 0)
            XCTAssertEqual(column.endIndex, values.count)
            XCTAssertEqual(Array(column), values)
            for row in values.indices { XCTAssertEqual(column[row], values[row]) }
            // Address equality proves this borrows the original mapped section.
            // The same alignment contract is required by the C search kernel.
            bytes.withUnsafeBytes { raw in
                column.withUnsafeBufferPointer { buffer in
                    XCTAssertEqual(Int(bitPattern: buffer.baseAddress!), Int(bitPattern: raw.baseAddress!))
                    XCTAssertEqual(Int(bitPattern: buffer.baseAddress!) % MemoryLayout<T>.alignment, 0)
                    XCTAssertEqual(Array(buffer), values)
                }
            }
            for range in [0..<0, 0..<values.count, 1..<values.count, 1..<2, values.count..<values.count] {
                let slice = column.slice(range)
                XCTAssertEqual(slice.startIndex, 0)
                XCTAssertEqual(slice.count, range.count)
                XCTAssertEqual(Array(slice), Array(values[range]))
                slice.withUnsafeBufferPointer { buffer in
                    XCTAssertEqual(buffer.count, range.count)
                    XCTAssertEqual(Array(buffer), Array(values[range]))
                }
                if slice.count > 1 {
                    let nested = slice.slice(1..<slice.count)
                    XCTAssertEqual(Array(nested), Array(values[(range.lowerBound + 1)..<range.upperBound]))
                    nested.withUnsafeBufferPointer { buffer in
                        XCTAssertEqual(Array(buffer), Array(values[(range.lowerBound + 1)..<range.upperBound]))
                    }
                }
            }
        }
    }

    func testUInt32MappingUsesElementStrideForValuesSlicesAndBorrows() throws {
        try checkMappedValues([UInt32(0), 1, 0x01020304, 0x80000000, .max]) {
            try ImmutableColumn<UInt32>(alignedLittleEndian: $0)
        }
    }

    func testStorageProofRequiresTheSameRangeAndOwner() throws {
        let owned = ImmutableColumn([UInt32](repeating: 7, count: 16))
        XCTAssertTrue(owned.slice(3..<9).sharesStorage(with: owned.slice(1..<10).slice(2..<8)))
        XCTAssertFalse(owned.slice(3..<9).sharesStorage(with: owned.slice(4..<10)))
        XCTAssertFalse(owned.sharesStorage(with: owned.slice(0..<15)))
        let independent = ImmutableColumn([UInt32](repeating: 7, count: 16))
        XCTAssertFalse(owned.sharesStorage(with: independent))
        try withMappedBytes(encoded(Array(owned))) { mapping in
            let words = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes)
            let same = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(8..<32))
            XCTAssertTrue(words.slice(2..<8).sharesStorage(with: same))
            XCTAssertFalse(words.slice(3..<9).sharesStorage(with: same))
            XCTAssertFalse(words.sharesStorage(with: owned))
            let separate = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.retainingMappedRange())
            XCTAssertEqual(Array(words), Array(separate))
            XCTAssertFalse(words.sharesStorage(with: separate))
        }
    }

    func testNameSliceProofRejectsCopiedKeysAndWrongOffsetsButAllowsKindChanges() throws {
        var builder = SnapshotBuilder()
        for name in ["file2", "File02", "file10", "张三"] { try builder.append(name: name) }
        let base = builder.finish(), view = try base.slicing(rows: 1..<3)
        XCTAssertTrue(view.sharesNameSlice(of: base, rows: 1..<3))
        XCTAssertFalse(view.sharesNameSlice(of: base, rows: 0..<2))
        XCTAssertFalse(view.sharesNameSlice(of: base, rows: 0..<4))
        let kinds = IndexSnapshot(token: SnapshotToken(), originalBytes: view.originalBytes,
            originalOffsets: view.originalOffsets, keys: view.keys, offsets: view.offsets,
            kinds: ImmutableColumn([UInt8(1), 1]))
        XCTAssertTrue(kinds.sharesNameSlice(of: base, rows: 1..<3))
        let copied = IndexSnapshot(token: SnapshotToken(), originalBytes: view.originalBytes,
            originalOffsets: view.originalOffsets, keys: ImmutableColumn(Array(view.keys)),
            offsets: view.offsets, kinds: view.kinds)
        XCTAssertFalse(copied.sharesNameSlice(of: base, rows: 1..<3))
        var changedKeys = Array(view.keys); changedKeys[0] = 120
        let changed = IndexSnapshot(token: SnapshotToken(), originalBytes: view.originalBytes,
            originalOffsets: view.originalOffsets, keys: ImmutableColumn(changedKeys),
            offsets: view.offsets, kinds: view.kinds)
        XCTAssertFalse(changed.sharesNameSlice(of: base, rows: 1..<3))
    }

    func testUInt64MappingPreservesAllBitsAndNestedSliceOffsets() throws {
        try checkMappedValues([UInt64(0), 1, 0x0102030405060708, 0x8000000000000000, .max]) {
            try ImmutableColumn<UInt64>(alignedLittleEndian: $0)
        }
    }

    func testOwnedUnalignedByteSlicesCopyOnlyTheSelectedIntegers() throws {
        let words: [UInt32] = [0, 0x01020304, .max]
        let wide: [UInt64] = [1, 0x0102030405060708, .max]
        let wordBytes = ImmutableColumn([UInt8(0xee)] + encoded(words) + [0xff])
        let wideBytes = ImmutableColumn([UInt8(0xee)] + encoded(wide) + [0xff])
        let wordColumn = try ImmutableColumn<UInt32>(alignedLittleEndian: wordBytes.slice(1..<1 + words.count * 4))
        let wideColumn = try ImmutableColumn<UInt64>(alignedLittleEndian: wideBytes.slice(1..<1 + wide.count * 8))
        XCTAssertFalse(wordColumn.isMapped)
        XCTAssertFalse(wideColumn.isMapped)
        XCTAssertEqual(Array(wordColumn), words)
        XCTAssertEqual(Array(wideColumn), wide)
        XCTAssertEqual(Array(wordColumn.slice(1..<3).slice(1..<2)), [UInt32.max])
        XCTAssertEqual(Array(wideColumn.slice(1..<3).slice(1..<2)), [UInt64.max])
        wordColumn.withUnsafeBufferPointer {
            XCTAssertEqual(Int(bitPattern: $0.baseAddress!) % MemoryLayout<UInt32>.alignment, 0)
            XCTAssertEqual(Array($0), words)
        }
        wideColumn.withUnsafeBufferPointer {
            XCTAssertEqual(Int(bitPattern: $0.baseAddress!) % MemoryLayout<UInt64>.alignment, 0)
            XCTAssertEqual(Array($0), wide)
        }
    }

    func testMappedMisalignmentAndPartialIntegersAreRejected() throws {
        try withMappedBytes([UInt8](repeating: 0x7f, count: 64)) { mapping in
            for offset in 1..<4 {
                XCTAssertThrowsError(try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(offset..<offset + 4)))
            }
            for offset in 1..<8 {
                XCTAssertThrowsError(try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes.slice(offset..<offset + 8)))
            }
            XCTAssertNoThrow(try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(12..<20)))
            XCTAssertNoThrow(try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes.slice(8..<24)))
            for count in [1, 2, 3, 5, 6, 7] {
                XCTAssertThrowsError(try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(0..<count)))
                XCTAssertThrowsError(try ImmutableColumn<UInt32>(alignedLittleEndian: ImmutableColumn([UInt8](repeating: 0, count: count))))
            }
            for count in [1, 2, 3, 4, 5, 6, 7, 9] {
                XCTAssertThrowsError(try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes.slice(0..<count)))
                XCTAssertThrowsError(try ImmutableColumn<UInt64>(alignedLittleEndian: ImmutableColumn([UInt8](repeating: 0, count: count))))
            }
        }
    }

    func testEmptyConversionDoesNotRetainMappingOrRequireAnAlignedAddress() throws {
        weak var released: ReadOnlyMapping?
        var words: ImmutableColumn<UInt32>?, wide: ImmutableColumn<UInt64>?
        try withMappedBytes([0, 1, 2]) { mapping in
            released = mapping
            words = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(1..<1))
            wide = try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes.slice(3..<3))
        }
        XCTAssertNil(released)
        XCTAssertFalse(words!.isMapped)
        XCTAssertFalse(wide!.isMapped)
        XCTAssertEqual(words!.count, 0)
        XCTAssertEqual(wide!.count, 0)
        words!.slice(0..<0).withUnsafeBufferPointer { XCTAssertTrue($0.isEmpty) }
        wide!.slice(0..<0).withUnsafeBufferPointer { XCTAssertTrue($0.isEmpty) }
        XCTAssertEqual(try ImmutableColumn<UInt32>(alignedLittleEndian: ImmutableColumn<UInt8>([])).count, 0)
        XCTAssertEqual(try ImmutableColumn<UInt64>(alignedLittleEndian: ImmutableColumn<UInt8>([])).count, 0)
    }

    func testTypedSlicesRetainUnlinkedInodeUntilTheLastViewIsReleased() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let values: [UInt64] = [0, 0x0102030405060708, .max, 19]
        let payload = encoded(values)
        try Data(payload).write(to: file)
        weak var retained: ReadOnlyMapping?
        var slice: ImmutableColumn<UInt64>?
        do {
            let mapping = try ReadOnlyMapping(url: file, expectedBytes: payload.count)
            retained = mapping
            let column = try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes)
            slice = column.slice(1..<4).slice(1..<3)
            try FileManager.default.removeItem(at: file)
            try Data(repeating: 0, count: payload.count).write(to: file)
        }
        XCTAssertNotNil(retained)
        XCTAssertEqual(Array(slice!), [UInt64.max, 19])
        enum Failure: Error { case stop }
        XCTAssertThrowsError(try slice!.withUnsafeBufferPointer { buffer in
            XCTAssertEqual(Array(buffer), [UInt64.max, 19])
            throw Failure.stop
        })
        XCTAssertEqual(slice![0], UInt64.max)
        slice = nil
        XCTAssertNil(retained)
    }

    func testTypedViewOfClippedMappingUsesItsPagePrefixAndReleasesWholeFile() throws {
        let page = Int(getpagesize()), values: [UInt64] = [0x0102030405060708, .max, 9]
        let payload = encoded(values), start = page + 16
        weak var whole: ReadOnlyMapping?
        var column: ImmutableColumn<UInt64>?
        try withMappedBytes([UInt8](repeating: 0xaa, count: start) + payload + [UInt8](repeating: 0xbb, count: page)) { mapping in
            whole = mapping
            let clipped = try mapping.bytes.slice(start..<start + payload.count).retainingMappedRange()
            column = try ImmutableColumn<UInt64>(alignedLittleEndian: clipped)
        }
        XCTAssertNil(whole)
        XCTAssertTrue(column!.isMapped)
        XCTAssertEqual(Array(column!), values)
        XCTAssertEqual(Array(column!.slice(1..<3)), Array(values[1..<3]))
        column!.withUnsafeBufferPointer { XCTAssertEqual(Array($0), values) }
    }
}
