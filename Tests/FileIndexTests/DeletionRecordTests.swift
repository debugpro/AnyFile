import XCTest
import SearchCore
@testable import FileIndex

final class DeletionRecordTests: XCTestCase {
    private let empty = TreeEntry(kind: 0, metadata: EntryMetadata(device: 0, inode: 0, size: 0,
        modificationSeconds: 0, modificationNanoseconds: 0, mode: 0))

    private func observation(for entry: TreeEntry, nonce: Int) -> EntryObservation {
        let m = entry.metadata
        return EntryObservation(object: ObjectObservation(device: m.device, inode: m.inode,
            birthSeconds: Int64(nonce) - 1000, birthNanoseconds: 999_999_999,
            generation: UInt32(nonce), type: m.mode & 0o170000), links: .max)
    }

    private func mapped() throws -> MappedEntryRecords {
        let count = 800
        var metadata = BinaryWriter(), observations = BinaryWriter()
        for row in 0..<count {
            metadata.integer(UInt64(7)); metadata.integer(UInt64(row + 1)); metadata.integer(UInt64(row * 5))
            metadata.integer(Int64(row) - 400); metadata.integer(UInt32(row)); metadata.integer(UInt32(0o100644))
            observations.integer(Int64.min + Int64(row)); observations.integer(UInt32(999_999_999))
            observations.integer(UInt32.max); observations.integer(UInt16.max); observations.integer(UInt8(1))
            for _ in 0..<5 { observations.integer(UInt8(0)) }
        }
        let data = metadata.data + observations.data + Data(repeating: 3, count: count)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-deletion-" + UUID().uuidString)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = try ReadOnlyMapping(url: file, expectedBytes: data.count).bytes
        return try MappedEntryRecords(metadata: bytes.slice(0..<count * 40),
            kinds: bytes.slice(count * 64..<count * 65), observations: bytes.slice(count * 40..<count * 64))
    }

    private func verify(_ store: EntryRecordStore, _ expected: [TreeEntry],
                        file: StaticString = #filePath, line: UInt = #line) throws {
        for number in UInt32(0)..<UInt32(expected.count / 256) {
            let page = try XCTUnwrap(store.page(number), file: file, line: line)
            for row in 0..<256 {
                let value = expected[Int(number) * 256 + row]
                XCTAssertEqual(page[row], value, file: file, line: line)
                // TreeEntry equality intentionally excludes birth/link observations.
                XCTAssertEqual(page[row].observation, value.observation, file: file, line: line)
                XCTAssertEqual(page.metadata(at: row), value.metadata, file: file, line: line)
                XCTAssertEqual(page.sortKey(at: row, as: SizeSortKey.self), SizeSortKey(metadata: value.metadata), file: file, line: line)
                XCTAssertEqual(page.sortKey(at: row, as: ModificationKey.self), ModificationKey(metadata: value.metadata), file: file, line: line)
            }
            page.withMetadata { at in
                for row in 0..<256 { XCTAssertEqual(at(row), expected[Int(number) * 256 + row].metadata, file: file, line: line) }
            }
            page.withSortKeys(SizeSortKey.self) { at in
                for row in 0..<256 { XCTAssertEqual(at(row), SizeSortKey(metadata: expected[Int(number) * 256 + row].metadata), file: file, line: line) }
            }
            page.withSortKeys(ModificationKey.self) { at in
                for row in 0..<256 { XCTAssertEqual(at(row), ModificationKey(metadata: expected[Int(number) * 256 + row].metadata), file: file, line: line) }
            }
        }
    }

    func testAllMappedRowsInPageDeleteWithoutRecordPayloadOrDenseFallback() throws {
        let base = try mapped()
        var store = EntryRecordStore(base: base)
        let held = store
        // First replace half the page, including observation overrides; deleting
        // them must remove ranked payloads without corrupting the remaining ranks.
        for slot in 0..<128 {
            let id = UInt32(256 + ((slot * 73) & 255))
            store.set(base.entry(at: 0), at: id)
            store.setObservation(nil, at: id)
        }
        XCTAssertEqual(store.storageBytes, 128 * MemoryLayout<TreeEntry>.stride)
        for slot in (0..<256).reversed() {
            let id = UInt32(256 + ((slot * 73) & 255))
            store.set(nil, at: id)
            store.set(nil, at: id) // Idempotent, including rank/count accounting.
            store.setObservation(nil, at: id)
        }
        XCTAssertEqual(store.storageBytes, 0)
        XCTAssertEqual(store.mappedRowCount, 800 - 256)
        for row in 0..<256 {
            XCTAssertEqual(store.page(1)?[row], empty)
            XCTAssertNil(store.page(1)?[row].observation)
            XCTAssertEqual(held.page(1)?[row], base.entry(at: 255 + row))
            XCTAssertEqual(held.page(1)?[row].observation, base.entry(at: 255 + row).observation)
        }
        // Dense materialization of other real edits must preserve tombstones.
        for slot in 0..<129 { store.set(base.entry(at: slot), at: UInt32(256 + slot)) }
        for slot in 0..<256 {
            XCTAssertEqual(store.page(1)?[slot], slot < 129 ? base.entry(at: slot) : empty)
        }
        XCTAssertEqual(store.mappedRowCount, 800 - 256)
    }

    func testDenseOwnedDeletedRecordsAndExplicitObservationHaveIndependentCopies() throws {
        let base = try mapped()
        var store = EntryRecordStore()
        var expected = (0..<256).map { base.entry(at: $0) }
        for row in 0..<256 { store.set(expected[row], at: UInt32(row)) }
        let held = store, before = expected
        for row in [0, 63, 64, 127, 128, 191, 192, 255] {
            store.set(nil, at: UInt32(row)); expected[row] = empty
        }
        let deleted = store, afterDelete = expected
        let observation = observation(for: empty, nonce: 17)
        store.setObservation(observation, at: 63); expected[63].observation = observation
        store.setObservation(nil, at: 64)
        store.set(base.entry(at: 700), at: 128); expected[128] = base.entry(at: 700)
        try verify(store, expected); try verify(held, before); try verify(deleted, afterDelete)
    }

    func testRandomOperationsAndDeviceProjectionMatchIndependentFullRecords() throws {
        let base = try mapped()
        var store = EntryRecordStore(base: base)
        var expected = (0..<1024).map { (1...800).contains($0) ? base.entry(at: $0 - 1) : empty }
        var reference = DeletionReferenceEntryRecordStore(base: base)
        let initial = store, initialExpected = expected
        var retained: [(EntryRecordStore, [TreeEntry])] = []
        var state: UInt64 = 0x7d091357
        func random() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32)
        }
        for iteration in 0..<1600 {
            let row = random() % 1024, action = random() % 5
            switch action {
            case 0, 1:
                store.set(nil, at: UInt32(row)); reference.set(nil, at: UInt32(row))
            case 2:
                let entry = base.entry(at: random() % 800)
                store.set(entry, at: UInt32(row)); reference.set(entry, at: UInt32(row))
            default:
                let observation = action == 3 ? nil : observation(for: expected[row], nonce: iteration)
                store.setObservation(observation, at: UInt32(row)); reference.setObservation(observation, at: UInt32(row))
            }
            // Untouched virtual-root/tail slots in a mapped page ignore an
            // observation-only write. Use the original implementation to keep
            // that existing behavior, including its subsequent COW/dense cases.
            expected[row] = try XCTUnwrap(reference.entry(UInt32(row)))
            if iteration == 600 {
                retained.append((store, expected))
                let devices = try DeviceNumberTranslation([0: 11, 7: 9, 9: 7, 11: 0])
                store.remapDevices(devices); reference.remapDevices(devices)
                expected = try (0..<1024).map { try XCTUnwrap(reference.entry(UInt32($0))) }
            }
            if iteration % 200 == 0 {
                try verify(store, expected)
                retained.append((store, expected))
            }
        }
        try verify(store, expected); try verify(initial, initialExpected)
        for (store, expected) in retained { try verify(store, expected) }
    }
}
