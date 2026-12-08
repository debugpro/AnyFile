import Foundation
import Darwin
import AnyFileProtocol
import AnyFileRuntime

func runIndexService(_ options: AppOptions) throws {
    _ = try options.serviceOwner()
    try IndexerExecutable.forward(arguments: Array(CommandLine.arguments.dropFirst()))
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
        process.executableURL = try IndexerExecutable.locate()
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
