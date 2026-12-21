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
    /// Internal runtime-proof invalidation, not an OS mount flag or event ID.
    var validatesReadOnlyMounts: Bool = false
    var mappingFailure: String? = nil
    var scansChildrenOnly: Bool {
        directoryHistory && flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod) == 0 && !requiresFullScan
    }
    var scansRootChildrenOnly: Bool {
        flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 &&
        // A root moved away and back may have descendants changed outside the
        // watched path. Its unchanged identity does not prove those unchanged.
        flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagItemRenamed |
            kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemChangeOwner |
            kFSEventStreamEventFlagItemXattrMod) == 0 && !requiresFullScan
    }
    /// True when the only reason a directory event did not qualify for shallow
    /// child scanning is an ownership/xattr (ACL) change. If the indexed tree
    /// already has complete readable coverage of the directory, xattr/owner
    /// touches cannot reveal hidden descendants.
    var isDirectoryPermissionEvent: Bool {
        !requiresFullScan &&
        flags & UInt32(kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod) != 0 &&
        ((directoryHistory && flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) == 0) ||
         (flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 &&
          flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagItemRenamed |
              kFSEventStreamEventFlagItemRemoved) == 0))
    }
    /// True when a live regular-file event reports only metadata that AnyFile
    /// does not index (xattr, FinderInfo, or owner uid/gid) with no structural,
    /// content, or inode-mode changes. Callers must still advance event cursors.
    var isIgnoredFileMetadataEvent: Bool {
        guard !directoryHistory, !historyDone, !requiresFullScan, !validatesReadOnlyMounts else { return false }
        let ignoredMeta = UInt32(kFSEventStreamEventFlagItemXattrMod |
            kFSEventStreamEventFlagItemFinderInfoMod |
            kFSEventStreamEventFlagItemChangeOwner)
        let relevantChanges = UInt32(kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagItemCreated |
            kFSEventStreamEventFlagItemRemoved |
            kFSEventStreamEventFlagItemInodeMetaMod |
            kFSEventStreamEventFlagItemRenamed |
            kFSEventStreamEventFlagItemModified |
            kFSEventStreamEventFlagItemCloned)
        return flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 &&
            flags & UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink) == 0 &&
            flags & ignoredMeta != 0 &&
            flags & relevantChanges == 0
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
        let targets: [(RootBinding, String?)]
        let directoryHistory: Bool
        let allowOutOfRootMount: Bool
        let history = DispatchSemaphore(value: 0)
        init(_ binding: RootBinding, _ volumeKey: String?, _ directoryHistory: Bool, _ allowOutOfRootMount: Bool,
             _ aliases: [(RootBinding, String)], _ handler: @escaping ([FileEvent]) -> Void) {
            self.targets = [(binding, volumeKey)] + aliases.map { ($0.0, Optional($0.1)) }
            self.directoryHistory = directoryHistory
            self.allowOutOfRootMount = allowOutOfRootMount
            self.handler = handler
        }
    }
    private var stream: FSEventStreamRef?
    private let callbackQueue = DispatchQueue(label: "anyfile.events")
    private let context: Context
    init(binding: RootBinding, since: UInt64, perDevice: Bool = true, volumeKey: String? = nil,
         directoryHistory: Bool = false, fileEvents: Bool = true, allowOutOfRootMount: Bool = false,
         latency: CFTimeInterval = 0.15, noDefer: Bool = true,
         aliases: [(RootBinding, String)] = [],
         handler: @escaping ([FileEvent]) -> Void) throws {
        context = Context(binding, volumeKey, directoryHistory, allowOutOfRootMount, aliases, handler)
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
            events.reserveCapacity(count * context.targets.count)
            var historyDone = false
            for i in 0..<count {
                let raw = paths[i] as? String
                let eventFlags = flags[i]
                for (binding, key) in context.targets {
                    if eventFlags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                        historyDone = true
                        events.append(FileEvent(path: binding.root, flags: eventFlags, id: ids[i], volumeKey: key)); continue
                    }
                    if let raw, let path = context.directoryHistory ? binding.directoryHistoryPath(raw) : binding.logicalPath(raw) {
                        events.append(FileEvent(path: path, flags: eventFlags, id: ids[i], volumeKey: key,
                            directoryHistory: context.directoryHistory))
                    } else if context.allowOutOfRootMount, let raw,
                              eventFlags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0,
                              eventFlags & UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                                  kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged) == 0 {
                        // A host guard stream on a non-root prefix may receive mount/unmount
                        // notifications for unrelated volumes outside the watched root.
                        events.append(FileEvent(path: raw, flags: eventFlags, id: ids[i], volumeKey: key))
                    } else {
                        // Preserve conservative coverage, but distinguish our path
                        // translation failure from an actual OS buffer overflow.
                        events.append(FileEvent(path: binding.root, flags: UInt32(kFSEventStreamEventFlagUserDropped),
                            id: ids[i], volumeKey: key, mappingFailure: raw.map { String($0.prefix(256)) } ?? "non-string path"))
                    }
                }
            }
            context.handler(events)
            if historyDone { context.history.signal() }
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot) |
            (noDefer ? UInt32(kFSEventStreamCreateFlagNoDefer) : 0) |
            (!directoryHistory && fileEvents ? UInt32(kFSEventStreamCreateFlagFileEvents) : 0)
        let created = perDevice ? FSEventStreamCreateRelativeToDevice(nil, callback, &info, binding.device, [binding.relativeRoot] as CFArray,
            since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since, latency, flags) :
            FSEventStreamCreate(nil, callback, &info, [binding.root] as CFArray,
                since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since, latency, flags)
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
