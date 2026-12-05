import Foundation
import Darwin
import FileIndex
import SearchCore

struct AppOptions {
    var root: String?
    var directory: String?
    var query = ""
    var restore = true
    var service = false
    var backgroundAgent = false
    var parent: Int32?
    var limit = 20_000_000
    var reconcile = false

    init(_ arguments: [String]) throws {
        var i = 0
        while i < arguments.count {
            let key = arguments[i]
            if key.hasPrefix("-psn_") { i += 1; continue }
            if key == "--index-service" { service = true; i += 1; continue }
            if key == "--background-agent" { backgroundAgent = true; i += 1; continue }
            if key == "--no-restore" { restore = false; i += 1; continue }
            if key == "--reconcile" { reconcile = true; i += 1; continue }
            guard ["--root", "--db", "--query", "--parent-pid", "--limit"].contains(key), i + 1 < arguments.count else {
                throw SearchError.invalidRequest("Unknown or incomplete option: \(key)")
            }
            let value = arguments[i + 1]
            switch key {
            case "--root": root = value
            case "--db": directory = value
            case "--query": query = value
            case "--limit":
                guard let number = Int(value), (1...20_000_000).contains(number) else { throw SearchError.invalidRequest("Invalid entry limit") }
                limit = number
            default:
                guard let pid = Int32(value), pid > 1 else { throw SearchError.invalidRequest("Invalid parent PID") }
                parent = pid
            }
            i += 2
        }
        guard !(service && backgroundAgent), !backgroundAgent || parent == nil else {
            throw SearchError.invalidRequest("Conflicting service modes")
        }
    }
}

func runIndexService(_ options: AppOptions) throws {
    guard let root = options.root, let directory = options.directory, let parent = options.parent,
          getppid() == parent else { throw SearchError.invalidRequest("The index service requires its owning app") }
    // Also covers an app crash or SIGKILL. Register before opening the index, then recheck
    // to close the race between the initial parent check and source activation.
    let owner = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global(qos: .utility))
    owner.setEventHandler { kill(getpid(), SIGTERM) }
    owner.resume()
    defer { owner.cancel() }
    guard getppid() == parent else { return }
    let index = try ResidentIndex(store: PersistentIndexStore(directory: URL(fileURLWithPath: directory)), root: root,
        limit: options.limit, reconcileSeconds: root == "/" ? 3600 : 300, backgroundStartup: true, forceReconcile: options.reconcile)
    defer { index.stop() }
    try withExtendedLifetime(owner) { try serveResident(index, directory: URL(fileURLWithPath: directory)) }
}

/// Process ownership lives on the app's serial lifecycle queue. IPC uses separate queues.
final class ServiceSession {
    let root: String
    let directory: URL
    let logURL: URL
    let process: Process?
    let isBackground: Bool
    var isRunning: Bool { process?.isRunning ?? isBackground }
    private let log: FileHandle?
    private let exited = DispatchSemaphore(value: 0)

    init(root: URL, overrideDirectory: String?, limit: Int, reconcile: Bool = false) throws {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL.path
        isBackground = false
        directory = try AppIndexStorage.prepare(root: self.root, overrideDirectory: overrideDirectory)
        logURL = directory.appendingPathComponent("app-service.log")
        // Overwrite only our own bounded diagnostic log; never a user-selected source file.
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SearchError.invalidRequest("Cannot open service log: \(String(cString: strerror(errno)))") }
        log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let process = Process(); self.process = process
        process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--index-service", "--root", self.root, "--db", directory.path, "--parent-pid", String(getpid()), "--limit", String(limit)]
        if reconcile { process.arguments!.append("--reconcile") }
        process.standardOutput = log
        process.standardError = log
        let exited = self.exited
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
    }

    init(background configuration: BackgroundConfiguration) throws {
        root = configuration.root; directory = URL(fileURLWithPath: configuration.directory)
        logURL = directory.appendingPathComponent("app-service.log")
        process = nil; log = nil; isBackground = true
        let directory = self.directory
        try BackgroundConnection.wait(configuration: configuration,
            readIdentity: { try callResident(LiveRequest(operation: "status"), directory: directory).service })
    }

    func stop() {
        // Closing a client never stops a launchd-owned indexer.
        if let process { ServiceShutdown.stop(process, exited: exited) }
        try? log?.close()
    }

    func failureDescription() -> String {
        let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return String(text.suffix(3000))
    }
}

enum BackgroundConnectionError: Error, LocalizedError, CustomStringConvertible {
    case unavailable
    case differentService

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "AnyFile could not start its background indexer. Keep AnyFile in its current folder and reopen it to retry. If macOS has blocked background activity, allow AnyFile in System Settings → General → Login Items & Extensions."
        case .differentService:
            return "Another copy of AnyFile is using this index. Quit that copy and reopen AnyFile."
        }
    }
    var description: String { errorDescription! }
}

enum BackgroundConnection {
    static func wait(configuration: BackgroundConfiguration,
                     readIdentity: () throws -> LiveServiceIdentity?,
                     now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                     pause: () -> Void = { Thread.sleep(forTimeInterval: 0.1) },
                     timeout: Double = 12) throws {
        let deadline = now() + timeout
        while true {
            let identity: LiveServiceIdentity?
            do { identity = try readIdentity() }
            catch {
                guard now() < deadline else { throw BackgroundConnectionError.unavailable }
                pause(); continue
            }
            guard let identity, identity.mode == "background", identity.root == configuration.root,
                  identity.generation == configuration.generation, identity.build == configuration.build else {
                throw BackgroundConnectionError.differentService
            }
            return
        }
    }
}

enum ServiceShutdown {
    /// Committed segments and checkpoints are already durable. Give a busy
    /// helper a short graceful window, then use the same crash-safe recovery
    /// path as an unexpected app exit instead of holding the UI for12 seconds.
    static func stop(_ process: Process, exited: DispatchSemaphore, graceSeconds: Double = 1) {
        guard process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + graceSeconds) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}
