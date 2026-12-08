import XCTest
import CSearchKernels
import Darwin
@testable import SearchCore

final class NativeFilenameSearchTests: XCTestCase {
    private enum Token { case literal(Unicode.Scalar), star, any }
    /// Scalar dynamic programming, independent of the byte plan and greedy C
    /// implementation. Keep plain-text substring and escaping semantics too.
    private func reference(_ query: String, _ name: String) -> Bool {
        let input = Array(normalizedSearchKey(query).unicodeScalars)
        let name = normalizedSearchKey(name)
        var tokens: [Token] = [], literal = String.UnicodeScalarView(), glob = false, i = 0
        while i < input.count {
            let value = input[i]
            if value == "\\", i + 1 < input.count, ["*", "?", "\\"].contains(String(input[i + 1])) {
                i += 1; tokens.append(.literal(input[i])); literal.append(input[i])
            } else if value == "*" { tokens.append(.star); glob = true }
            else if value == "?" { tokens.append(.any); glob = true }
            else { tokens.append(.literal(value)); literal.append(value) }
            i += 1
        }
        if !glob { return literal.isEmpty || name.contains(String(literal)) }
        let scalars = Array(name.unicodeScalars)
        var previous = [Bool](repeating: false, count: scalars.count + 1); previous[0] = true
        for token in tokens {
            var next = [Bool](repeating: false, count: scalars.count + 1)
            if case .star = token { next[0] = previous[0] }
            for j in scalars.indices {
                switch token {
                case .star: next[j + 1] = previous[j + 1] || next[j]
                case .any: next[j + 1] = previous[j]
                case .literal(let value): next[j + 1] = previous[j] && value == scalars[j]
                }
            }
            previous = next
        }
        return previous.last!
    }
    private func words(_ alphabet: [String], depth: Int) -> [String] {
        var result = [""], level = [""]
        for _ in 0..<depth {
            level = level.flatMap { prefix in alphabet.map { prefix + $0 } }; result += level
        }
        return result
    }
    private func snapshot(_ names: [String]) throws -> IndexSnapshot {
        var builder = SnapshotBuilder()
        for (row, name) in names.enumerated() { try builder.append(name: name, kind: UInt8(row % 5)) }
        return builder.finish()
    }

    func testNativePlansMatchIndependentOracleAcrossSlicesFragmentsKindsAndStorage() throws {
        let names = words(["a", "b", "张", "😀"], depth: 3) +
            ["file2.txt", "FILE10.TXT", "e\u{301}.txt", "x\u{301}", "👩‍💻", "✌️", "a*b", "a?b", #"a\b"#, "ababa"]
        let left = try snapshot(["padding"] + names + ["tail"]).slicing(rows: 1..<names.count + 1)
        let right = try snapshot(["padding"] + names.reversed() + ["tail"]).slicing(rows: 1..<names.count + 1)
        let addresses = names.indices.map { row in
            row % 2 == 0 ? UInt32(names.count - 1 - row) : UInt32(1 << 16 | row)
        }
        let kinds = names.indices.map { UInt8(($0 + 2) % 5) }
        let fragmented = try IndexSnapshot.composing(sources: [left, right], addresses: addresses, kinds: kinds)
        let segmented = SegmentedIndexSnapshot(segments: [try fragmented.slicing(rows: 0..<47),
            try snapshot([]), try fragmented.slicing(rows: 47..<fragmented.count)], token: SnapshotToken())
        let patterns = words(["a", "张", "*", "?"], depth: 3) +
            ["*.txt", "file*", "file*.txt", "*a*", "a*a", "ab*ba", "*a?b*", "*?*?*", "CAFÉ*", "*é.txt", "???", "??",
             #"a\*b"#, #"a\?b*"#, #"*a\\b*"#, #"\**"#, #"*\?"#, "\\", "*\0*", "x*.txt"]
        for mode in [KernelMode.scalar, .simd] {
            for storage in [ResultStorage.adaptive, .array] {
                let configuration = EngineConfiguration(kernel: mode, storage: storage, chunkSize: 64, workers: 3)
                let engine = CompactSearchEngine(configuration: configuration)
                for query in patterns {
                    let pattern = FilenamePattern(query)
                    for source in [left, fragmented] {
                        for kind: UInt8? in [nil, 1, 3] {
                            let expected = (0..<source.count).filter {
                                (kind == nil || source.kind(at: $0) == kind!) && reference(query, source.name(at: $0))
                            }.map { UInt64($0 + 1) }
                            let actual = try engine.search(pattern, snapshot: source, kind: kind)
                            XCTAssertEqual(actual.allEntryIDs(), expected, "\(query) / \(mode) / \(storage)")
                            XCTAssertTrue(actual.top.isEmpty)
                            let universal = try engine.search(FilenamePattern("*"), snapshot: source, kind: kind)
                            let selected = try universal.selectingMatches(pattern: pattern)
                            XCTAssertEqual(selected.allEntryIDs(), expected, "native intersection / \(query)")
                            let prior = try engine.search(SearchRequest(literal: "a", kind: kind, topK: 3), snapshot: source)
                            let priorIDs = prior.allEntryIDs()
                            let intersection = expected.filter { prior.contains(entryID: $0) }
                            XCTAssertEqual(try prior.selectingMatches(pattern: pattern).allEntryIDs(), intersection)
                            XCTAssertEqual(prior.allEntryIDs(), priorIDs, "Intersection must not mutate its predecessor")
                            for (ordinal, id) in expected.enumerated() {
                                XCTAssertEqual(actual.row(atMatchIndex: ordinal), UInt32(id - 1))
                                XCTAssertEqual(actual.matchIndex(ofRow: UInt32(id - 1)), ordinal)
                            }
                        }
                    }
                    let expected = (0..<fragmented.count).filter { reference(query, fragmented.name(at: $0)) }.map { UInt64($0 + 1) }
                    let result = try SegmentedSearchEngine(configuration: configuration).search(pattern, snapshot: segmented)
                    XCTAssertEqual(result.allEntryIDs(), expected, query)
                    let all = try SegmentedSearchEngine(configuration: configuration).search(FilenamePattern("*"), snapshot: segmented)
                    XCTAssertEqual(try all.selectingMatches(pattern: pattern).allEntryIDs(), expected)
                }
            }
        }
    }

    func testCancelledPatternDoesNotPublishPartialResultsAndEmptySourcesRemainEmpty() throws {
        let source = try snapshot(["a.txt", "张三.txt", "😀.txt"])
        let original = try CompactSearchEngine().search(FilenamePattern("*"), snapshot: source)
        let token = try CancellationToken(); token.cancel()
        for query in ["", "*", "*.txt", "a*", "a*.txt", "*?*", "*a?b*"] {
            XCTAssertThrowsError(try CompactSearchEngine().search(FilenamePattern(query), snapshot: source, cancellation: token)) {
                XCTAssertTrue($0 is SearchError)
            }
            XCTAssertThrowsError(try original.selectingMatches(pattern: FilenamePattern(query), cancellation: token))
            XCTAssertEqual(try CompactSearchEngine().search(FilenamePattern(query), snapshot: snapshot([])).totalCount, 0)
        }
    }

    func testComplexSingleNameMatchingObservesCancellationInsideRetries() throws {
        let bytes = [UInt8](repeating: 97, count: 8 * 1024 * 1024)
        let pattern = FilenamePattern("*" + String(repeating: "a", count: 512) + "?b*")
        let token = try CancellationToken(), started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let result = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        result.initialize(to: 0)
        defer { result.deinitialize(count: 1); result.deallocate() }
        bytes.withUnsafeBufferPointer { key in
            FilenamePattern.withKernelPattern(pattern) { native in
                DispatchQueue.global().async {
                    started.signal()
                    result.pointee = em_filename_matches(key.baseAddress, key.count, native, 1, token.pointer)
                    done.signal()
                }
                XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
                Thread.sleep(forTimeInterval: 0.01); token.cancel()
                // Keep all borrowed spans alive until the worker has returned.
                done.wait()
                XCTAssertEqual(result.pointee, -1)
            }
        }
    }

    func testNativeMatchingAtReadOnlyPageBoundaryNeverReadsPastTheName() throws {
        let page = Int(sysconf(_SC_PAGESIZE)), length = page * 3
        guard let mapping = mmap(nil, length, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0), mapping != MAP_FAILED else {
            XCTFail("Unable to allocate guarded pages"); return
        }
        defer { munmap(mapping, length) }
        let data = mapping.advanced(by: page)
        var names = (0...80).flatMap { length in
            [String(repeating: "a", count: length), String(String(repeating: "abcdefghijklmnopqrstuvwxyzabacaba", count: 3).prefix(length))]
        }
        names += ["😀", String(repeating: "😀", count: 8), String(repeating: "a😀张é", count: 8),
                  "x\u{301}", "Cafe\u{301}.txt", "👩‍💻", "İ"]
        var queries = ["", "a", "b", "z", "ab", "aba", "abc", "abcd", "abcde", "abcdef", "abcdefg", "abcdefgh",
                       "abcdefghi", "aaaaabaaaa", "abacaba", "*", "?", "??", "???", "a*", "*a", "a*a", "*a?b*",
                       "😀", "😀😀", "*😀*", "CAFÉ*", "*é.txt"]
        for count in [4, 8, 16, 24, 32, 40, 64] {
            let questions = String(repeating: "?", count: count)
            queries += [questions, questions + "*", "*" + questions, "a*" + questions + "é"]
        }
        for name in names {
            let bytes = Array(normalizedSearchKey(name).utf8)
            XCTAssertEqual(mprotect(data, page, PROT_READ | PROT_WRITE), 0)
            let key = data.advanced(by: page - bytes.count).assumingMemoryBound(to: UInt8.self)
            bytes.withUnsafeBufferPointer { input in
                if !input.isEmpty { key.update(from: input.baseAddress!, count: input.count) }
            }
            XCTAssertEqual(mprotect(data, page, PROT_READ), 0)
            for query in queries {
                FilenamePattern.withKernelPattern(FilenamePattern(query)) { pattern in
                    for mode: Int32 in [0, 1] {
                        XCTAssertEqual(em_filename_matches(key, bytes.count, pattern, mode, nil) == 1,
                                       reference(query, name), "\(query) / \(name) / \(mode)")
                    }
                }
            }
        }
    }

    func testLongLiteralsAndCrossNameCandidatesCannotCreateFalseMatches() throws {
        let names = [String](repeating: String(repeating: "a", count: 32), count: 200) +
            [String(repeating: "a", count: 128), "ab", "cd", String(repeating: "b", count: 256)]
        let flat = try snapshot(names)
        let fragmented = try IndexSnapshot.composing(sources: [flat.slicing(rows: 0..<100), flat.slicing(rows: 100..<flat.count)],
            addresses: names.indices.map { $0 < 100 ? UInt32($0) : UInt32(1 << 16 | ($0 - 100)) }, kinds: names.indices.map { UInt8($0 % 5) })
        let queries = ["bc", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                       String(repeating: "a", count: 65), String(repeating: "a", count: 129),
                       "*" + String(repeating: "a", count: 65) + "*", String(repeating: "b", count: 128)]
        for source in [flat, fragmented] {
            for query in queries {
                let expected = (0..<source.count).filter { reference(query, source.name(at: $0)) }.map { UInt64($0 + 1) }
                for mode in [KernelMode.scalar, .simd] {
                    let engine = CompactSearchEngine(configuration: .init(kernel: mode, chunkSize: 64, workers: 2))
                    let result = try engine.search(FilenamePattern(query), snapshot: source)
                    XCTAssertEqual(result.allEntryIDs(), expected, query)
                }
            }
        }
    }
}
