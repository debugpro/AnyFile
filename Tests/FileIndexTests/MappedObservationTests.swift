import XCTest
import SearchCore
@testable import FileIndex

final class MappedObservationTests: XCTestCase {
    private func bytes(_ count: Int) -> (metadata: [UInt8], observations: [UInt8]) {
        var metadata = BinaryWriter(), observations = BinaryWriter()
        for row in 0..<count {
            metadata.integer(UInt64(7)); metadata.integer(UInt64(row + 1)); metadata.integer(UInt64(row * 2))
            metadata.integer(Int64(-5)); metadata.integer(UInt32(123)); metadata.integer(UInt32(0o100644))
            observations.integer(Int64.min + Int64(row)); observations.integer(UInt32(999_999_999))
            observations.integer(UInt32.max); observations.integer(UInt16.max); observations.integer(UInt8(1))
            for _ in 0..<5 { observations.integer(UInt8(0)) }
        }
        return (Array(metadata.data), Array(observations.data))
    }
    private func mapped(_ count: Int) throws -> MappedEntryRecords {
        let fields = bytes(count), data = Data(fields.metadata + fields.observations + Array(repeating: UInt8(3), count: count))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let mapping = try ReadOnlyMapping(url: url, expectedBytes: data.count)
        let column = mapping.bytes
        return try MappedEntryRecords(metadata: column.slice(0..<count * 40),
            kinds: column.slice(count * 64..<count * 65), observations: column.slice(count * 40..<count * 64))
    }
    func testMappedObservationInheritanceExplicitNilAndOldCopy() throws {
        let base = try mapped(800)
        XCTAssertTrue(base.observationBytes!.isMapped)
        var store = EntryRecordStore(base: base)
        let initial = store
        XCTAssertEqual(store.storageBytes, 0)
        let slots = [0, 63, 64, 127, 128, 191, 192, 255]
        for slot in slots { store.setObservation(nil, at: UInt32(256 + slot)) }
        let cleared = store
        for row in 0..<256 {
            let id = UInt32(256 + row)
            XCTAssertNotNil(initial.entry(id)?.observation)
            if slots.contains(row) { XCTAssertNil(store.entry(id)?.observation) }
            else { XCTAssertEqual(store.entry(id)?.observation, base.entry(at: Int(id) - 1).observation) }
            XCTAssertEqual(store.page(1)?.metadata(at: row), base.entry(at: Int(id) - 1).metadata)
        }
        for slot in slots {
            let id = UInt32(256 + slot)
            store.setObservation(base.entry(at: Int(id) - 1).observation, at: id)
        }
        XCTAssertEqual(store.storageBytes, 0, "restoring inherited values releases the override array")
        for slot in slots {
            XCTAssertNotNil(store.entry(UInt32(256 + slot))?.observation)
            XCTAssertNil(cleared.entry(UInt32(256 + slot))?.observation)
        }
        let old = try XCTUnwrap(base.entry(at: 256).observation)
        XCTAssertEqual(old.object.birthSeconds, Int64.min + 256)
        XCTAssertEqual(old.object.birthNanoseconds, 999_999_999)
        XCTAssertEqual(old.object.generation, .max); XCTAssertEqual(old.links, .max)
    }
    func testDenseMaterializationKeepsInheritedAndClearedObservations() throws {
        let base = try mapped(800)
        var store = EntryRecordStore(base: base)
        store.setObservation(nil, at: 500)
        let held = store
        for id in UInt32(256)..<385 {
            var entry = base.entry(at: Int(id) - 1)
            entry.observation = nil
            store.set(entry, at: id)
        }
        XCTAssertEqual(store.mappedRowCount, 800 - 256)
        for id in UInt32(256)..<512 {
            if id < 385 || id == 500 { XCTAssertNil(store.entry(id)?.observation) }
            else { XCTAssertEqual(store.entry(id)?.observation, base.entry(at: Int(id) - 1).observation) }
        }
        XCTAssertNotNil(held.entry(257)?.observation); XCTAssertNil(held.entry(500)?.observation)
        store.set(nil, at: 257)
        store.set(TreeEntry(kind: 3, metadata: base.entry(at: 256).metadata), at: 257)
        XCTAssertNil(store.entry(257)?.observation, "a reused slot cannot inherit the old object's birth data")
        let page = try XCTUnwrap(store.page(1))
        page.withMetadata { at in
            for row in 0..<256 { XCTAssertEqual(at(row), page[row].metadata) }
        }
    }
    func testPackedOverridesPreservePermutationReplacementAndHeldPages() throws {
        let base = try mapped(800)
        var store = EntryRecordStore(base: base)
        let initial = store
        var expected = (255..<511).map { base.entry(at: $0) }
        // Multiplication by an odd number permutes all 256 slots, crossing every
        // bitmap word in both directions rather than only appending overrides.
        let slots = (0..<128).map { ($0 * 73) & 255 }
        for slot in slots.reversed() {
            let entry = TreeEntry(kind: 7, metadata: expected[slot].metadata)
            expected[slot] = entry
            store.set(entry, at: UInt32(256 + slot))
        }
        XCTAssertEqual(store.mappedRowCount, 800 - 128)
        XCTAssertEqual(store.storageBytes, 128 * MemoryLayout<TreeEntry>.stride)
        let held = store
        for slot in slots {
            let id = UInt32(256 + slot)
            store.setObservation(base.entry(at: Int(id) - 1).observation, at: id)
            expected[slot].observation = base.entry(at: Int(id) - 1).observation
        }
        XCTAssertEqual(store.mappedRowCount, 800 - 128, "Replacing existing slots does not grow the overlay")
        let newSlot = try XCTUnwrap((0..<256).first { !slots.contains($0) })
        store.set(nil, at: UInt32(256 + newSlot))
        XCTAssertEqual(store.mappedRowCount, 800 - 129, "A tombstone does not force real record materialization")
        // Reuse the removed slot, now forcing materialization; it must not inherit the
        // previous object's observation or corrupt adjacent packed entries.
        expected[newSlot].observation = nil
        store.set(expected[newSlot], at: UInt32(256 + newSlot))
        XCTAssertEqual(store.mappedRowCount, 800 - 256)
        let page = try XCTUnwrap(store.page(1))
        page.withMetadata { at in
            for slot in 0..<256 {
                XCTAssertEqual(page[slot], expected[slot])
                XCTAssertEqual(at(slot), expected[slot].metadata)
                XCTAssertEqual(initial.entry(UInt32(256 + slot)), base.entry(at: 255 + slot))
                if slots.contains(slot) { XCTAssertNil(held.entry(UInt32(256 + slot))?.observation) }
                else { XCTAssertEqual(held.entry(UInt32(256 + slot)), base.entry(at: 255 + slot)) }
            }
        }
    }
    func testPackedRanksExcludeVirtualRootAndRowsBeyondPartialBasePage() throws {
        let base = try mapped(300)
        var store = EntryRecordStore(base: base)
        let entry = base.entry(at: 0)
        // Node 0 is the virtual root; node 301 is outside the mapped base but
        // shares its final page. Neither may reduce mapped-row accounting.
        store.set(entry, at: 0)
        store.set(entry, at: 301)
        store.set(entry, at: 511)
        XCTAssertEqual(store.mappedRowCount, 300)
        for id: UInt32 in [300, 256, 1, 255, 64, 65, 128, 129, 192, 193] {
            store.set(nil, at: id)
        }
        XCTAssertEqual(store.mappedRowCount, 290)
        XCTAssertEqual(store.page(0)?.mappedRowCount, 247)
        XCTAssertEqual(store.page(1)?.mappedRowCount, 43)
        for number: UInt32 in [0, 1] {
            let page = try XCTUnwrap(store.page(number))
            page.withMetadata { at in
                for row in 0..<256 { XCTAssertEqual(at(row), page[row].metadata) }
            }
        }
        XCTAssertEqual(store.entry(511), entry)
    }
    func testInvalidObservationColumnsRejectInsteadOfTrapping() throws {
        let fields = bytes(2)
        func decode(_ observations: [UInt8], metadata: [UInt8]? = nil) throws -> MappedEntryRecords {
            try MappedEntryRecords(metadata: ImmutableColumn(metadata ?? fields.metadata), kinds: ImmutableColumn([3, 3]),
                observations: ImmutableColumn(observations))
        }
        XCTAssertThrowsError(try decode(Array(fields.observations.dropLast())))
        XCTAssertThrowsError(try decode(fields.observations, metadata: Array(fields.metadata.dropLast())))
        for index in [18, 19, 23, 42, 43, 47] {
            var value = fields.observations; value[index] = 2
            XCTAssertThrowsError(try decode(value))
        }
        var absent = fields.observations; absent[18] = 0
        XCTAssertThrowsError(try decode(absent), "absent rows have a canonical all-zero representation")
        absent.replaceSubrange(0..<24, with: repeatElement(UInt8(0), count: 24))
        XCTAssertNil(try decode(absent).entry(at: 0).observation)
        var invalidNanos = fields.observations
        var nanos = UInt32(1_000_000_000).littleEndian
        withUnsafeBytes(of: &nanos) { invalidNanos.replaceSubrange(8..<12, with: $0) }
        XCTAssertThrowsError(try decode(invalidNanos))
    }
    func testDeviceProjectionSharesRecordsAndDoesNotTranslateNewWritesTwice() throws {
        let base = try mapped(800)
        var source = EntryRecordStore(base: base)
        source.setObservation(nil, at: 500)
        var changed = base.entry(at: 255); changed.observation = nil
        source.set(changed, at: 256)
        let original = source, devices = try DeviceNumberTranslation([7: 9, 9: 7])
        source.remapDevices(devices)
        let projected = source
        XCTAssertEqual(source.mappedRowCount, original.mappedRowCount)
        XCTAssertEqual(source.storageBytes, original.storageBytes, "Projection does not materialize per-row values")
        for id in UInt32(1)...800 {
            let prior = try XCTUnwrap(original.entry(id)), current = try XCTUnwrap(source.entry(id))
            XCTAssertEqual(current.metadata, devices.metadata(prior.metadata))
            XCTAssertEqual(current.observation?.object.device, prior.observation == nil ? nil : 9)
            XCTAssertEqual(current.observation?.object.birthSeconds, prior.observation?.object.birthSeconds)
        }
        for id in UInt32(256)..<385 {
            let current = try XCTUnwrap(source.entry(id))
            source.set(current, at: id) // 129 writes materialize only this page.
        }
        source.setObservation(nil, at: 600)
        XCTAssertNil(source.entry(600)?.observation)
        XCTAssertNotNil(projected.entry(600)?.observation)
        for id in UInt32(1)...800 {
            XCTAssertEqual(source.entry(id)?.metadata.device, 9, "New writes already use current device numbers")
            XCTAssertEqual(original.entry(id)?.metadata.device, 7)
        }
        for number in UInt32(0)...3 {
            let page = try XCTUnwrap(source.page(number))
            page.withMetadata { at in
                for row in 0..<256 { XCTAssertEqual(at(row), page[row].metadata) }
            }
        }
    }
}
