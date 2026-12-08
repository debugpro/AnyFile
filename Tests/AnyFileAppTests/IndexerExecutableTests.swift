import XCTest
import Foundation
import AnyFileRuntime
@testable import AnyFileApp

final class IndexerExecutableTests: XCTestCase {
    private func executable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("owned fixture".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testPackagedIndexerStaysInsideExactHostWithSpacesAndUnicode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AnyFile 中文 space-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appendingPathComponent("AnyFile.app")
        let host = bundle.appendingPathComponent("Contents/MacOS/AnyFile")
        let helper = bundle.appendingPathComponent("Contents/Library/LoginItems/AnyFileIndexer.app/Contents/MacOS/AnyFileIndexer")
        try executable(host); try executable(helper)
        XCTAssertEqual(try IndexerExecutable.locate(bundleURL: bundle, executableURL: host), helper)
        try FileManager.default.removeItem(at: helper)
        // A neighboring executable must not substitute for a damaged bundle.
        try executable(host.deletingLastPathComponent().appendingPathComponent("AnyFileIndexer"))
        XCTAssertThrowsError(try IndexerExecutable.locate(bundleURL: bundle, executableURL: host))
    }

    func testUnbundledProductsUseSiblingAndRejectSelfForwarding() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-products-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = directory.appendingPathComponent("AnyFile"), helper = directory.appendingPathComponent("AnyFileIndexer")
        try executable(host)
        XCTAssertThrowsError(try IndexerExecutable.locate(bundleURL: directory, executableURL: host))
        try executable(helper)
        XCTAssertEqual(try IndexerExecutable.locate(bundleURL: directory, executableURL: host), helper)
        XCTAssertThrowsError(try IndexerExecutable.locate(bundleURL: directory, executableURL: helper))
    }

    func testOwnedServiceValidationCannotBeBypassedDuringForwarding() throws {
        let options = try AppOptions(["--index-service", "--root", "/owned source/中文", "--db", "/owned index", "--parent-pid", "123"])
        XCTAssertThrowsError(try options.serviceOwner(parentPID: 124))
        let owner = try options.serviceOwner(parentPID: 123)
        XCTAssertEqual(owner.root, "/owned source/中文"); XCTAssertEqual(owner.directory, "/owned index")
        XCTAssertEqual(owner.parent, 123)
        XCTAssertThrowsError(try AppOptions(["--index-service", "--root", "/owned"]).serviceOwner(parentPID: 123))
    }
}
