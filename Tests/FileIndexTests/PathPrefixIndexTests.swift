import XCTest
@testable import FileIndex

final class PathPrefixIndexTests: XCTestCase {
    private func oracleConflict(_ path: String, _ endpoints: [String]) -> Bool {
        endpoints.contains { inside(path, $0) || inside($0, path) }
    }

    private func verify(_ inputs: [String], probes: [String]) {
        var index = PathPrefixIndex(), accepted: [String] = []
        for path in inputs {
            let conflict = oracleConflict(path, accepted)
            XCTAssertEqual(index.conflicts(with: path), conflict, path)
            if !conflict {
                index.insert(path, ordinal: accepted.count)
                accepted.append(path)
            }
            for probe in probes {
                XCTAssertEqual(index.conflicts(with: probe), oracleConflict(probe, accepted), probe)
                XCTAssertEqual(index.firstAncestor(of: probe), accepted.firstIndex { inside(probe, $0) }, probe)
            }
        }
    }

    func testAbsoluteRelativeBoundariesAliasesAndLeadingCombiningScalars() {
        let spellings = ["a", "a.b", "aa", "A", "é", "e\u{301}", "\u{301}leading", "文件😀", "K", "K"]
        for prefix in ["", "/", "/scope/"] {
            let roots = spellings.map { prefix + $0 }
            let descendants = roots.flatMap { [$0 + "/leaf", $0 + "/\u{301}leaf", $0 + "/é/child"] }
            verify(roots + descendants + Array(roots.reversed()), probes: roots + descendants + [prefix + "missing", "/"])
            verify(Array(descendants.reversed()) + Array(roots.reversed()), probes: roots + descendants)
        }
        verify(["/", "relative", "", "/root", "other/leaf"],
            probes: ["", "/", "/root", "/root/a", "relative", "relative/a", "other", "other/leaf"])
    }

    func testCanonicalCoarsePrefixNeverSkipsTheFinalInsideCheck() {
        // Keep the platform's exact existing predicate as the reference. A
        // leading combining scalar can change Character-prefix behavior.
        let paths = ["/é/\u{301}a", "/e\u{301}", "/e\u{301}/\u{301}b", "/é/ordinary",
            "/e\u{301}/ordinary/child", "/K/\u{301}file", "/K", "/K/ordinary"]
        verify(paths, probes: paths + ["/é", "/é/\u{301}b", "/e\u{301}/ordinary", "/K", "/K/\u{301}file"])
        verify(Array(paths.reversed()), probes: paths)
    }

    func testContainingEndpointUsesOriginalSelectionOrderAndCopiesAreIndependent() {
        var index = PathPrefixIndex()
        index.insert("/scope/a/deep", ordinal: 7)
        index.insert("/scope/a", ordinal: 2)
        index.insert("/scope", ordinal: 9)
        XCTAssertEqual(index.firstAncestor(of: "/scope/a/deep/leaf"), 2)
        XCTAssertEqual(index.firstAncestor(of: "/scope/a.b"), 9)
        let held = index
        index.insert("/different", ordinal: 1)
        XCTAssertNil(held.firstAncestor(of: "/different/file"))
        XCTAssertEqual(index.firstAncestor(of: "/different/file"), 1)
    }

    func testSeededMixedPathsMatchArrayReferenceDuringSelection() {
        let names = ["a", "a.b", "aa", "A", "é", "e\u{301}", "K", "K", "\u{301}mark", "报告😀", "12", "012"]
        var state: UInt64 = 0x49d5c03a711
        func random(_ maximum: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(maximum))
        }
        var paths: [String] = []
        for _ in 0..<1500 {
            let root = random(2) == 0 ? "/" : ""
            paths.append(root + (0..<(random(5) + 1)).map { _ in names[random(names.count)] }.joined(separator: "/"))
        }
        verify(paths, probes: Array(paths.prefix(32)) + ["/missing", "relative/missing"])
    }
}
