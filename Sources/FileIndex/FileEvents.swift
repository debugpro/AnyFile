import Foundation
import CoreServices

struct FileEvent {
    let path: String
    let flags: UInt32
    var id: UInt64 = 0
    /// Nil for legacy/device streams and the live-only host guard. Never merge
    /// non-nil volume namespaces into a single maximum event ID.
    var volumeKey: String? = nil
    /// A startup-only directory stream covers coalesced historical file events.
    /// Plain directory events enumerate direct children; MustScanSubDirs is recursive.
    var directoryHistory: Bool = false
    var scansChildrenOnly: Bool {
        directoryHistory && flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) == 0 && !requiresFullScan
    }
    var scansRootChildrenOnly: Bool {
        flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 &&
        // A root moved away and back may have descendants changed outside the
        // watched path. Its unchanged identity does not prove those unchanged.
        flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagItemRenamed |
            kFSEventStreamEventFlagItemRemoved) == 0 && !requiresFullScan
    }
    var historyDone: Bool { flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 }
    var requiresFullScan: Bool {
        flags & UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0
    }
}

/// Per-device event history, bound to the volume's event database UUID.
final class FileEvents {
    private final class Context {
        let handler: ([FileEvent]) -> Void
        let binding: RootBinding
        let volumeKey: String?
        let directoryHistory: Bool
        let history = DispatchSemaphore(value: 0)
        init(_ binding: RootBinding, _ volumeKey: String?, _ directoryHistory: Bool, _ handler: @escaping ([FileEvent]) -> Void) {
            self.binding = binding; self.volumeKey = volumeKey; self.directoryHistory = directoryHistory; self.handler = handler
        }
    }
    private var stream: FSEventStreamRef?
    private let callbackQueue = DispatchQueue(label: "anyfile.events")
    private let context: Context
    init(binding: RootBinding, since: UInt64, perDevice: Bool = true, volumeKey: String? = nil,
         directoryHistory: Bool = false,
         handler: @escaping ([FileEvent]) -> Void) throws {
        context = Context(binding, volumeKey, directoryHistory, handler)
        var info = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(context).toOpaque(), retain: { pointer in
            guard let pointer else { return nil }
            _ = Unmanaged<Context>.fromOpaque(pointer).retain(); return pointer
        }, release: { pointer in
            if let pointer { Unmanaged<Context>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, ids in
            guard let info else { return }
            let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(rawPaths, to: NSArray.self)
            var events: [FileEvent] = []
            var historyDone = false
            for i in 0..<count {
                if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                    historyDone = true
                    events.append(FileEvent(path: context.binding.root, flags: flags[i], id: ids[i], volumeKey: context.volumeKey)); continue
                }
                if let raw = paths[i] as? String, let path = context.directoryHistory ?
                    context.binding.directoryHistoryPath(raw) : context.binding.logicalPath(raw) {
                    events.append(FileEvent(path: path, flags: flags[i], id: ids[i], volumeKey: context.volumeKey,
                        directoryHistory: context.directoryHistory))
                } else {
                    // An unexpected path must invalidate coverage, never silently disappear.
                    events.append(FileEvent(path: context.binding.root, flags: UInt32(kFSEventStreamEventFlagUserDropped), id: ids[i], volumeKey: context.volumeKey))
                }
            }
            context.handler(events)
            if historyDone { context.history.signal() }
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot) |
            (directoryHistory ? 0 : UInt32(kFSEventStreamCreateFlagFileEvents))
        let created = perDevice ? FSEventStreamCreateRelativeToDevice(nil, callback, &info, binding.device, [binding.relativeRoot] as CFArray,
            since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since, 0.15, flags) :
            FSEventStreamCreate(nil, callback, &info, [binding.root] as CFArray,
                since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since, 0.15, flags)
        guard let created else { throw invalidIndex("cannot create FSEvents stream") }
        FSEventStreamSetDispatchQueue(created, callbackQueue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            throw invalidIndex("cannot start FSEvents stream")
        }
        stream = created
    }
    func waitForHistory(seconds: Double = 5) -> Bool { context.history.wait(timeout: .now() + seconds) == .success }
    /// Deliver already-occurring events held by the daemon's latency buffer.
    /// Used at the history/live boundary; call outside the callback queue.
    func flushPendingEvents() { if let stream { FSEventStreamFlushSync(stream) } }
    /// Startup invokes this off the callback queue. Drain any already-enqueued
    /// delivery before committing the combined file/directory checkpoint.
    func finishDirectoryHistory() { stop(); callbackQueue.sync {} }
    func stop() {
        if let stream {
            FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
    deinit { stop() }
}
