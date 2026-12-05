import AppKit

enum MainRunLoop {
    /// AppKit can enter a nested event loop while terminate(_:) waits for a
    /// terminateLater reply. If terminate was called by a main Dispatch block,
    /// that queue cannot run another block until the first one returns. Schedule
    /// the reply as run-loop work so it can run inside AppKit's waiting loop.
    static func perform(_ body: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.default, .modalPanel, .eventTracking], block: body)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
