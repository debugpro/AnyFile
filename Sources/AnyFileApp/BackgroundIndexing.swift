import AppKit
import AnyFileRuntime
import Darwin
import AnyFileProtocol
import ServiceManagement

enum BackgroundIndexing {
    static let plistName = "local.anyfile.app.indexer.plist"
    static var service: SMAppService { .agent(plistName: plistName) }
    static var hostBundle: Bundle { IndexerExecutable.hostBundle }
    static var available: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && FileManager.default.fileExists(atPath:
            Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path)
    }
    static var configurationURL: URL { IndexerExecutable.configurationURL }
    static var build: String { IndexerExecutable.build }

    /// Called only on the lifecycle queue. Unregister completion is needed before
    /// changing a launchd job's executable/configuration and registering it again.
    static func unregister() throws {
        guard service.status == .enabled || service.status == .requiresApproval else { return }
        let done = DispatchSemaphore(value: 0)
        let result = UnregisterResult()
        service.unregister { error in result.error = error; done.signal() }
        guard done.wait(timeout: .now() + 15) == .success else {
            throw SearchError.invalidRequest("Stopping background indexing timed out. Try again in a moment.")
        }
        if let error = result.error { throw error }
    }
    private final class UnregisterResult: @unchecked Sendable { var error: Error? }

    static func connect(root: String, directory: URL, limit: Int) throws -> ServiceSession {
        guard available else { throw SearchError.invalidRequest("AnyFile's background indexer is missing. Download and extract a fresh copy of AnyFile, then open it again.") }
        let previous = try? BackgroundConfiguration.load(from: configurationURL)
        let configuration = try BackgroundRegistration.prepare(previous: previous, root: root, directory: directory,
            limit: limit, build: build, status: { service.status }, stop: unregister,
            save: { try $0.save(to: configurationURL) }, register: { try service.register() })
        return try BackgroundRegistration.connect(status: { service.status }, stop: unregister,
            register: { try service.register() }, open: { try ServiceSession(background: configuration) })
    }
}

/// Registration is separate from client ownership. A normal GUI reconnect must
/// never unregister/restart an unchanged indexer or rewrite its generation.
enum BackgroundRegistration {
    /// An enabled registration may point to a removed/replaced app. Repair it
    /// once only after connection timeout, never when a different live peer owns
    /// the socket. Healthy warm connections must leave the service untouched.
    static func connect<Client>(status: () -> SMAppService.Status, stop: () throws -> Void,
                                register: () throws -> Void, open: () throws -> Client) throws -> Client {
        do { return try open() }
        catch BackgroundConnectionError.unavailable {
            guard status() == .enabled else { throw BackgroundConnectionError.unavailable }
            try stop()
            try register()
            try requireEnabled(status())
            return try open()
        }
    }

    private static func requireEnabled(_ status: SMAppService.Status) throws {
        guard status != .requiresApproval else {
            throw SearchError.invalidRequest("Allow AnyFile in System Settings → General → Login Items & Extensions, then return to AnyFile. Use AnyFile → Background Indexing Settings to open it.")
        }
        guard status == .enabled else { throw BackgroundConnectionError.unavailable }
    }

    static func prepare(previous: BackgroundConfiguration?, root: String, directory: URL, limit: Int, build: String,
                        status: () -> SMAppService.Status, stop: () throws -> Void,
                        save: (BackgroundConfiguration) throws -> Void, register: () throws -> Void) throws -> BackgroundConfiguration {
        let configuration: BackgroundConfiguration
        if previous?.matches(root: root, directory: directory, limit: limit, build: build) == true {
            configuration = previous!
        } else {
            try stop()
            configuration = BackgroundConfiguration(root: root, directory: directory.path, limit: limit, build: build)
            try save(configuration)
        }
        if status() != .enabled && status() != .requiresApproval { try register() }
        try requireEnabled(status())
        return configuration
    }
}
