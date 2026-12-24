import XCTest
@testable import FileIndex

final class RepairBackoffTests: XCTestCase {
    func testRetryDelayBacksOffExponentiallyAndIsCapped() {
        XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: 0), 5)
        XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: 1), 5)
        XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: 2), 15)
        XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: 3), 45)
        XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: 4), 135)
        for streak in 5...200 { XCTAssertEqual(ResidentIndex.repairRetryDelay(failureStreak: streak), 300) }
        // 36 consecutive failures can no longer be an 18-minute back-to-back scan loop.
        let total = (1...36).reduce(0.0) { $0 + ResidentIndex.repairRetryDelay(failureStreak: $1) }
        XCTAssertGreaterThan(total, 9_000)
    }

    func testRootJournalResetIsNotCountedAsARepairFailure() {
        XCTAssertTrue(ResidentIndex.isRootJournalReset(
            "Index error: watched root event journal changed: A -> B. Rebuild with the index command if needed."))
        XCTAssertTrue(ResidentIndex.isRootJournalReset("Index error: watched root object changed: device 1 -> 2"))
        XCTAssertFalse(ResidentIndex.isRootJournalReset("Open directory: Permission denied"))
        XCTAssertFalse(ResidentIndex.isRootJournalReset("directory changed during reconciliation"))
    }

    func testNoisyMountEventsNeverEvictFailureDiagnostics() {
        var events: [[String: String]] = []
        events = ResidentIndex.appendingRepairEvent(["stage": "repair-failed", "detail": "boom"], to: events)
        events = ResidentIndex.appendingRepairEvent(["stage": "begin-full", "detail": "x"], to: events)
        for i in 0..<500 { events = ResidentIndex.appendingRepairEvent(["stage": "event", "id": String(i)], to: events) }
        XCTAssertEqual(events.count, 64)
        XCTAssertTrue(events.contains { $0["stage"] == "repair-failed" })
        XCTAssertTrue(events.contains { $0["stage"] == "begin-full" })
        // Newest noisy rows are the ones retained.
        XCTAssertEqual(events.last?["id"], "499")
        // Without noisy rows the oldest diagnostic is dropped, never growing unbounded.
        var failures: [[String: String]] = []
        for i in 0..<100 { failures = ResidentIndex.appendingRepairEvent(["stage": "repair-failed", "id": String(i)], to: failures) }
        XCTAssertEqual(failures.count, 64)
        XCTAssertEqual(failures.first?["id"], "36")
    }

    func testDropStormCooldownScheduleEscalatesAndCaps() {
        XCTAssertEqual(ResidentIndex.dropStormCooldownSeconds(streak: 0), 0)
        XCTAssertEqual(ResidentIndex.dropStormCooldownSeconds(streak: 1), 15)
        XCTAssertEqual(ResidentIndex.dropStormCooldownSeconds(streak: 2), 30)
        XCTAssertEqual(ResidentIndex.dropStormCooldownSeconds(streak: 3), 60)
        XCTAssertEqual(ResidentIndex.dropStormCooldownSeconds(streak: 10), 60)
    }
}
