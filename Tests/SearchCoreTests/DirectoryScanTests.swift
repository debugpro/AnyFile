import XCTest
import Foundation
import Darwin
import SearchCore
import BenchmarkSupport

final class DirectoryScanTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testUnreadableChildDoesNotHideReadableMatches() throws {
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires an unprivileged process") }
        let fm = FileManager.default, root = try fixture()
        let blocked = root.appendingPathComponent("blocked")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
        try Data().write(to: blocked.appendingPathComponent("hidden.docx"))
        try Data().write(to: root.appendingPathComponent("readable.docx"))
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? fm.removeItem(at: root)
        }
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)

        let corpus = try Corpora.directory(root.path, policy: .bestEffort)
        XCTAssertEqual(corpus.scanReport?.errorCount, 1)
        XCTAssertEqual(corpus.scanReport?.isPartial, true)
        XCTAssertEqual(corpus.scanReport?.issueSamples.first?.path.split(separator: "/").last, "blocked")
        let result = try CompactSearchEngine().search(SearchRequest(literal: "docx"), snapshot: corpus.snapshot)
        XCTAssertEqual(result.totalCount, 1)
        XCTAssertEqual(result.top.map { corpus.snapshot.name(at: Int($0.entryID - 1)) }, ["readable.docx"])
        XCTAssertThrowsError(try Corpora.directory(root.path))
        XCTAssertThrowsError(try Corpora.directory(blocked.path, policy: .bestEffort))
    }

    func testLimitReportsPartialAndStrictStillFails() throws {
        let fm = FileManager.default, root = try fixture()
        defer { try? fm.removeItem(at: root) }
        for name in ["a.docx", "b.docx", "c.docx"] { try Data().write(to: root.appendingPathComponent(name)) }
        let limited = try Corpora.directory(root.path, limit: 2, policy: .bestEffort)
        XCTAssertEqual(limited.snapshot.count, 2)
        XCTAssertEqual(limited.scanReport?.reachedLimit, true)
        XCTAssertEqual(limited.scanReport?.isPartial, true)
        XCTAssertEqual(limited.scanReport?.errorCount, 0)
        XCTAssertThrowsError(try Corpora.directory(root.path, limit: 2))
        let exact = try Corpora.directory(root.path, limit: 3, policy: .bestEffort)
        XCTAssertEqual(exact.snapshot.count, 3)
        XCTAssertEqual(exact.scanReport?.isPartial, false)
        XCTAssertThrowsError(try Corpora.directory(root.path, limit: 0, policy: .bestEffort))
    }

    func testDiagnosticsAreBoundedAndInvalidRootsStillFail() throws {
        if geteuid() == 0 { throw XCTSkip("Permission fixture requires an unprivileged process") }
        let fm = FileManager.default, root = try fixture()
        var blocked: [URL] = []
        defer {
            for url in blocked { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
            try? fm.removeItem(at: root)
        }
        for i in 0..<25 {
            let url = root.appendingPathComponent("blocked-\(i)")
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            blocked.append(url)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        }
        let corpus = try Corpora.directory(root.path, policy: .bestEffort)
        XCTAssertEqual(corpus.scanReport?.errorCount, 25)
        XCTAssertEqual(corpus.scanReport?.issueSamples.count, 20)
        XCTAssertEqual(corpus.scanReport?.isPartial, true)
        XCTAssertThrowsError(try Corpora.directory(root.appendingPathComponent("missing").path, policy: .bestEffort))
        let file = root.appendingPathComponent("regular-file")
        try Data().write(to: file)
        XCTAssertThrowsError(try Corpora.directory(file.path, policy: .bestEffort))
    }
}
