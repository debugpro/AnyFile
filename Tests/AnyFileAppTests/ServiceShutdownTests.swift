import XCTest
import Foundation
import Darwin
@testable import AnyFileApp

final class ServiceShutdownTests: XCTestCase {
    func testCooperativeProcessExitsWithoutEscalation() throws {
        let process = Process(), exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        let began = ProcessInfo.processInfo.systemUptime
        ServiceShutdown.stop(process, exited: exited)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 2.5)
    }

    func testUnresponsiveProcessIsReapedAfterShortGraceAndRepeatedStopIsImmediate() throws {
        let process = Process(), exited = DispatchSemaphore(value: 0), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; printf 'ready\\n'; exec /bin/sleep 30"]
        process.standardOutput = output
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 6), Data("ready\n".utf8))
        let began = ProcessInfo.processInfo.systemUptime
        ServiceShutdown.stop(process, exited: exited, graceSeconds: 0.1)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 2.5)
        let repeated = ProcessInfo.processInfo.systemUptime
        ServiceShutdown.stop(process, exited: exited, graceSeconds: 12)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - repeated, 1)
    }
}
