import XCTest
import FileIndex
import ServiceManagement
import AnyFileRuntime
@testable import AnyFileApp

final class BackgroundConnectionTests: XCTestCase {
    private let configuration = BackgroundConfiguration(root: "/", directory: "/tmp/index", limit: 1000, build: "43")

    func testStartupWaitsForSocketAndAcceptsOnlyConfiguredAgent() throws {
        var reads = 0, clock = 0.0
        try BackgroundConnection.wait(configuration: configuration, readIdentity: {
            reads += 1
            if reads < 3 { throw BackgroundConnectionError.unavailable }
            return LiveServiceIdentity(mode: "background", root: self.configuration.root,
                generation: self.configuration.generation, build: self.configuration.build)
        }, now: { clock }, pause: { clock += 0.1 }, timeout: 1)
        XCTAssertEqual(reads, 3)
    }

    func testMissingSocketTimesOutWithAppInstructions() {
        var clock = 0.0
        XCTAssertThrowsError(try BackgroundConnection.wait(configuration: configuration,
            readIdentity: { throw BackgroundConnectionError.unavailable },
            now: { clock }, pause: { clock += 1 }, timeout: 2)) { error in
                guard case BackgroundConnectionError.unavailable = error else { return XCTFail("\(error)") }
                XCTAssertFalse(String(describing: error).contains("run serve"))
            }
        XCTAssertEqual(clock, 2)
    }

    func testMismatchedLivePeerFailsImmediatelyWithoutWaiting() {
        let wrong = [nil,
            LiveServiceIdentity(mode: "owned", root: "/", generation: configuration.generation, build: "43"),
            LiveServiceIdentity(mode: "background", root: "/Users", generation: configuration.generation, build: "43"),
            LiveServiceIdentity(mode: "background", root: "/", generation: UUID(), build: "43"),
            LiveServiceIdentity(mode: "background", root: "/", generation: configuration.generation, build: "42")]
        for identity in wrong {
            XCTAssertThrowsError(try BackgroundConnection.wait(configuration: configuration,
                readIdentity: { identity }, pause: { XCTFail("must not wait for another live service") })) { error in
                    guard case BackgroundConnectionError.differentService = error else { return XCTFail("\(error)") }
                }
        }
    }

    func testHealthyConnectionDoesNotRestartAgent() throws {
        let client: Int = try BackgroundRegistration.connect(status: { .enabled },
            stop: { XCTFail("healthy agent stopped") }, register: { XCTFail("healthy agent registered again") }, open: { 7 })
        XCTAssertEqual(client, 7)
    }

    func testUnavailableEnabledRegistrationIsRepairedExactlyOnceInOrder() throws {
        var actions: [String] = [], attempts = 0
        let client: Int = try BackgroundRegistration.connect(status: { .enabled },
            stop: { actions.append("stop") }, register: { actions.append("register") }, open: {
                actions.append("connect"); attempts += 1
                if attempts == 1 { throw BackgroundConnectionError.unavailable }
                return 7
            })
        XCTAssertEqual(client, 7)
        XCTAssertEqual(actions, ["connect", "stop", "register", "connect"])
    }

    func testStillUnavailableDoesNotLoopOrOverwriteConfiguration() {
        var stops = 0, registrations = 0, opens = 0
        XCTAssertThrowsError(try BackgroundRegistration.connect(status: { .enabled },
            stop: { stops += 1 }, register: { registrations += 1 }, open: { () -> Int in
                opens += 1; throw BackgroundConnectionError.unavailable
            }))
        XCTAssertEqual(stops, 1); XCTAssertEqual(registrations, 1); XCTAssertEqual(opens, 2)
    }

    func testOtherLiveAgentAndPendingApprovalAreNeverRestarted() {
        XCTAssertThrowsError(try BackgroundRegistration.connect(status: { .enabled },
            stop: { XCTFail("other live agent stopped") }, register: { XCTFail("other live agent replaced") },
            open: { () -> Int in throw BackgroundConnectionError.differentService }))
        XCTAssertThrowsError(try BackgroundRegistration.connect(status: { .requiresApproval },
            stop: { XCTFail("approval reset") }, register: { XCTFail("approval registration repeated") },
            open: { () -> Int in throw BackgroundConnectionError.unavailable }))
    }

    func testRepairStopFailureAndPendingApprovalPreventReplacementConnection() {
        enum Failure: Error { case expected }
        XCTAssertThrowsError(try BackgroundRegistration.connect(status: { .enabled }, stop: { throw Failure.expected },
            register: { XCTFail("must not replace before stop completes") },
            open: { () -> Int in throw BackgroundConnectionError.unavailable }))
        var status: SMAppService.Status = .enabled, attempts = 0
        XCTAssertThrowsError(try BackgroundRegistration.connect(status: { status }, stop: {},
            register: { status = .requiresApproval }, open: { () -> Int in
                attempts += 1; throw BackgroundConnectionError.unavailable
            }))
        XCTAssertEqual(attempts, 1)
    }
}
