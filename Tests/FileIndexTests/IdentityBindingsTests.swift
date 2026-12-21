import XCTest
import Foundation
import SearchCore
@testable import FileIndex

/// Actual file-backed integer columns, not owned-column stand-ins. The directory
/// is unlinked before return; retained views must keep the mapped inode alive.
private func mappedIdentityFixture(_ ids: [UInt64], rows suppliedRows: [UInt32]? = nil,
                                   nextID: UInt64? = nil) throws -> MappedIdentityColumns {
    precondition(!ids.isEmpty)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let rows = suppliedRows ?? ids.indices.sorted { ids[$0] < ids[$1] }.map { UInt32($0) }
    var bytes = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
    }
    for id in ids { append(id) }
    let split = bytes.count
    for row in rows { append(row) }
    let file = directory.appendingPathComponent("identity-columns")
    try bytes.write(to: file)
    let mapping = try ReadOnlyMapping(url: file, expectedBytes: bytes.count)
    let stable = try ImmutableColumn<UInt64>(alignedLittleEndian: mapping.bytes.slice(0..<split))
    let order = try ImmutableColumn<UInt32>(alignedLittleEndian: mapping.bytes.slice(split..<bytes.count))
    XCTAssertTrue(stable.isMapped); XCTAssertTrue(order.isMapped)
    let result = try MappedIdentityColumns(token: SnapshotToken(), session: UUID(), nextID: nextID ?? (ids.max()! + 1),
        stableIDs: stable, rowsByStableID: order)
    XCTAssertTrue(result.isMapped)
    return result
}

final class MappedIdentityColumnsTests: XCTestCase {
    func testMappedRowsAreIndependentOfStableIDOrderAndSurviveUnlink() throws {
        let base = try mappedIdentityFixture([500, 2, UInt64.max - 1, 1000], nextID: .max)
        XCTAssertEqual(base.count, 4)
        XCTAssertEqual(Array(base.rowsByStableID), [1, 0, 3, 2])
        for row in 0..<base.count {
            XCTAssertEqual(base.baseRow(for: base.stable(atBaseRow: row)), UInt32(row))
        }
        for missing in [UInt64(0), 1, 3, 499, 501, UInt64.max] { XCTAssertNil(base.baseRow(for: missing)) }
    }

    func testMalformedMappedColumnsAreRejectedWithoutOwnedFallback() throws {
        XCTAssertThrowsError(try mappedIdentityFixture([9, 3], rows: [0, 1], nextID: 10))
        XCTAssertThrowsError(try mappedIdentityFixture([9, 3], rows: [0, 0], nextID: 10))
        XCTAssertThrowsError(try mappedIdentityFixture([9, 3], rows: [1, 2], nextID: 10))
        XCTAssertThrowsError(try mappedIdentityFixture([9, 3], rows: [1], nextID: 10))
        XCTAssertThrowsError(try mappedIdentityFixture([1, 2], nextID: 2))
        XCTAssertThrowsError(try mappedIdentityFixture([UInt64.max], nextID: .max))
    }

    func testRejectsInvalidPermutationAllocationRangeAndCounts() throws {
        func decode(_ ids: [UInt64], _ rows: [UInt32], _ nextID: UInt64) throws -> MappedIdentityColumns {
            try MappedIdentityColumns(token: SnapshotToken(), session: UUID(), nextID: nextID,
                stableIDs: ImmutableColumn(ids), rowsByStableID: ImmutableColumn(rows))
        }
        XCTAssertThrowsError(try decode([1, 2], [0], 3))
        XCTAssertThrowsError(try decode([1, 2], [0, 2], 3))
        XCTAssertThrowsError(try decode([1, 2], [0, 0], 3))
        XCTAssertThrowsError(try decode([1, 2], [1, 0], 3))
        XCTAssertThrowsError(try decode([2, 2], [0, 1], 3))
        XCTAssertThrowsError(try decode([0], [0], 3))
        XCTAssertThrowsError(try decode([3], [0], 3))
        XCTAssertThrowsError(try decode([UInt64.max], [0], .max))
        XCTAssertThrowsError(try decode([], [], 0))
        XCTAssertEqual(try decode([], [], 1).count, 0)
        XCTAssertEqual(try decode([UInt64.max - 1], [0], .max).baseRow(for: .max - 1), 0)
    }
}

final class IdentityBindingsTests: XCTestCase {
    private func check(_ bindings: IdentityBindings, _ expected: [UInt32: UInt64],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(bindings.count, expected.count, file: file, line: line)
        var ordered: [UInt64] = [], seen: [UInt32: UInt64] = [:]
        try bindings.forEachStable { stable, local in
            ordered.append(stable)
            XCTAssertNil(seen.updateValue(stable, forKey: local), file: file, line: line)
            XCTAssertEqual(bindings.stable(at: local), stable, file: file, line: line)
            XCTAssertEqual(bindings.local(for: stable), local, file: file, line: line)
            XCTAssertTrue(bindings.matches(local: local, stable: stable), file: file, line: line)
            XCTAssertFalse(bindings.matches(local: local, stable: 0), file: file, line: line)
            XCTAssertFalse(bindings.matches(local: local + 1, stable: stable), file: file, line: line)
        }
        XCTAssertEqual(seen, expected, file: file, line: line)
        XCTAssertEqual(ordered, expected.values.sorted(), file: file, line: line)
    }

    func testEmptyOwnedAndEmptyBaseSupportNewBindingsAndReleaseThem() throws {
        let emptyBase = try MappedIdentityColumns(token: SnapshotToken(), session: UUID(), nextID: 1,
            stableIDs: ImmutableColumn<UInt64>([]), rowsByStableID: ImmutableColumn<UInt32>([]))
        for initial in [IdentityBindings(lineage: UUID()), IdentityBindings(base: emptyBase, lineage: UUID())] {
            var bindings = initial
            try check(bindings, [:])
            try bindings.bind(local: 500, stable: 1)
            let held = bindings
            try check(bindings, [500: 1])
            try bindings.unbind(local: 500, expectedStable: 1)
            try check(bindings, [:])
            try check(held, [500: 1])
            XCTAssertEqual(bindings.allocatedLocalPages, 0)
            XCTAssertEqual(bindings.allocatedReversePages, 0)
        }
    }

    func testMappedInitializationOwnsNoIdentityPages() throws {
        let ids = (0..<1024).map { UInt64(($0 * 37) % 1024 + 1) * 1009 }
        let base = try mappedIdentityFixture(ids), lineage = UUID()
        let bindings = IdentityBindings(base: base, lineage: lineage)
        XCTAssertEqual(bindings.lineage, lineage)
        XCTAssertEqual(bindings.mappedBaseRows, 1024)
        XCTAssertEqual(bindings.allocatedLocalPages, 0)
        XCTAssertEqual(bindings.localOverlayValueBytes, 0)
        XCTAssertEqual(bindings.reverseOverrideCount, 0)
        XCTAssertEqual(bindings.allocatedReversePages, 0)
        try check(bindings, Dictionary(uniqueKeysWithValues: ids.enumerated().map { (UInt32($0.offset + 1), $0.element) }))
    }

    func testDeletionAndRecycledLocalCannotResurrectBaseIdentity() throws {
        var bindings = IdentityBindings(base: try mappedIdentityFixture([50, 10, 90]), lineage: UUID())
        let old = bindings
        try bindings.unbind(local: 1, expectedStable: 50)
        XCTAssertNil(bindings.local(for: 50)); XCTAssertNil(bindings.stable(at: 1))
        let deleted = bindings
        try bindings.bind(local: 1, stable: 100)
        XCTAssertNil(bindings.local(for: 50)); XCTAssertEqual(bindings.local(for: 100), 1)
        XCTAssertEqual(bindings.allocatedLocalPages, 1)
        XCTAssertEqual(bindings.localOverlayValueBytes, 2048)
        XCTAssertEqual(bindings.reverseOverrideCount, 1)
        try check(old, [1: 50, 2: 10, 3: 90])
        try check(deleted, [2: 10, 3: 90])
        try check(bindings, [1: 100, 2: 10, 3: 90])
    }

    func testMoveBackToBaseReleasesBothOverlayPagesAndReverseEntry() throws {
        var bindings = IdentityBindings(base: try mappedIdentityFixture([10, 20, 30]), lineage: UUID())
        let original = bindings
        try bindings.unbind(local: 2, expectedStable: 20)
        try bindings.bind(local: 700, stable: 20)
        let moved = bindings
        XCTAssertEqual(bindings.allocatedLocalPages, 2)
        XCTAssertEqual(bindings.reverseOverrideCount, 1)
        XCTAssertEqual(bindings.local(for: 20), 700)
        try bindings.unbind(local: 700, expectedStable: 20)
        try bindings.bind(local: 2, stable: 20)
        XCTAssertEqual(bindings.allocatedLocalPages, 0)
        XCTAssertEqual(bindings.localOverlayValueBytes, 0)
        XCTAssertEqual(bindings.reverseOverrideCount, 0)
        XCTAssertEqual(bindings.allocatedReversePages, 0)
        try check(bindings, [1: 10, 2: 20, 3: 30])
        try check(original, [1: 10, 2: 20, 3: 30])
        try check(moved, [1: 10, 700: 20, 3: 30])
    }

    func testSortedTraversalMergesOverridesMovesAndBaseTombstones() throws {
        var bindings = IdentityBindings(base: try mappedIdentityFixture([60, 20, 80, 40]), lineage: UUID())
        try bindings.unbind(local: 2, expectedStable: 20)
        try bindings.unbind(local: 1, expectedStable: 60)
        try bindings.bind(local: 700, stable: 60)
        try bindings.bind(local: 1, stable: 10)
        try bindings.bind(local: 2, stable: 100)
        try check(bindings, [1: 10, 2: 100, 3: 80, 4: 40, 700: 60])
        enum Failure: Error { case requested }
        var visited = 0
        XCTAssertThrowsError(try bindings.forEachStable { _, _ in visited += 1; throw Failure.requested })
        XCTAssertEqual(visited, 1)
        try check(bindings, [1: 10, 2: 100, 3: 80, 4: 40, 700: 60])
    }

    func testHugeStableHolesAndLargestLocalUseOnlyTouchedPages() throws {
        var bindings = IdentityBindings(base: try mappedIdentityFixture([UInt64.max - 2, 1], nextID: .max), lineage: UUID())
        try bindings.bind(local: UInt32.max - 1, stable: UInt64.max - 1)
        XCTAssertEqual(bindings.allocatedLocalPages, 1)
        XCTAssertEqual(bindings.allocatedReversePages, 1)
        XCTAssertEqual(bindings.denseReversePages, 0)
        try check(bindings, [1: UInt64.max - 2, 2: 1, UInt32.max - 1: UInt64.max - 1])
        try bindings.unbind(local: UInt32.max - 1, expectedStable: UInt64.max - 1)
        XCTAssertEqual(bindings.allocatedLocalPages, 0)
        XCTAssertEqual(bindings.allocatedReversePages, 0)
    }

    func testRejectedMutationsLeaveMappedGenerationUntouched() throws {
        var bindings = IdentityBindings(base: try mappedIdentityFixture([50, 10]), lineage: UUID())
        XCTAssertThrowsError(try bindings.bind(local: 1, stable: 80))
        XCTAssertThrowsError(try bindings.bind(local: 3, stable: 50))
        XCTAssertThrowsError(try bindings.bind(local: 0, stable: 80))
        XCTAssertThrowsError(try bindings.bind(local: .max, stable: 80))
        XCTAssertThrowsError(try bindings.bind(local: 3, stable: 0))
        XCTAssertThrowsError(try bindings.unbind(local: 1, expectedStable: 10))
        XCTAssertThrowsError(try bindings.unbind(local: 3, expectedStable: 50))
        XCTAssertThrowsError(try bindings.unbind(local: 0, expectedStable: 0))
        XCTAssertEqual(bindings.allocatedLocalPages, 0)
        XCTAssertEqual(bindings.reverseOverrideCount, 0)
        try check(bindings, [1: 50, 2: 10])
    }

    func testValidatedLegacyMapsStayOwnedAndCOWWithoutRebindingPaths() throws {
        var local = PagedIdentityMap(), stable = PagedIdentityMap()
        for id in UInt64(1)...300 { local[id] = id << 40; stable[id << 40] = id }
        let lineage = UUID()
        var bindings = try IdentityBindings(validatedLocal: local, validatedStable: stable, lineage: lineage)
        XCTAssertEqual(bindings.lineage, lineage)
        XCTAssertEqual(bindings.mappedBaseRows, 0)
        XCTAssertEqual(bindings.allocatedLocalPages, local.allocatedPages)
        let old = bindings
        try bindings.unbind(local: 100, expectedStable: UInt64(100) << 40)
        try bindings.bind(local: 100, stable: UInt64.max - 1)
        XCTAssertEqual(local[100], UInt64(100) << 40)
        XCTAssertEqual(stable[UInt64(100) << 40], 100)
        XCTAssertEqual(old.local(for: UInt64(100) << 40), 100)
        var reference = Dictionary(uniqueKeysWithValues: (UInt32(1)...300).map { ($0, UInt64($0) << 40) })
        try check(old, reference)
        reference[100] = UInt64.max - 1
        try check(bindings, reference)
        stable[UInt64(300) << 40] = nil
        XCTAssertThrowsError(try IdentityBindings(validatedLocal: local, validatedStable: stable, lineage: lineage))
    }

    func testRepeatedSparseAndDenseChangesMatchReferenceWithRetainedGenerations() throws {
        let base = try mappedIdentityFixture((UInt64(1)...600).map { $0 * 7 })
        var bindings = IdentityBindings(base: base, lineage: UUID())
        var expected = Dictionary(uniqueKeysWithValues: (UInt32(1)...600).map { ($0, UInt64($0) * 7) })
        var held: [(IdentityBindings, [UInt32: UInt64])] = []
        var random: UInt64 = 91, nextID: UInt64 = 10_000
        for step in 0..<8000 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            let local = UInt32(random >> 32 & 1023) + 1
            if let old = expected.removeValue(forKey: local) { try bindings.unbind(local: local, expectedStable: old) }
            if random & 3 != 0 {
                try bindings.bind(local: local, stable: nextID); expected[local] = nextID; nextID += 1
            }
            if step % 1000 == 0 { held.append((bindings, expected)) }
        }
        held.append((bindings, expected))
        for (copy, reference) in held { try check(copy, reference) }
        // Complete deletion frees positive reverse entries. Base tombstone
        // pages remain bounded by the base/peak local coordinate range.
        for (local, stable) in expected { try bindings.unbind(local: local, expectedStable: stable) }
        XCTAssertEqual(bindings.count, 0)
        XCTAssertEqual(bindings.reverseOverrideCount, 0)
        XCTAssertEqual(bindings.allocatedReversePages, 0)
        XCTAssertLessThanOrEqual(bindings.allocatedLocalPages, 3)
        try check(bindings, [:])
    }
}
