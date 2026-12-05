import AppKit
import XCTest
@testable import AnyFileApp

final class MainRunLoopTests: XCTestCase {
    func testTerminationReplyCanRunBeforeOriginatingMainDispatchBlockReturns() {
        for mode in [RunLoop.Mode.default, .modalPanel, .eventTracking] {
            let done = expectation(description: "nested reply in \(mode.rawValue)")
            DispatchQueue.main.async {
                var replied = false
                MainRunLoop.perform {
                    XCTAssertTrue(Thread.isMainThread)
                    replied = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                let deadline = Date().addingTimeInterval(1)
                while !replied && Date() < deadline {
                    _ = RunLoop.current.run(mode: mode, before: deadline)
                }
                XCTAssertTrue(replied, "reply must not wait for this Dispatch block to return")
                done.fulfill()
            }
            wait(for: [done], timeout: 3)
        }
    }

    func testBackgroundCompletionIsDeliveredOnMainThread() {
        let done = expectation(description: "main-thread completion")
        DispatchQueue.global(qos: .utility).async {
            MainRunLoop.perform {
                XCTAssertTrue(Thread.isMainThread)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 3)
    }
}
