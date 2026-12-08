import XCTest
import Foundation
import Darwin
import ServiceManagement
import AnyFileRuntime
@testable import AnyFileApp

final class BackgroundConfigurationTests: XCTestCase {
    func testWarmGUIReconnectReusesAgentWithoutAnyRegistrationOrDiskWrite() throws {
        let original = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "39")
        let reused = try BackgroundRegistration.prepare(previous: original, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { .enabled },
            stop: { XCTFail("warm connect stopped the agent") }, save: { _ in XCTFail("warm connect rewrote configuration") },
            register: { XCTFail("warm connect registered again") })
        XCTAssertEqual(reused, original)
    }

    func testUpgradeStopsOldAgentBeforePublishingNewConfigurationAndRegistering() throws {
        let original = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "38")
        var actions: [String] = [], status: SMAppService.Status = .enabled
        let next = try BackgroundRegistration.prepare(previous: original, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { status },
            stop: { actions.append("stop"); status = .notRegistered },
            save: { saved in actions.append("save"); XCTAssertEqual(saved.build, "39"); XCTAssertNotEqual(saved.generation, original.generation) },
            register: { actions.append("register"); status = .enabled })
        XCTAssertEqual(actions, ["stop", "save", "register"])
        XCTAssertNotEqual(next.generation, original.generation)
        XCTAssertEqual(next.directory, original.directory, "an upgrade must reuse the same index store")
    }

    func testDeniedOrPendingApprovalDoesNotRepeatedlyRegisterOrPretendToBeConnected() {
        let original = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "39")
        for _ in 0..<2 {
            XCTAssertThrowsError(try BackgroundRegistration.prepare(previous: original, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
                limit: 1000, build: "39", status: { .requiresApproval },
                stop: { XCTFail("pending approval must not reset registration") }, save: { _ in XCTFail("pending approval must not rewrite configuration") },
                register: { XCTFail("pending approval must not register repeatedly") }))
        }
    }

    func testFailedStopOrConfigurationWriteCannotStartReplacementAgent() {
        enum Failure: Error { case expected }
        let original = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "38")
        XCTAssertThrowsError(try BackgroundRegistration.prepare(previous: original, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { .enabled }, stop: { throw Failure.expected },
            save: { _ in XCTFail("failed stop must preserve configuration") }, register: { XCTFail("failed stop must not register") }))
        XCTAssertThrowsError(try BackgroundRegistration.prepare(previous: original, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { .notRegistered }, stop: {},
            save: { _ in throw Failure.expected }, register: { XCTFail("failed write must not register") }))
    }

    func testFirstRegistrationWaitsForSystemApprovalWithoutLosingSavedGeneration() {
        var status: SMAppService.Status = .notRegistered
        var saved: BackgroundConfiguration?
        var registrations = 0
        XCTAssertThrowsError(try BackgroundRegistration.prepare(previous: nil, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { status }, stop: {}, save: { saved = $0 },
            register: { registrations += 1; status = .requiresApproval }))
        XCTAssertNotNil(saved)
        XCTAssertEqual(registrations, 1)
        status = .enabled
        let approved = try? BackgroundRegistration.prepare(previous: saved, root: "/", directory: URL(fileURLWithPath: "/tmp/index"),
            limit: 1000, build: "39", status: { status }, stop: { XCTFail("approval should not stop the agent") },
            save: { _ in XCTFail("approval should not rewrite its generation") }, register: { XCTFail("approval should not register again") })
        XCTAssertEqual(approved, saved)
    }
    func testConfigurationRoundTripAndReplacementPreservePrivatePermissions() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-background-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let original = BackgroundConfiguration(root: "/Users/example/文稿", directory: "/tmp/index", limit: 1234, build: "39")
        try original.save(to: url)
        XCTAssertEqual(try BackgroundConfiguration.load(from: url), original)
        var next = original; next.generation = UUID(); next.root = "/"
        try next.save(to: url)
        XCTAssertEqual(try BackgroundConfiguration.load(from: url), next)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path), ["config.json"])
    }

    func testDifferentRootStoreLimitOrBuildCannotReuseAnAgent() {
        let config = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "39")
        XCTAssertTrue(config.matches(root: "/", directory: URL(fileURLWithPath: "/tmp/index"), limit: 1000, build: "39"))
        XCTAssertFalse(config.matches(root: "/Users", directory: URL(fileURLWithPath: "/tmp/index"), limit: 1000, build: "39"))
        XCTAssertFalse(config.matches(root: "/", directory: URL(fileURLWithPath: "/tmp/other"), limit: 1000, build: "39"))
        XCTAssertFalse(config.matches(root: "/", directory: URL(fileURLWithPath: "/tmp/index"), limit: 2000, build: "39"))
        XCTAssertFalse(config.matches(root: "/", directory: URL(fileURLWithPath: "/tmp/index"), limit: 1000, build: "40"))
    }

    func testRejectsUnsafeAndUnknownConfigurations() throws {
        var config = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "39")
        for root in ["relative", "/bad\0path"] { config.root = root; XCTAssertThrowsError(try config.validate()) }
        config.root = "/"; config.version = 2
        XCTAssertThrowsError(try config.validate())
        config.version = 1; config.limit = 0
        XCTAssertThrowsError(try config.validate())
        config.limit = 20_000_001
        XCTAssertThrowsError(try config.validate())
    }

    func testRejectsSymlinkPublicFileAndPublicParentWithoutChangingExistingData() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("anyfile-background-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let config = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "39")
        try config.save(to: url)
        let link = base.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try BackgroundConfiguration.load(from: link))
        XCTAssertEqual(chmod(url.path, 0o644), 0)
        XCTAssertThrowsError(try BackgroundConfiguration.load(from: url))
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        let saved = try Data(contentsOf: url)
        XCTAssertEqual(chmod(base.path, 0o755), 0)
        XCTAssertThrowsError(try config.save(to: url))
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }

    func testConflictingServiceModesCannotBypassParentOwnership() throws {
        XCTAssertThrowsError(try AppOptions(["--index-service", "--background-agent"]))
        XCTAssertThrowsError(try AppOptions(["--background-agent", "--parent-pid", "123"]))
        XCTAssertTrue(try AppOptions(["--background-agent"]).backgroundAgent)
        let owned = try AppOptions(["--index-service", "--root", "/tmp", "--db", "/tmp/index"])
        XCTAssertThrowsError(try runIndexService(owned))
    }
}
