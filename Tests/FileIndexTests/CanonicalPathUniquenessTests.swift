import XCTest
import Foundation
@testable import FileIndex

final class CanonicalPathUniquenessTests: XCTestCase {
    private func compare(_ paths: [String], hash: ((String) -> UInt64)? = nil) throws {
        let packed: CanonicalPathUniqueness
        if let hash { packed = try CanonicalPathUniqueness(expectedCount: paths.count, hash: hash) }
        else { packed = try CanonicalPathUniqueness(expectedCount: paths.count) }
        var reference = Set<String>()
        for i in paths.indices {
            XCTAssertEqual(try packed.insert(paths[i], ordinal: i) { paths[$0] }, reference.insert(paths[i]).inserted,
                           "ordinal=\(i)")
        }
    }
    func testCanonicalAliasesAndHashCollisionsMatchOriginalSet() throws {
        let paths = ["/x/é", "/x/e\u{301}", "/x/中文", "/x/中文", "/x/a", "/x/b",
                     "/x/\u{301}字", "/other/é", "/other/e\u{301}"]
        try compare(paths)
        try compare(paths, hash: { _ in 0 })
        try compare(paths, hash: { _ in .max })
    }
    func testDenseBoundaryDuplicateAndReconstructionUsesOriginalOrdinal() throws {
        var paths = (0..<10_000).map { "/fixture/very-long-parent/文件-\($0).txt" }
        paths.append(paths[0]); paths.append(paths[4096]); paths.append(paths[9999])
        try compare(paths)
        try compare(Array(paths.prefix(100)) + [paths[31]], hash: { _ in 7 })
        let packed = try CanonicalPathUniqueness(expectedCount: paths.count)
        XCTAssertLessThan(packed.logicalStorageBytes, paths.count * 24)
    }
    func testInvalidCountOrdinalAndExhaustionFailClosed() throws {
        XCTAssertThrowsError(try CanonicalPathUniqueness(expectedCount: -1))
        XCTAssertThrowsError(try CanonicalPathUniqueness(expectedCount: Int.max))
        let packed = try CanonicalPathUniqueness(expectedCount: 0)
        XCTAssertThrowsError(try packed.insert("a", ordinal: -1) { _ in "" })
        XCTAssertThrowsError(try packed.insert("a", ordinal: Int(UInt32.max)) { _ in "" })
        for i in 0..<7 { XCTAssertTrue(try packed.insert("p-\(i)", ordinal: i) { "p-\($0)" }) }
        XCTAssertThrowsError(try packed.insert("overflow", ordinal: 8) { "p-\($0)" })
    }
    func testFingerprintCollisionsStillCompareCanonicalPaths() throws {
        // Same fingerprint and initial bucket; discarded low hash bits differ.
        let paths = ["/x/a", "/x/b", "/x/é", "/x/e\u{301}", "/x/b"]
        let hashes: [String: UInt64] = ["/x/a": 0x12345678_00000000,
            "/x/b": 0x12345678_00000100, "/x/é": 0x12345678_00000200]
        try compare(paths, hash: { hashes[$0]! })
    }
    func testZeroFingerprintAndLargestEncodableOrdinal() throws {
        let packed = try CanonicalPathUniqueness(expectedCount: 2, hash: { _ in 0 })
        let last = Int(UInt32.max) - 1
        XCTAssertTrue(try packed.insert("/first", ordinal: 0) { _ in
            XCTFail("An empty slot must not reconstruct a path"); return ""
        })
        XCTAssertTrue(try packed.insert("/last", ordinal: last) { ordinal in
            XCTAssertEqual(ordinal, 0); return "/first"
        })
        var reconstructed: [Int] = []
        XCTAssertFalse(try packed.insert("/last", ordinal: 4) { ordinal in
            reconstructed.append(ordinal); return ordinal == 0 ? "/first" : "/last"
        })
        XCTAssertEqual(reconstructed, [0, last])
        XCTAssertThrowsError(try packed.insert("/invalid", ordinal: Int(UInt32.max)) { _ in "" })
    }
    func testStorageUsesOneEightByteWordPerSlot() throws {
        XCTAssertEqual(try CanonicalPathUniqueness(expectedCount: 0).logicalStorageBytes, 8 * 8)
        XCTAssertEqual(try CanonicalPathUniqueness(expectedCount: 6).logicalStorageBytes, 8 * 8)
        XCTAssertEqual(try CanonicalPathUniqueness(expectedCount: 7).logicalStorageBytes, 16 * 8)
        XCTAssertEqual(try CanonicalPathUniqueness(expectedCount: 1_365_015).logicalStorageBytes,
                       2_097_152 * 8)
    }
}
