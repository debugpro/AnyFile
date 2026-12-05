import XCTest
import SearchCore

final class PatternRefinementTests: XCTestCase {
    func testOnlyProvenSubsetsCanRefine() {
        let valid = [("", "*"), ("**", "张三"), ("张三", "*张三*.txt"), ("CAFÉ", "*Cafe\u{301}*.txt"),
                     (#"a\*b"#, #"a\*b*.txt"#), (#"a\?b"#, #"a\?b*.txt"#), ("foo*bar", "FOO**BAR")]
        for (before, after) in valid { XCTAssertTrue(FilenamePattern(after).isRefinement(of: FilenamePattern(before))) }
        let invalid = [("txt", ""), ("foo?bar", "*foo*bar"), ("foo*.txt", "*foo*.txt"),
                       ("café", "cafe"), ("张三", "?三*"), (#"a\*b"#, "a*b")]
        for (before, after) in invalid { XCTAssertFalse(FilenamePattern(after).isRefinement(of: FilenamePattern(before))) }
    }

    func testBorrowedLiteralMatchingAgreesWithProductionSearchIncludingUnicodeScalars() throws {
        let names = ["张三.txt", "Cafe\u{301}.txt", "😀记录.txt", "a*b.txt", "a?b.txt", "", "aaaaab", "x\u{301}", "prefix"]
        var builder = SnapshotBuilder()
        for name in names { try builder.append(name: name) }
        let snapshot = builder.finish()
        for query in ["", "张", "三.txt", "CAFÉ", "😀", #"a\*b"#, #"a\?b"#, "aaaaac", "\u{301}", "prefixlonger", "\0"] {
            let pattern = FilenamePattern(query)
            let production = try CompactSearchEngine().search(SearchRequest(literal: pattern.candidate, topK: 0), snapshot: snapshot)
            for row in names.indices {
                XCTAssertEqual(pattern.matches(snapshot: snapshot, row: row), production.contains(entryID: UInt64(row + 1)), "\(query) / \(names[row])")
            }
        }
    }
}
