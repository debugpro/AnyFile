import XCTest
@testable import AnyFileApp

final class DiskAccessSetupTests: XCTestCase {
    func testFirstWholeDiskScanWaitsForAcknowledgementAndSameIdentityReusesIt() {
        var saved: String?
        let setup = DiskAccessSetup(codeIdentity: "stable-requirement", read: { saved }, write: { saved = $0 })
        XCTAssertTrue(setup.requiresSetup(for: "/"))
        XCTAssertFalse(setup.requiresSetup(for: "/chosen/folder"))
        XCTAssertNil(saved, "choosing a folder is not an acknowledgement of Full Disk Access")
        setup.acknowledge()
        XCTAssertFalse(setup.requiresSetup(for: "/"))
        let reopened = DiskAccessSetup(codeIdentity: "stable-requirement", read: { saved }, write: { saved = $0 })
        XCTAssertFalse(reopened.requiresSetup(for: "/"))
    }

    func testChangedAdHocIdentityCannotReuseAnOlderBuildAcknowledgement() {
        var saved: String? = "cdhash:old-build"
        let updated = DiskAccessSetup(codeIdentity: "cdhash:new-build", read: { saved }, write: { saved = $0 })
        XCTAssertTrue(updated.requiresSetup(for: "/"))
        XCTAssertEqual(saved, "cdhash:old-build")
        updated.acknowledge()
        XCTAssertEqual(saved, "cdhash:new-build")
    }

    func testUnknownSigningIdentityIsAcknowledgedOnlyForTheCurrentSession() {
        var writes = 0
        let setup = DiskAccessSetup(codeIdentity: nil, read: { "previous-identity" }, write: { _ in writes += 1 })
        XCTAssertTrue(setup.requiresSetup(for: "/"))
        setup.acknowledge()
        XCTAssertFalse(setup.requiresSetup(for: "/"))
        XCTAssertEqual(writes, 0)
        let reopened = DiskAccessSetup(codeIdentity: nil, read: { "previous-identity" }, write: { _ in writes += 1 })
        XCTAssertTrue(reopened.requiresSetup(for: "/"))
    }
}
