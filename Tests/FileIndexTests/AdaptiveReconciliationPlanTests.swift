import XCTest
import Foundation
import SearchCore
@testable import FileIndex

final class AdaptiveReconciliationPlanTests: XCTestCase {
    private func fixture(_ count: Int) throws -> ScannedIndex {
        var names = SnapshotBuilder(), records: [EntryMetadata] = []
        for row in 0..<count {
            try names.append(name: "file-\(row).txt", kind: 3)
            records.append(EntryMetadata(device: 1, inode: UInt64(row + 1), size: 1,
                modificationSeconds: 1, modificationNanoseconds: 0, mode: 0o100644))
        }
        return ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: [UInt32](repeating: .max, count: count), metadata: records)
    }
    private func reference(_ source: ScannedIndex, present: Int, changed: Int) throws -> ReferencedScan {
        let tree = IncrementalTree(source, storage: "/storage")
        var builder = ReferencedScanBuilder(reference: tree.entries)
        for row in 0..<present {
            let old = source.metadata[row]
            let metadata = EntryMetadata(device: old.device, inode: old.inode, size: row < changed ? 2 : 1,
                modificationSeconds: old.modificationSeconds, modificationNanoseconds: old.modificationNanoseconds,
                mode: old.mode)
            try builder.append(name: source.search.name(at: row), parent: .max,
                               entry: TreeEntry(kind: 3, metadata: metadata))
        }
        return try builder.finish(summary: ScanSummary(root: source.root, startedAt: Date(), completedAt: Date(),
            coverage: ScanCoverage(), count: present, unreadablePaths: []))
    }
    func testUnchangedSparseDenseDeletionAndRoundingChooseExpectedRoute() throws {
        for count in [1, 127, 128, 129] {
            let source = try fixture(count), threshold = (count + 3) / 4
            XCTAssertFalse(ReconciliationDeltaBatch.prefersCoordinates(.full(source), previousCount: count))
            XCTAssertFalse(ReconciliationDeltaBatch.prefersCoordinates(.referenced(try reference(source,
                present: count, changed: 0)), previousCount: 0))
            for changed in Set([0, threshold - 1, threshold, count]) {
                let scan = try reference(source, present: count, changed: changed)
                XCTAssertEqual(ReconciliationDeltaBatch.prefersCoordinates(.referenced(scan), previousCount: count),
                               changed >= threshold, "count=\(count),changed=\(changed)")
            }
            let deleted = try reference(source, present: count - threshold, changed: 0)
            XCTAssertTrue(ReconciliationDeltaBatch.prefersCoordinates(.referenced(deleted), previousCount: count))
        }
    }
}
