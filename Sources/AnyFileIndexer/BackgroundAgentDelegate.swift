import AppKit
import FileIndex
import SearchCore
import AnyFileRuntime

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
                    backgroundStartup: true, persistenceSeconds: 180)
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
        NSWorkspace.shared.openApplication(at: IndexerExecutable.hostBundle.bundleURL, configuration: .init()) { _, _ in }
    }

    @objc private func stopIndexing() {
        // SMAppService must be controlled from the containing app. Deliver an
        // explicit URL event to that exact copy, including when it is running.
        let action = URL(string: "anyfile-control://stop-background-indexing")!
        NSWorkspace.shared.open([action], withApplicationAt: IndexerExecutable.hostBundle.bundleURL,
                                configuration: .init()) { _, _ in }
    }
}
