import XCTest
import SearchCore

final class FilenamePatternTests: XCTestCase {
    func testLiteralWildcardUnicodeAndEscapes() throws {
        let cases: [(String, String, Bool)] = [
            ("*张三*.txt", "关于张三的记录.TXT", true), ("*张三*.txt", "张三.txt.bak", false),
            ("*张三*.txt", "张三.docx", false), ("张三", "关于张三的记录.txt", true),
            ("张三*.txt", "关于张三.txt", false), ("?.txt", "张.txt", true),
            ("?.txt", "😀.txt", true), ("?.txt", "张三.txt", false),
            ("?", "e\u{301}", true), ("CAFÉ*", "Cafe\u{301}-记录", true),
            ("a**b*c", "axxbxxc", true), ("a**b*c", "axxbxxcz", false),
            ("*", "", true), ("", "anything", true), ("?", "", false),
            (#"a\*b"#, "prefix-a*b.txt", true), (#"a\?b*"#, "a?b123", true),
            (#"a\?b*"#, "axb123", false), (#"a\\b*"#, #"a\b.txt"#, true),
            (#"file[12].txt"#, "file1.txt", false), ("*.txt", ".hidden.txt", true)
        ]
        for (query, name, expected) in cases {
            let pattern = FilenamePattern(query)
            XCTAssertEqual(pattern.matches(name: name), expected, "\(query) / \(name)")
            var builder = SnapshotBuilder(); try builder.append(name: name)
            XCTAssertEqual(pattern.matches(snapshot: builder.finish(), row: 0), expected)
            if expected { XCTAssertTrue(pattern.candidate.isEmpty || normalizedSearchKey(name).contains(pattern.candidate)) }
        }
    }

    func testGlobAgainstIndependentScalarDynamicProgram() {
        // Exhaustive short patterns/names cover adjacent stars, retries and multibyte input.
        func strings(_ alphabet: [String], depth: Int) -> [String] {
            var all = [""], level = [""]
            for _ in 0..<depth { level = level.flatMap { prefix in alphabet.map { prefix + $0 } }; all += level }
            return all
        }
        func reference(_ pattern: String, _ name: String) -> Bool {
            let p = Array(pattern.unicodeScalars), n = Array(name.unicodeScalars)
            var row = [Bool](repeating: false, count: n.count + 1); row[0] = true
            for token in p {
                var next = [Bool](repeating: false, count: n.count + 1)
                if token == "*" { next[0] = row[0] }
                for j in n.indices {
                    next[j + 1] = token == "*" ? (row[j + 1] || next[j]) : row[j] && (token == "?" || token == n[j])
                }
                row = next
            }
            return row[n.count]
        }
        let names = strings(["a", "b", "张", "😀"], depth: 3)
        for query in strings(["a", "张", "*", "?"], depth: 4) where query.contains("*") || query.contains("?") {
            let pattern = FilenamePattern(query)
            for name in names { XCTAssertEqual(pattern.matches(name: name), reference(query, name), "\(query) / \(name)") }
        }
    }

    func testNaturalNameOrderDoesNotParseNumbersIntoFixedWidthIntegers() throws {
        let names = ["file10.txt", "FILE2.TXT", "file0002.txt", "file999999999999999999999999.txt", "file3.txt", "file0.txt"]
        var builder = SnapshotBuilder()
        for name in names { try builder.append(name: name) }
        let snapshot = builder.finish()
        let sorted = names.indices.sorted { a, b in
            let order = snapshot.compareName(at: a, to: snapshot, row: b)
            return order == 0 ? a < b : order < 0
        }
        XCTAssertEqual(sorted.map { names[$0] }, [names[5], names[1], names[2], names[4], names[0], names[3]])
    }

    func testNaturalPrefixNeverContradictsFullNameOrder() throws {
        let prefixes = ["", "a", "ab", "abc", "abcd", "abcde", "é", "中", "😀", "cafe\u{301}"]
        let tails = ["", "/", ":", "0", "000", "000a", "1", "01", "9z", "10a", "00010",
            "99999999999999999999999999999", "100000000000000000000000000000", "a0", "a00", ".TXT", "é", "张"]
        var names = prefixes.flatMap { prefix in tails.map { prefix + $0 } }
        // Exhaustive two-byte ASCII suffixes cross the numeric/non-numeric
        // boundary and every possible location within the four-byte prefix.
        for start in ["", "x", "xy", "xyz"] {
            for a in 45...60 { for b in 45...60 {
                names.append(start + String(decoding: [UInt8(a), UInt8(b)], as: UTF8.self))
            } }
        }
        var builder = SnapshotBuilder()
        for name in names { try builder.append(name: name) }
        let snapshot = builder.finish(), keys = names.indices.map { snapshot.naturalNamePrefix(at: $0) }
        for a in names.indices {
            for b in names.indices where keys[a] != keys[b] {
                let full = snapshot.compareName(at: a, to: snapshot, row: b)
                XCTAssertNotEqual(full, 0, "\(names[a]) / \(names[b])")
                XCTAssertEqual(keys[a] < keys[b], full < 0, "\(names[a]) / \(names[b])")
            }
        }
        for spelling in ["1", "01", "0001"] {
            var same = SnapshotBuilder()
            try same.append(name: "ab" + spelling); try same.append(name: "ab1")
            let value = same.finish()
            XCTAssertEqual(value.naturalNamePrefix(at: 0), value.naturalNamePrefix(at: 1))
            XCTAssertEqual(value.compareName(at: 0, to: value, row: 1), 0)
        }
    }
}
