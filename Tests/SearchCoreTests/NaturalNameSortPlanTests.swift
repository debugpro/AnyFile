import XCTest
import Foundation
import CSearchKernels
@testable import SearchCore

final class NaturalNameSortPlanTests: XCTestCase {
    private func snapshot(_ names: [String]) throws -> IndexSnapshot {
        var builder = SnapshotBuilder()
        for name in names { try builder.append(name: name, kind: 3) }
        return builder.finish()
    }
    /// Independent decimal-token oracle: no fixed-width integer conversion,
    /// range sketch or production comparator is used to establish this order.
    private func reference(_ left: String, _ right: String) -> Int {
        enum Token { case byte(UInt8), decimal([UInt8]) }
        func tokens(_ input: String) -> [Token] {
            let bytes = Array(normalizedSearchKey(input).utf8)
            var output: [Token] = [], index = 0
            while index < bytes.count {
                if (48...57).contains(bytes[index]) {
                    let start = index
                    while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
                    output.append(.decimal(Array(bytes[start..<index].drop(while: { $0 == 48 }))))
                } else { output.append(.byte(bytes[index])); index += 1 }
            }
            return output
        }
        let a = tokens(left), b = tokens(right)
        for index in 0..<min(a.count, b.count) {
            switch (a[index], b[index]) {
            case (.decimal(let a), .decimal(let b)):
                if a.count != b.count { return a.count < b.count ? -1 : 1 }
                if a != b { return a.lexicographicallyPrecedes(b) ? -1 : 1 }
            case (.byte(let a), .byte(let b)):
                if a != b { return a < b ? -1 : 1 }
            case (.decimal, .byte(let b)): return 48 < b ? -1 : 1
            case (.byte(let a), .decimal): return a < 48 ? -1 : 1
            }
        }
        return a.count == b.count ? 0 : a.count < b.count ? -1 : 1
    }
    private func keys(_ names: IndexSnapshot, rows: [Int]? = nil) throws -> (NaturalNameSortPlan, [UInt64]) {
        var coordinates = (rows ?? Array(0..<names.count)).map(UInt64.init)
        var plan = try NaturalNameSortPlan(first: names, row: Int(coordinates[0]))
        let cancellation = try CancellationToken()
        try coordinates.withUnsafeBufferPointer { try plan.observe(names, coordinates: $0, page: 0, cancellation: cancellation) }
        try coordinates.withUnsafeMutableBufferPointer { try plan.pack(names, coordinates: $0, page: 0, cancellation: cancellation) }
        return (plan, coordinates)
    }
    private func verify(_ names: [String]) throws {
        let flat = try snapshot(["padding"] + names + ["tail"]).slicing(rows: 1..<names.count + 1)
        let reverse = try snapshot(names.reversed())
        let fragmented = try IndexSnapshot.composing(sources: [flat, reverse], addresses: names.indices.map {
            $0 % 2 == 0 ? UInt32($0) : UInt32(1 << 16 | (names.count - 1 - $0))
        }, kinds: [UInt8](repeating: 3, count: names.count))
        for layout in [flat, fragmented] {
            let (_, packed) = try keys(layout)
            if layout.fragments == nil {
                var flatCoordinates = names.indices.map { UInt64(0xdeadbeef) << 32 | UInt64($0) }
                let seed = Array(normalizedSearchKey(names[0]).utf8)
                var plan = EMNaturalSortPlan()
                XCTAssertEqual(seed.withUnsafeBufferPointer { em_natural_sort_initialize(&plan, $0.baseAddress, $0.count) }, 0)
                layout.keys.withUnsafeBufferPointer { bytes in
                    layout.offsets.withUnsafeBufferPointer { offsets in
                        var source = EMSearchFragment(keys: bytes.baseAddress, offsets: offsets.baseAddress,
                            logical_rows: nil, row_count: UInt32(layout.count))
                        XCTAssertEqual(em_natural_sort_observe_flat(&plan, &source, &flatCoordinates, flatCoordinates.count, nil), 0)
                        XCTAssertEqual(em_natural_sort_pack_flat(&plan, &source, &flatCoordinates, flatCoordinates.count, nil), 0)
                    }
                }
                XCTAssertEqual(flatCoordinates, packed, "Flat group proof must equal the independent page proof")
            }
            for i in names.indices {
                XCTAssertEqual(packed[i] & 0xffffffff, UInt64(i))
                for j in names.indices {
                    let expected = reference(names[i], names[j])
                    XCTAssertEqual(layout.compareName(at: i, to: layout, row: j), expected)
                    let a = packed[i] >> 32, b = packed[j] >> 32
                    if a != b { XCTAssertEqual(a < b ? -1 : 1, expected, "Unequal keys must prove exact order: \(names[i]), \(names[j])") }
                    if expected == 0 { XCTAssertEqual(a, b) }
                }
            }
            for ascending in [true, false] {
                let expected = names.indices.sorted { a, b in
                    let value = reference(names[a], names[b])
                    return value == 0 ? a < b : ascending ? value < 0 : value > 0
                }
                let actual = packed.sorted { a, b in
                    let ka = a >> 32, kb = b >> 32
                    if ka != kb { return ascending ? ka < kb : ka > kb }
                    let x = Int(a & 0xffffffff), y = Int(b & 0xffffffff)
                    let value = layout.compareName(at: x, to: layout, row: y)
                    return value == 0 ? x < y : ascending ? value < 0 : value > 0
                }.map { Int($0 & 0xffffffff) }
                XCTAssertEqual(actual, expected)
                if layout.fragments == nil {
                    var native = packed
                    try NaturalNameSortPlan.sortPackedCoordinates(&native, snapshot: layout,
                        ascending: ascending, cancellation: CancellationToken())
                    XCTAssertEqual(native.map { Int($0 & 0xffffffff) }, expected)
                    var refined = packed
                    try NaturalNameSortPlan.sortRefiningPackedCoordinates(&refined, snapshot: layout,
                        ascending: ascending, cancellation: CancellationToken())
                    XCTAssertEqual(refined.map { Int($0 & 0xffffffff) }, expected)
                }
            }
        }
    }
    func testNumericRangeAndOverflowMatchIndependentDecimalOracle() throws {
        let values = ["0", "000", "1", "01", "2", "10", "4294967295", "4294967296",
            "18446744073709551614", "18446744073709551615", "18446744073709551616",
            String(repeating: "9", count: 100), "1" + String(repeating: "0", count: 100),
            String(repeating: "0", count: 120) + "2"]
        try verify(values.flatMap { value in ["file-" + value + ".txt", "file-" + value + "a"] })
        try verify(values.map { "IMG_20261206" + $0 })
        try verify(values)
        let names = try snapshot((0..<100).map { "IMG_202612061200" + String(format: "%02d", $0) + ".jpg" })
        let (plan, packed) = try keys(names)
        XCTAssertTrue(plan.usesNumericRange)
        XCTAssertEqual(plan.sharedLiteralBytes, 4)
        XCTAssertEqual(Set(packed.map { $0 >> 32 }).count, 100, "Subtract the common minimum before fitting the range")
        XCTAssertLessThanOrEqual(MemoryLayout<NaturalNameSortPlan>.stride, 512)
    }
    func testMixedShortUnicodeLongPrefixAndAllOverflowKeepExactOrder() throws {
        try verify(["", "file", "file-", "file-1", "file-02", "file-:a", "file-/a", "FILE-0001",
            "é1", "e\u{301}01", "张三2", "张三10", "😀1", "😀01", "١٢", "１２", "\u{1}", "\u{2}"])
        try verify(["file2a", "file02b", "file002", "file2", "file0a", "file000b", "file00"])
        let prefix = String(repeating: "a", count: 260)
        try verify([prefix, prefix + "2", prefix + "01", prefix + "10", prefix + "0", prefix + "b"])
        try verify(["x" + String(repeating: "9", count: 80), "x1" + String(repeating: "0", count: 80),
            "x0" + String(repeating: "9", count: 80)])
    }
    func testCancellationAndWrongPageCannotPublishPackedRows() throws {
        let names = try snapshot(["file-1", "file-2"])
        let cancel = try CancellationToken(); cancel.cancel()
        var plan = try NaturalNameSortPlan(first: names, row: 0)
        var rows: [UInt64] = [0, 1]
        XCTAssertThrowsError(try rows.withUnsafeBufferPointer { try plan.observe(names, coordinates: $0, page: 0, cancellation: cancel) })
        XCTAssertEqual(rows, [0, 1])
        let active = try CancellationToken()
        XCTAssertThrowsError(try rows.withUnsafeBufferPointer { try plan.observe(names, coordinates: $0, page: 1, cancellation: active) })
        try rows.withUnsafeBufferPointer { try plan.observe(names, coordinates: $0, page: 0, cancellation: active) }
        XCTAssertThrowsError(try rows.withUnsafeMutableBufferPointer { try plan.pack(names, coordinates: $0, page: 0, cancellation: cancel) })
        XCTAssertEqual(rows, [0, 1])
        rows = [2]
        XCTAssertThrowsError(try rows.withUnsafeBufferPointer { try plan.observe(names, coordinates: $0, page: 0, cancellation: active) })
        XCTAssertThrowsError(try NaturalNameSortPlan.sortPackedCoordinates(&rows, snapshot: names,
            ascending: true, cancellation: active))
        XCTAssertEqual(rows, [2])
        rows = [1, 0]
        XCTAssertThrowsError(try NaturalNameSortPlan.sortPackedCoordinates(&rows, snapshot: names,
            ascending: true, cancellation: cancel))
        XCTAssertEqual(rows, [1, 0])
        XCTAssertThrowsError(try NaturalNameSortPlan.sortRefiningPackedCoordinates(&rows, snapshot: names,
            ascending: true, cancellation: cancel))
        XCTAssertEqual(rows, [1, 0])
        rows = [2]
        XCTAssertThrowsError(try NaturalNameSortPlan.sortRefiningPackedCoordinates(&rows, snapshot: names,
            ascending: true, cancellation: active))
        XCTAssertEqual(rows, [2])
    }

    func testLargeMixedCollisionGroupsPreserveCompleteOrderInBothDirections() throws {
        let numbers = ["0", "00", "1", "01", "2", "10", "18446744073709551615", "18446744073709551616", String(repeating: "9", count: 90)]
        let names = (0..<24576).map { row in
            let family = row % 3 == 0 ? "file-" : row % 3 == 1 ? "file_" : "FILE-"
            return family + numbers[(row * 7) % numbers.count] + "-" + String((row * 6361) % 24576) + ".txt"
        }
        let snapshot = try snapshot(names)
        // A constant high key is conservative for every pair and forces large
        // groups with a shared four-byte prefix and distinct next tokens.
        let original = names.indices.reversed().map(UInt64.init)
        for ascending in [true, false] {
            let expected = names.indices.sorted { a, b in
                let order = snapshot.compareName(at: a, to: snapshot, row: b)
                return order == 0 ? a < b : ascending ? order < 0 : order > 0
            }
            var actual = original
            try NaturalNameSortPlan.sortRefiningPackedCoordinates(&actual, snapshot: snapshot,
                ascending: ascending, cancellation: CancellationToken())
            XCTAssertEqual(actual.map { Int($0 & 0xffffffff) }, expected)
            XCTAssertEqual(Set(actual.map { $0 & 0xffffffff }).count, names.count)
        }
    }

    func testFullBucketObservationIncludesOnlySelectedRowsAndDoesNotRewriteInput() throws {
        let names = try snapshot(["file-1", "file-18446744073709551615", "file-2"])
        let seed = Array("file-1".utf8)
        var plan = EMNaturalSortPlan()
        XCTAssertEqual(seed.withUnsafeBufferPointer { em_natural_sort_initialize(&plan, $0.baseAddress, $0.count) }, 0)
        let coordinates: [UInt64] = [UInt64(11) << 32, UInt64(12) << 32 | 1, UInt64(11) << 32 | 2]
        names.keys.withUnsafeBufferPointer { keys in
            names.offsets.withUnsafeBufferPointer { offsets in
                var source = EMSearchFragment(keys: keys.baseAddress, offsets: offsets.baseAddress,
                    logical_rows: nil, row_count: UInt32(names.count))
                XCTAssertEqual(coordinates.withUnsafeBufferPointer {
                    em_natural_sort_observe_bucket(&plan, &source, $0.baseAddress, $0.count, 11, nil)
                }, 0)
            }
        }
        XCTAssertEqual(plan.numeric, 1)
        XCTAssertEqual(plan.minimum, 1)
        XCTAssertEqual(plan.maximum, 2)
        XCTAssertEqual(coordinates, [UInt64(11) << 32, UInt64(12) << 32 | 1, UInt64(11) << 32 | 2])
    }
}
