import AppKit
import Darwin
import FileIndex
import SearchCore
import ServiceManagement

/// The configuration lives beside the existing index, outside the signed bundle.
/// A generation identifies the exact service to which a GUI may attach.
struct BackgroundConfiguration: Codable, Equatable {
    var version = 1
    var generation = UUID()
    var root: String
    var directory: String
    var limit: Int
    var build: String

    func validate() throws {
        guard version == 1, root.hasPrefix("/"), directory.hasPrefix("/"),
              !root.contains("\0"), !directory.contains("\0"),
              (1...20_000_000).contains(limit) else {
            throw SearchError.invalidRequest("Invalid background index configuration")
        }
    }

    func matches(root: String, directory: URL, limit: Int, build: String) -> Bool {
        self.root == root && self.directory == directory.path && self.limit == limit && self.build == build
    }

    static func load(from url: URL) throws -> Self {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SearchError.invalidRequest("Background indexing has not been configured for this copy of AnyFile") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size <= 65_536 else {
            throw SearchError.invalidRequest("Invalid background configuration file")
        }
        let value = try JSONDecoder().decode(Self.self, from: handle.readToEnd() ?? Data())
        try value.validate()
        return value
    }

    func save(to url: URL) throws {
        try validate()
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw SearchError.invalidRequest("Background configuration requires a private folder owned by this user")
        }
        let temporary = parent.appendingPathComponent(".background-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SearchError.invalidRequest("Cannot save background configuration") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(self))
        try handle.synchronize()
        guard rename(temporary.path, url.path) == 0 else {
            throw SearchError.invalidRequest("Cannot replace background configuration")
        }
    }
}

enum BackgroundIndexing {
    static let plistName = "local.anyfile.app.indexer.plist"
    static var service: SMAppService { .agent(plistName: plistName) }
    static var hostBundle: Bundle {
        if Bundle.main.bundleIdentifier == "local.anyfile.app.indexer" {
            // AnyFile.app/Contents/Library/LoginItems/AnyFileIndexer.app
            let host = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            return Bundle(url: host) ?? Bundle.main
        }
        return Bundle.main
    }
    static var available: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && FileManager.default.fileExists(atPath:
            Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path)
    }
    static var configurationURL: URL {
        hostBundle.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AnyFileIndex/background-service.json")
    }
    static var build: String { hostBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development" }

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

/// No search window or result cache is retained by this process. The menu bar
/// makes the ongoing work visible and provides a way to stop it without a GUI.
final class BackgroundAgentDelegate: NSObject, NSApplicationDelegate {
    private let configuration: BackgroundConfiguration
    private var item: NSStatusItem?
    private let worker = DispatchQueue(label: "anyfile.background-agent", qos: .utility)

    init(configuration: BackgroundConfiguration) { self.configuration = configuration }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "doc.text.magnifyingglass", accessibilityDescription: "AnyFile")
        item.button?.toolTip = "AnyFile — Background indexing"
        let menu = NSMenu()
        let title = NSMenuItem(title: "AnyFile · Background Indexing", action: nil, keyEquivalent: "")
        menu.addItem(title)
        let open = NSMenuItem(title: "Open AnyFile", action: #selector(openSearch), keyEquivalent: "")
        open.target = self; menu.addItem(open)
        menu.addItem(.separator())
        let stop = NSMenuItem(title: "Stop Background Indexing", action: #selector(stopIndexing), keyEquivalent: "")
        stop.target = self; menu.addItem(stop)
        item.menu = menu; self.item = item
        worker.async { [configuration] in
            do {
                let directory = URL(fileURLWithPath: configuration.directory)
                let index = try ResidentIndex(store: PersistentIndexStore(directory: directory), root: configuration.root,
                    limit: configuration.limit, reconcileSeconds: configuration.root == "/" ? 3600 : 300,
                    backgroundStartup: true)
                defer { index.stop() }
                let identity = LiveServiceIdentity(mode: "background", root: configuration.root,
                    generation: configuration.generation, build: configuration.build)
                try serveResident(index, directory: directory, identity: identity)
                exit(0)
            } catch {
                fputs("AnyFile background indexer: \(error)\n", stderr)
                exit(1) // launchd applies its restart throttle; no busy retry loop.
            }
        }
    }

    @objc private func openSearch() {
        NSWorkspace.shared.openApplication(at: BackgroundIndexing.hostBundle.bundleURL, configuration: .init()) { _, _ in }
    }

    @objc private func stopIndexing() {
        // SMAppService must be controlled from the containing app. Deliver an
        // explicit URL event to that exact copy, including when it is running.
        let action = URL(string: "anyfile-control://stop-background-indexing")!
        NSWorkspace.shared.open([action], withApplicationAt: BackgroundIndexing.hostBundle.bundleURL,
                                configuration: .init()) { _, _ in }
    }
}
