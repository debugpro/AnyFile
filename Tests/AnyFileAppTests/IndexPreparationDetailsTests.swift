import XCTest
@testable import FileIndex
@testable import AnyFileApp

final class IndexPreparationDetailsTests: XCTestCase {
    func testFirstScanWithoutManifestShowsProgress() {
        var status = ResidentStatus()
        status.state = "scanning"; status.startupPhase = "scanning"; status.scannedEntries = 1_200_000
        let lines = IndexPreparationDetails.lines(for: status)
        XCTAssertTrue(lines.contains("Status: Scanning files"))
        XCTAssertTrue(lines.contains("Files inspected: 1,200,000"))
        XCTAssertTrue(lines.contains("Recovery: initial full reconciliation"))
        XCTAssertNil(status.manifest)
    }

    func testPreparationAndWriteAreDistinguishableBeforeFirstPublication() {
        var status = ResidentStatus()
        status.startupPhase = "preparing"; status.startupStageMs = ["scan": 12_340]
        XCTAssertTrue(IndexPreparationDetails.lines(for: status).contains("Status: Preparing filename columns"))
        XCTAssertTrue(IndexPreparationDetails.lines(for: status).contains("File scan: 12.34 seconds"))
        status.startupPhase = "saving"; status.startupStageMs?["canonicalColumns"] = 2_500
        XCTAssertTrue(IndexPreparationDetails.lines(for: status).contains("Status: Saving the initial index"))
        XCTAssertTrue(IndexPreparationDetails.stageLines(for: status).contains("Filename preparation: 2.50 seconds"))
    }

    func testFailureDoesNotClaimScanningAndConnectingDoesNotClaimWorkStarted() {
        XCTAssertEqual(IndexPreparationDetails.lines(for: nil), ["Connecting to the index service…"])
        var status = ResidentStatus()
        status.state = "failed"; status.startupPhase = "scanning"; status.lastError = "Cannot read root"
        let lines = IndexPreparationDetails.lines(for: status)
        XCTAssertTrue(lines.contains("Status: Index preparation failed"))
        XCTAssertTrue(lines.contains("Index error: Cannot read root"))
        XCTAssertFalse(lines.contains("Status: Scanning files"))
    }
}
