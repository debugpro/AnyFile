import XCTest
import BenchmarkSupport
import SearchCore

final class ValidatedSnapshotColumnsTests: XCTestCase {
    private func encoded(_ column: ImmutableColumn<UInt32>) -> [UInt8] {
        column.flatMap { value in
            var little = value.littleEndian
            return withUnsafeBytes(of: &little) { Array($0) }
        }
    }

    /// Test-only aligned sections, deliberately without a production envelope.
    /// Uses only public reader/writer APIs so the FileIndex integration can too.
    private func withMappedSnapshot(_ source: IndexSnapshot,
                                    _ body: (ReadOnlyMapping, IndexSnapshot) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var bytes = [UInt8](repeating: 0x7f, count: 16)
        func append(_ section: [UInt8]) -> Range<Int> {
            while bytes.count % 8 != 0 { bytes.append(0xaa) }
            let start = bytes.count
            bytes.append(contentsOf: section)
            return start..<bytes.count
        }
        let columns = source.columns
        let originalRange = append(Array(columns.originalBytes))
        let originalOffsetRange = append(encoded(columns.originalOffsets))
        let keyRange = append(Array(columns.keys))
        let offsetRange = append(encoded(columns.offsets))
        let kindRange = append(Array(columns.kinds))
        try Data(bytes).write(to: file)
        let mapping = try ReadOnlyMapping(url: file, expectedBytes: bytes.count)
        let mapped = try IndexSnapshot.validatedColumns(
            originalBytes: mapping.bytes.slice(originalRange),
            originalOffsets: ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(originalOffsetRange)),
            keys: mapping.bytes.slice(keyRange),
            offsets: ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(offsetRange)),
            kinds: mapping.bytes.slice(kindRange), token: source.token)
        XCTAssertTrue(mapped.columns.originalOffsets.isMapped)
        XCTAssertTrue(mapped.columns.offsets.isMapped)
        mapping.bytes.withUnsafeBytes { raw in
            mapped.columns.originalOffsets.withUnsafeBufferPointer {
                XCTAssertEqual(Int(bitPattern: $0.baseAddress!), Int(bitPattern: raw.baseAddress!) + originalOffsetRange.lowerBound)
            }
            mapped.columns.offsets.withUnsafeBufferPointer {
                XCTAssertEqual(Int(bitPattern: $0.baseAddress!), Int(bitPattern: raw.baseAddress!) + offsetRange.lowerBound)
            }
        }
        // Both future search and public column views must retain the opened inode.
        try FileManager.default.removeItem(at: file)
        try body(mapping, mapped)
    }

    func testMappedColumnsPreserveSearchGlobNaturalSortAndAbsoluteSliceOffsets() throws {
        let names = ["skip", "File2.txt", "file10.txt", "Cafe\u{301}", "É.txt", "中文2", "中文10", "",
                     "literal*?", "😀记录", "x\u{301}"]
        var builder = SnapshotBuilder()
        for (row, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(row % 5)) }
        let source = builder.finish()
        try withMappedSnapshot(source) { _, mapped in
            XCTAssertEqual(mapped.token, source.token)
            XCTAssertTrue(mapped.hasMappedNames)
            XCTAssertTrue(mapped.columns.kinds.isMapped)
            for range in [0..<0, 0..<names.count, 1..<9, 3..<3, 7..<names.count, names.count..<names.count] {
                let slice = try mapped.slicing(rows: range, token: mapped.token)
                let nested = try slice.slicing(rows: 0..<slice.count, token: slice.token)
                XCTAssertEqual(nested.columns.originalOffsets.startIndex, 0)
                XCTAssertEqual(nested.columns.offsets.startIndex, 0)
                XCTAssertEqual(nested.columns.originalOffsets.first, source.columns.originalOffsets[range.lowerBound])
                XCTAssertEqual(nested.columns.offsets.first, source.columns.offsets[range.lowerBound])
                var expectedBuilder = SnapshotBuilder()
                for row in range { try expectedBuilder.append(name: names[row], kind: UInt8(row % 5)) }
                let expected = expectedBuilder.finish()
                XCTAssertEqual(nested.archiveColumns(), expected.archiveColumns())
                for row in 0..<nested.count {
                    XCTAssertEqual(nested.name(at: row), names[range.lowerBound + row])
                    XCTAssertEqual(nested.key(at: row), expected.key(at: row))
                    for other in 0..<nested.count {
                        XCTAssertEqual(nested.compareName(at: row, to: nested, row: other),
                                       expected.compareName(at: row, to: expected, row: other))
                    }
                    for glob in ["*", "?", "*中文?", "file?.txt", "*é*", #"literal\*\?"#] {
                        XCTAssertEqual(FilenamePattern(glob).matches(snapshot: nested, row: row),
                                       FilenamePattern(glob).matches(name: names[range.lowerBound + row]))
                    }
                }
                for kernel in [KernelMode.scalar, .simd] {
                    let engine = CompactSearchEngine(configuration: .init(kernel: kernel, chunkSize: 64, workers: 2))
                    for query in ["", "file", "CAFÉ", "中文", "😀", "literal", "\u{301}", "missing"] {
                        for kind in [nil, UInt8(3)] {
                            let request = try SearchRequest(literal: query, kind: kind, topK: 5)
                            try ReferenceEngine.validate(engine.search(request, snapshot: nested),
                                                         against: ReferenceEngine.search(request, snapshot: expected))
                        }
                    }
                }
                if nested.count > 1 {
                    let tail = try nested.slicing(rows: 1..<nested.count)
                    XCTAssertEqual(tail.columns.offsets[0], source.columns.offsets[range.lowerBound + 1])
                    XCTAssertEqual(tail.name(at: 0), names[range.lowerBound + 1])
                    let selected = try tail.selecting(rows: [tail.count - 1, 0, 0])
                    var copied = SnapshotBuilder()
                    for row in [tail.count - 1, 0, 0] { try copied.append(copying: tail, row: row) }
                    XCTAssertEqual(selected.archiveColumns(), copied.finish().archiveColumns())
                }
            }
            XCTAssertLessThan(mapped.compareName(at: 1, to: mapped, row: 2), 0)
            XCTAssertTrue(mapped.hasName("Cafe\u{301}", at: 3))
            XCTAssertFalse(mapped.hasName("Café", at: 3))
        }
    }

    func testMappedOffsetsWorkAcrossCChunksAndSegmentBoundaries() throws {
        var builder = SnapshotBuilder()
        for row in 0..<257 { try builder.append(name: row % 3 == 0 ? "中文-\(row).txt" : "item\(row)", kind: UInt8(row % 4)) }
        let source = builder.finish()
        try withMappedSnapshot(source) { _, mapped in
            let segments = try [mapped.slicing(rows: 3..<101), mapped.slicing(rows: 200..<200),
                                mapped.slicing(rows: 101..<257), mapped.slicing(rows: 0..<3)]
            var referenceBuilder = SnapshotBuilder()
            for segment in segments {
                for row in 0..<segment.count { try referenceBuilder.append(name: segment.name(at: row), kind: segment.kind(at: row)) }
            }
            let reference = referenceBuilder.finish()
            let segmented = SegmentedIndexSnapshot(segments: segments, token: mapped.token)
            for kernel in [KernelMode.scalar, .simd] {
                let configuration = EngineConfiguration(kernel: kernel, chunkSize: 64, workers: 3)
                let engine = SegmentedSearchEngine(configuration: configuration)
                for query in ["", "中文", "item2", "missing"] {
                    let request = try SearchRequest(literal: query, topK: 23)
                    let result = try engine.search(request, snapshot: segmented)
                    let expected = ReferenceEngine.search(request, snapshot: reference)
                    XCTAssertEqual(result.allEntryIDs(), expected.ids)
                    XCTAssertEqual(result.top, expected.top)
                }
                let cancellation = try CancellationToken()
                cancellation.cancel()
                XCTAssertThrowsError(try engine.search(SearchRequest(literal: ""), snapshot: segmented, cancellation: cancellation))
            }
        }
    }

    private func validated(originals: [UInt8] = [65, 66], originalOffsets: [UInt32] = [0, 1, 2],
                           keys: [UInt8] = [97, 98], offsets: [UInt32] = [0, 1, 2], kinds: [UInt8] = [1, 3]) throws -> IndexSnapshot {
        try IndexSnapshot.validatedColumns(originalBytes: ImmutableColumn(originals), originalOffsets: ImmutableColumn(originalOffsets),
                                           keys: ImmutableColumn(keys), offsets: ImmutableColumn(offsets),
                                           kinds: ImmutableColumn(kinds), token: SnapshotToken())
    }

    func testPublicConstructorRejectsMalformedBoundsMonotonicityAndNULs() throws {
        XCTAssertNoThrow(try validated())
        XCTAssertThrowsError(try validated(originalOffsets: []))
        XCTAssertThrowsError(try validated(offsets: []))
        XCTAssertThrowsError(try validated(originalOffsets: [0, 2]))
        XCTAssertThrowsError(try validated(offsets: [0, 2]))
        XCTAssertThrowsError(try validated(kinds: []))
        XCTAssertThrowsError(try validated(originalOffsets: [1, 1, 2]))
        XCTAssertThrowsError(try validated(offsets: [1, 1, 2]))
        XCTAssertThrowsError(try validated(originals: [65]))
        XCTAssertThrowsError(try validated(originals: [65, 66, 67]))
        XCTAssertThrowsError(try validated(keys: [97]))
        XCTAssertThrowsError(try validated(keys: [97, 98, 99]))
        XCTAssertThrowsError(try validated(originalOffsets: [0, 3, 2]))
        XCTAssertThrowsError(try validated(offsets: [0, 3, 2]))
        XCTAssertThrowsError(try validated(originalOffsets: [0, UInt32.max, 2]))
        XCTAssertThrowsError(try validated(offsets: [0, UInt32.max, 2]))
        XCTAssertThrowsError(try validated(originalOffsets: [0, 1, UInt32.max]))
        XCTAssertThrowsError(try validated(offsets: [0, 1, UInt32.max]))
        XCTAssertThrowsError(try validated(originals: [65, 0]))
        XCTAssertThrowsError(try validated(keys: [97, 0]))
        XCTAssertThrowsError(try validated(keys: [1], offsets: [0, 0, 0]))
        XCTAssertThrowsError(try validated(keys: [0, 0], offsets: [0, 0, 0]))
        // A non-monotonic middle entry must be caught even when both endpoints fit.
        XCTAssertThrowsError(try validated(originalOffsets: [0, 2, 1, 2], offsets: [0, 1, 1, 2], kinds: [0, 0, 0]))
        XCTAssertThrowsError(try validated(originalOffsets: [0, 1, 1, 2], offsets: [0, 2, 1, 2], kinds: [0, 0, 0]))
    }

    func testMappedOffsetsCannotBypassThePublicValidationBoundary() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let invalid: [[UInt32]] = [[0, .max, 2], [0, 3, 2], [1, 1, 2], [0, 1, .max]]
        let bytes = invalid.flatMap { encoded(ImmutableColumn($0)) }
        try Data(bytes).write(to: file)
        let mapping = try ReadOnlyMapping(url: file, expectedBytes: bytes.count)
        let valid = try validated().columns
        for index in invalid.indices {
            let bad = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(index * 12..<index * 12 + 12))
            XCTAssertTrue(bad.isMapped)
            XCTAssertThrowsError(try IndexSnapshot.validatedColumns(
                originalBytes: valid.originalBytes, originalOffsets: bad, keys: valid.keys,
                offsets: valid.offsets, kinds: valid.kinds, token: SnapshotToken()))
            XCTAssertThrowsError(try IndexSnapshot.validatedColumns(
                originalBytes: valid.originalBytes, originalOffsets: valid.originalOffsets, keys: valid.keys,
                offsets: bad, kinds: valid.kinds, token: SnapshotToken()))
        }
        // Public construction accepts standalone/rebased columns, not an arbitrary
        // row slice whose offsets still point into a larger retained arena.
        let slice = try validated().slicing(rows: 1..<2).columns
        XCTAssertThrowsError(try IndexSnapshot.validatedColumns(
            originalBytes: slice.originalBytes, originalOffsets: slice.originalOffsets, keys: slice.keys,
            offsets: slice.offsets, kinds: slice.kinds, token: SnapshotToken()))
    }

    func testEmptyKeysAndZeroLengthNamesReceiveExactlyOneSafeSentinel() throws {
        for count in [0, 3] {
            for keys in [[UInt8](), [UInt8(0)]] {
                let offsets = [UInt32](repeating: 0, count: count + 1)
                let snapshot = try validated(originals: [], originalOffsets: offsets, keys: keys,
                                             offsets: offsets, kinds: [UInt8](repeating: 0, count: count))
                XCTAssertEqual(Array(snapshot.columns.keys), [0])
                snapshot.columns.keys.withUnsafeBufferPointer { XCTAssertNotNil($0.baseAddress) }
                for kernel in [KernelMode.scalar, .simd] {
                    let engine = CompactSearchEngine(configuration: .init(kernel: kernel))
                    XCTAssertEqual(try engine.search(SearchRequest(literal: ""), snapshot: snapshot).totalCount, count)
                    XCTAssertEqual(try engine.search(SearchRequest(literal: "a"), snapshot: snapshot).totalCount, 0)
                }
                let restored = try IndexSnapshot.restoreColumns(snapshot.archiveColumns(), token: snapshot.token)
                XCTAssertEqual(Array(restored.columns.keys), [0])
                XCTAssertEqual(restored.count, count)
            }
        }
    }

    func testLegacyArchiveStaysByteCompatibleAndUnalignedDecodeUsesOwnedOffsets() throws {
        let snapshot = try validated(originals: [65, 0xc3, 0xa9], originalOffsets: [0, 1, 3, 3],
                                     keys: [97, 0xc3, 0xa9], offsets: [0, 1, 3, 3], kinds: [3, 1, 0])
        var expected = BinaryWriter()
        expected.integer(UInt32(1)); expected.bytes(Data([65, 0xc3, 0xa9])); expected.u32s([0, 1, 3, 3])
        expected.bytes(Data([97, 0xc3, 0xa9])); expected.u32s([0, 1, 3, 3]); expected.bytes(Data([3, 1, 0]))
        XCTAssertEqual(snapshot.archiveColumns(), expected.data)
        var streamed = Data()
        try ColumnArchiveStream(segments: [snapshot]).write { streamed.append(contentsOf: $0) }
        XCTAssertEqual(streamed, expected.data)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data([0xee]) + expected.data + Data([0xff])
        try data.write(to: file)
        let mapping = try ReadOnlyMapping(url: file, expectedBytes: data.count)
        let restored = try IndexSnapshot.restoreColumns(mapping.bytes.slice(1..<1 + expected.data.count), token: snapshot.token)
        XCTAssertTrue(restored.hasMappedNames)
        XCTAssertFalse(restored.columns.originalOffsets.isMapped)
        XCTAssertFalse(restored.columns.offsets.isMapped)
        XCTAssertEqual(restored.archiveColumns(), expected.data)
        XCTAssertEqual(try CompactSearchEngine().search(SearchRequest(literal: "É"), snapshot: restored).allEntryIDs(), [2])
        XCTAssertThrowsError(try IndexSnapshot.restoreColumns(mapping.bytes.slice(1..<data.count), token: snapshot.token))
    }

    func testPublicColumnViewsRetainMappedOffsetsAfterSnapshotAndFileDisappear() throws {
        var builder = SnapshotBuilder()
        for name in ["before", "张三.txt", "after"] { try builder.append(name: name) }
        weak var mapping: ReadOnlyMapping?
        var columns: SnapshotColumnViews?
        try withMappedSnapshot(builder.finish()) { original, snapshot in
            mapping = original
            columns = try snapshot.slicing(rows: 1..<2).columns
        }
        XCTAssertNotNil(mapping)
        XCTAssertTrue(columns!.originalOffsets.isMapped)
        XCTAssertTrue(columns!.offsets.isMapped)
        let originalRange = Int(columns!.originalOffsets[0])..<Int(columns!.originalOffsets[1])
        XCTAssertEqual(columns!.originalBytes.slice(originalRange).copiedData(), Data("张三.txt".utf8))
        columns!.offsets.withUnsafeBufferPointer { XCTAssertEqual(Array($0), [UInt32(6), 16]) }
        columns = nil
        XCTAssertNil(mapping)
    }

    func testStreamingMixedMappedSlicesRebasesOffsetsAcrossBufferBoundaries() throws {
        var builder = SnapshotBuilder()
        for row in 0..<4205 { try builder.append(name: row % 7 == 0 ? "Cafe\u{301}-\(row)" : "file\(row)", kind: UInt8(row % 5)) }
        let source = builder.finish()
        try withMappedSnapshot(source) { _, mapped in
            let segments = try [mapped.slicing(rows: 3..<4100), SnapshotBuilder().finish(), mapped.slicing(rows: 100..<4205)]
            var expected = SnapshotBuilder()
            for range in [3..<4100, 100..<4205] {
                for row in range { try expected.append(name: source.name(at: row), kind: source.kind(at: row)) }
            }
            let stream = try ColumnArchiveStream(segments: segments)
            var data = Data()
            try stream.write { data.append(contentsOf: $0) }
            XCTAssertEqual(data.count, stream.byteCount)
            XCTAssertEqual(data, expected.finish().archiveColumns())
            enum Failure: Error { case stop }
            var calls = 0
            XCTAssertThrowsError(try stream.write { _ in
                calls += 1
                if calls == 5 { throw Failure.stop }
            })
            XCTAssertEqual(calls, 5)
        }
    }
}
