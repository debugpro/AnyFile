import XCTest
import SearchCore
@testable import FileIndex

final class ContiguousPageEntriesTests: XCTestCase {
    private func entry(_ id: UInt32) -> TreeEntry {
        TreeEntry(kind: 3, metadata: EntryMetadata(device: 1, inode: UInt64(id), size: UInt64(id) * 17,
            modificationSeconds: -Int64(id), modificationNanoseconds: id, mode: 0o100644))
    }
    func testArithmeticAddressesAcrossRecordBoundariesAndArbitraryBatchOrder() throws {
        var records = EntryRecordStore()
        for id in UInt32(1)...800 { records.set(entry(id), at: id) }
        for range in [0..<0, 0..<1, 254..<257, 255..<511, 256..<800] {
            var visited: [UInt32] = []
            let rows = try PageEntries(contiguousBaseRows: range, lineage: UUID()) { number in
                visited.append(number); return records.page(number)
            }
            XCTAssertEqual(rows.count, range.count)
            XCTAssertEqual(rows.storedAddressCount, 0)
            XCTAssertEqual(visited, rows.pageNumbers)
            XCTAssertEqual(Set(visited).count, visited.count)
            for local in 0..<rows.count {
                let node = UInt32(range.lowerBound + local + 1)
                XCTAssertEqual(rows.localNode(at: local), node)
                XCTAssertEqual(rows[local], entry(node))
                XCTAssertEqual(rows.metadata(at: local), entry(node).metadata)
            }
            let order = (0..<rows.count).reversed().map { UInt64(7) << 32 | UInt64($0) }
            var observed: [EntryMetadata] = []
            rows.forEachMetadata(order[...]) { _, value in observed.append(value) }
            XCTAssertEqual(observed, order.map { rows.metadata(at: Int($0 & 0xffffffff)) })
            if rows.count > 1 {
                let repeated = [UInt64(rows.count - 1), 0, UInt64(rows.count - 1), 1, 0]
                observed = []
                rows.forEachMetadata(repeated[...]) { _, value in observed.append(value) }
                XCTAssertEqual(observed, repeated.map { rows.metadata(at: Int($0)) })
                enum Stop: Error { case requested }
                var seen = 0
                XCTAssertThrowsError(try rows.forEachMetadata(repeated[...]) { _, _ in
                    seen += 1; if seen == 2 { throw Stop.requested }
                })
                XCTAssertEqual(seen, 2)
            }
        }
        XCTAssertThrowsError(try PageEntries(contiguousBaseRows: -1..<0, lineage: UUID(), recordPage: records.page))
        XCTAssertThrowsError(try PageEntries(contiguousBaseRows: 0..<Int(UInt32.max), lineage: UUID(), recordPage: records.page))
        XCTAssertThrowsError(try PageEntries(contiguousBaseRows: 0..<1, lineage: UUID()) { _ in nil })
    }

    func testSmallContiguousViewDoesNotRetainUnrelatedRecordPages() throws {
        final class WeakPage { weak var page: EntryRecordPage? }
        let unrelated = WeakPage()
        func make() throws -> PageEntries {
            var records = EntryRecordStore()
            for id in UInt32(1)...800 { records.set(entry(id), at: id) }
            unrelated.page = records.page(2)
            let rows = try PageEntries(contiguousBaseRows: 0..<2, lineage: UUID(), recordPage: records.page)
            records.set(entry(99), at: 1)
            XCTAssertEqual(rows[0], entry(1), "record COW must preserve a pinned old range")
            return rows
        }
        let rows = try make()
        XCTAssertNil(unrelated.page)
        XCTAssertEqual(rows[0], entry(1)); XCTAssertEqual(rows[1], entry(2))
    }
}
