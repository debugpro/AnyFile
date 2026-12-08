import AppKit
import AnyFileRuntime
import AnyFileProtocol
import ServiceManagement

private final class ResultsTable: NSTableView {
    var openSelection: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { openSelection?() }
        else { super.keyDown(with: event) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSSearchFieldDelegate,
                         NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    private let options: AppOptions
    private var window: NSWindow!
    private let search = NSSearchField()
    private let table = ResultsTable()
    private let resultsScroll = NSScrollView()
    private let accessSetupView = NSStackView()
    private let diskAccessSetup: DiskAccessSetup
    private let sessionFactory: ((URL, String?, Int, Bool) throws -> ServiceSession)?
    private let stopBackgroundService: () throws -> Void
    private var pendingAccessStart: (root: URL, reconcile: Bool)?
    private let rootLabel = NSTextField(labelWithString: "Search This Mac")
    private var rootPath = "/"
    private let resultsLabel = NSTextField(labelWithString: "Search files by name")
    private let emptyLabel = NSTextField(labelWithString: "Choose a folder to get started")
    private let chooseButton = NSButton(title: "Choose Folder…", target: nil, action: nil)
    private let diskButton = NSButton(title: "Search This Mac", target: nil, action: nil)
    private let detailButton = NSButton(title: "Index Details", target: nil, action: nil)
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let revealButton = NSButton(title: "Reveal in Finder", target: nil, action: nil)
    private let lifecycle = DispatchQueue(label: "anyfile.app.lifecycle", qos: .utility)
    private let statusRequests = DispatchQueue(label: "anyfile.app.status", qos: .utility)
    private var session: ServiceSession? // Main-thread reference; process mutations use lifecycle.
    private var ownedSession: ServiceSession? // Accessed only on lifecycle.
    private var epoch = 0
    private var searchPending = false
    private var statusInFlight = false
    private var ready = false
    private var failed = false
    private var quitting = false
    private var backgroundChangeInFlight = false
    private var pendingBackgroundStop = false
    private var usesBackgroundIndexing: Bool {
        options.root == nil && options.directory == nil && Bundle.main.bundleURL.pathExtension == "app"
    }
    private var timer: Timer?
    private var scheduledSearch: DispatchWorkItem?
    private var status: ResidentStatus?
    private let browser = ResultBrowser()
    private var pendingSelection: StableEntryID?
    private var pendingSelectionIsAnchor = false
    private var restoreAnchorOnly = false
    private var refreshViewport: NSPoint?
    private var refreshAnchorRow: Int?
    private var applyingResult = false
    private var scrollObserver: NSObjectProtocol?
    private var lastFailure = ""
    private let dates: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()

    init(options: AppOptions, diskAccessSetup: DiskAccessSetup = DiskAccessSetup(),
         sessionFactory: ((URL, String?, Int, Bool) throws -> ServiceSession)? = nil,
         stopBackgroundService: @escaping () throws -> Void = BackgroundIndexing.unregister) {
        self.options = options; self.diskAccessSetup = diskAccessSetup; self.sessionFactory = sessionFactory
        self.stopBackgroundService = stopBackgroundService
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        browser.onReset = { [weak self] in
            guard let self else { return }
            self.applyingResult = self.browser.hasResult
            self.table.reloadData(); self.updateActions()
        }
        browser.onReady = { [weak self] response in self?.display(response) }
        browser.onError = { [weak self] message in self?.queryFailed(message) }
        browser.onPage = { [weak self] range in
            guard let self else { return }
            let visible = self.table.rows(in: self.table.visibleRect)
            if visible.location != NSNotFound {
                let start = max(range.lowerBound, visible.location)
                let end = min(range.upperBound, visible.location + visible.length)
                if start < end { self.table.reloadData(forRowIndexes: IndexSet(integersIn: start..<end), columnIndexes: IndexSet(integersIn: 0..<4)) }
            }
            self.updateActions()
        }
        search.stringValue = options.query
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(search)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.pollStatus() }
        // Migrate the old directory-only default to whole-disk search once.
        let root = options.root ?? (options.restore ? UserDefaults.standard.string(forKey: "searchScopeV2") : nil) ?? "/"
        if pendingBackgroundStop {
            rootPath = root; quitAndStopIndexing()
        } else { start(root: URL(fileURLWithPath: root, isDirectory: true)) }
    }

    private func buildMenu() {
        let bar = NSMenu()
        func section(_ title: String, _ entries: [(String, Selector?, String, NSEvent.ModifierFlags)]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            for (name, selector, key, flags) in entries {
                if name.isEmpty { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: name, action: selector, keyEquivalent: key)
                item.keyEquivalentModifierMask = flags
                if selector == #selector(NSApplication.terminate(_:)) { item.target = NSApp }
                else if title != "Edit" { item.target = self }
                menu.addItem(item)
            }
            top.submenu = menu; bar.addItem(top)
        }
        section("AnyFile", [("About AnyFile", #selector(about), "", []),
            ("Background Indexing Settings…", #selector(openBackgroundSettings), "", []),
            ("Show Background Indexer in Finder", #selector(revealBackgroundHelper), "", []),
            ("", nil, "", []), ("Quit AnyFile", #selector(NSApplication.terminate(_:)), "q", .command),
            ("Quit AnyFile and Stop Indexing", #selector(quitAndStopIndexing), "q", [.command, .option])])
        section("File", [("Search This Mac", #selector(wholeDisk), "", []), ("Choose Folder…", #selector(chooseRoot), "o", [.command, .shift]),
            ("Open Selected File", #selector(openSelected), "o", .command),
            ("Reveal in Finder", #selector(revealSelected), "r", [.command, .shift]),
            ("Index Details", #selector(showDetails), "i", .command),
            ("Reconnect Index", #selector(restart), "r", .command)])
        section("Edit", [("Undo", Selector(("undo:")), "z", .command),
            ("Cut", #selector(NSText.cut(_:)), "x", .command),
            ("Copy", #selector(NSText.copy(_:)), "c", .command),
            ("Paste", #selector(NSText.paste(_:)), "v", .command),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command)])
        section("Window", [("Search", #selector(focusSearch), "f", .command)])
        NSApp.mainMenu = bar
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 660),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AnyFile"
        window.minSize = NSSize(width: 760, height: 460)
        window.center(); window.delegate = self
        window.isReleasedWhenClosed = false
        let content = window.contentView!
        search.placeholderString = "Search filenames — try *report*.pdf"
        search.font = .systemFont(ofSize: 19)
        search.controlSize = .large
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.setAccessibilityIdentifier("filename-search")
        rootLabel.lineBreakMode = .byTruncatingMiddle
        rootLabel.textColor = .secondaryLabelColor
        rootLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        resultsLabel.font = .systemFont(ofSize: 12)
        resultsLabel.textColor = .secondaryLabelColor
        resultsLabel.lineBreakMode = .byTruncatingTail
        resultsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.textColor = .secondaryLabelColor
        chooseButton.target = self; chooseButton.action = #selector(chooseRoot)
        diskButton.target = self; diskButton.action = #selector(wholeDisk)
        detailButton.target = self; detailButton.action = #selector(showDetails)
        openButton.target = self; openButton.action = #selector(openSelected)
        revealButton.target = self; revealButton.action = #selector(revealSelected)
        for button in [chooseButton, diskButton, detailButton, openButton, revealButton] { button.bezelStyle = .rounded }
        openButton.isEnabled = false; revealButton.isEnabled = false
        let scope = NSStackView(views: [rootLabel, diskButton, chooseButton, detailButton])
        scope.spacing = 12; scope.alignment = .centerY
        let actions = NSStackView(views: [resultsLabel, NSView(), openButton, revealButton])
        actions.spacing = 8; actions.alignment = .centerY
        let scroll = resultsScroll
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        table.delegate = self; table.dataSource = self
        table.rowHeight = 30
        // Color reused visible rows instead of the document-wide alternating
        // background, whose rasterization stalls rapid result replacement.
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.target = self; table.doubleAction = #selector(openSelected)
        table.openSelection = { [weak self] in self?.openSelected() }
        table.setAccessibilityIdentifier("search-results")
        for (id, title, width) in [("name", "Name", 280.0), ("path", "Location", 380.0),
                                   ("size", "Size", 90.0), ("modified", "Date Modified", 205.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title; column.width = width; column.minWidth = id == "size" ? 65 : 120
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id != "modified")
            table.addTableColumn(column)
        }
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main) { [weak self] _ in
                guard let self else { return }
                if !self.applyingResult { self.deferRefreshForInteraction() }
                self.browser.showRows(self.table.rows(in: self.table.visibleRect))
            }
        let container = NSView()
        container.addSubview(scroll); container.addSubview(emptyLabel)
        let setupTitle = NSTextField(labelWithString: "Search your whole Mac")
        setupTitle.font = .systemFont(ofSize: 22, weight: .semibold)
        let setupMessage = NSTextField(wrappingLabelWithString:
            "Allow Full Disk Access before the first scan so macOS does not need to ask separately about protected folders. AnyFile keeps indexing after you close search; you can change this in the AnyFile menu.")
        let setupSteps = NSTextField(wrappingLabelWithString:
            "1. Open System Settings → Privacy & Security → Full Disk Access.\n2. Add this copy of AnyFile and turn it on.\n3. Quit and reopen AnyFile if macOS asks, then continue here.")
        setupMessage.font = .systemFont(ofSize: 14); setupSteps.font = .systemFont(ofSize: 13)
        let settings = NSButton(title: "Open System Settings", target: self, action: #selector(openDiskAccessSettings))
        let enabled = NSButton(title: "I've Enabled Access", target: self, action: #selector(confirmDiskAccessSetup))
        let folder = NSButton(title: "Choose a Folder Instead…", target: self, action: #selector(chooseRoot))
        for button in [settings, enabled, folder] { button.bezelStyle = .rounded }
        let setupActions = NSStackView(views: [settings, enabled]); setupActions.spacing = 12
        accessSetupView.orientation = .vertical; accessSetupView.alignment = .leading; accessSetupView.spacing = 18
        for view in [setupTitle, setupMessage, setupSteps, setupActions, folder] { accessSetupView.addArrangedSubview(view) }
        accessSetupView.identifier = NSUserInterfaceItemIdentifier("disk-access-setup")
        accessSetupView.isHidden = true; container.addSubview(accessSetupView)
        for view in [search, scope, actions, container] { content.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false }
        scroll.translatesAutoresizingMaskIntoConstraints = false; emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        accessSetupView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scope.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            search.topAnchor.constraint(equalTo: scope.bottomAnchor, constant: 14), search.heightAnchor.constraint(equalToConstant: 40),
            actions.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 12),
            container.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 10),
            container.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: container.topAnchor), scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            accessSetupView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            accessSetupView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            accessSetupView.widthAnchor.constraint(equalToConstant: 560),
            setupMessage.widthAnchor.constraint(equalTo: accessSetupView.widthAnchor),
            setupSteps.widthAnchor.constraint(equalTo: accessSetupView.widthAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ] + [scope, search, actions, container].flatMap {
            [$0.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
             $0.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20)]
        })
    }

    @objc private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder"
        panel.message = "Files in this folder and its subfolders will be searchable. Your index stays on this Mac and updates automatically."
        panel.prompt = "Choose Folder"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let root = panel.url else { return }
            self?.start(root: root)
        }
    }

    private func start(root: URL, reconcile: Bool = false) {
        if diskAccessSetup.requiresSetup(for: root.path) {
            presentDiskAccessSetup(root: root, reconcile: reconcile)
            return
        }
        pendingAccessStart = nil; accessSetupView.isHidden = true; resultsScroll.isHidden = false
        search.isEnabled = true; window.makeFirstResponder(search)
        epoch += 1
        let expectedEpoch = epoch
        scheduledSearch?.cancel(); searchPending = false; statusInFlight = false
        session = nil; status = nil; ready = false; failed = false; lastFailure = ""
        browser.invalidate(); pendingSelection = nil
        rootPath = root.path
        rootLabel.stringValue = rootPath == "/" ? "This Mac" : rootPath
        rootLabel.toolTip = rootPath
        resultsLabel.stringValue = ""
        emptyLabel.stringValue = "Preparing your files…"; emptyLabel.isHidden = false
        chooseButton.isEnabled = false; diskButton.isEnabled = false
        let overrideDirectory = options.directory
        let background = usesBackgroundIndexing
        lifecycle.async { [self] in
            ownedSession?.stop(); ownedSession = nil
            let result = Result {
                if let sessionFactory { return try sessionFactory(root, overrideDirectory, options.limit, reconcile || options.reconcile) }
                if background {
                    let canonical = root.resolvingSymlinksInPath().standardizedFileURL.path
                    let directory = try AppIndexStorage.prepare(root: canonical, overrideDirectory: nil)
                    let connected = try BackgroundIndexing.connect(root: canonical, directory: directory, limit: options.limit)
                    if reconcile || options.reconcile {
                        let response = try callResident(LiveRequest(operation: "reconcile"), directory: directory)
                        if let error = response.error { throw SearchError.invalidRequest(error) }
                    }
                    return connected
                }
                return try ServiceSession(root: root, overrideDirectory: overrideDirectory, limit: options.limit,
                                          reconcile: reconcile || options.reconcile)
            }
            if case .success(let new) = result { ownedSession = new }
            DispatchQueue.main.async { [self] in
                guard epoch == expectedEpoch, !quitting else { return }
                chooseButton.isEnabled = true; diskButton.isEnabled = true
                switch result {
                case .success(let new):
                    session = new
                    if options.root == nil && options.directory == nil { UserDefaults.standard.set(new.root, forKey: "searchScopeV2") }
                    pollStatus()
                case .failure(let error):
                    reportFailure(String(describing: error))
                    if background && BackgroundIndexing.service.status == .requiresApproval {
                        showBackgroundApproval()
                    }
                }
            }
        }
    }

    @objc private func openBackgroundSettings() { SMAppService.openSystemSettingsLoginItems() }
    @objc private func revealBackgroundHelper() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Library/LoginItems/AnyFileIndexer.app")])
    }

    private func showBackgroundApproval() {
        let alert = NSAlert(); alert.messageText = "Allow Background Indexing"
        alert.informativeText = "Allow AnyFile in System Settings → General → Login Items & Extensions, then return here. AnyFile starts indexing automatically and keeps your index up to date after you close the search app."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    @objc private func quitAndStopIndexing() {
        guard !backgroundChangeInFlight else { return }
        backgroundChangeInFlight = true
        lifecycle.async { [self] in
            let result = Result { try stopBackgroundService() }
            DispatchQueue.main.async { [self] in
                backgroundChangeInFlight = false
                switch result {
                case .success:
                    // Stop this session only. Every subsequent app launch starts
                    // the background indexer again; no persistent mode switch.
                    MainRunLoop.perform { NSApp.terminate(nil) }
                case .failure(let error): showMessage("Unable to Stop Background Indexing", text: error.localizedDescription)
                }
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if failed, !backgroundChangeInFlight, !quitting, usesBackgroundIndexing, BackgroundIndexing.service.status == .enabled {
            start(root: URL(fileURLWithPath: rootPath))
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        focusSearch(); return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard usesBackgroundIndexing, urls.contains(where: {
            $0.scheme == "anyfile-control" && $0.host == "stop-background-indexing"
        }) else { return }
        if window == nil { pendingBackgroundStop = true }
        else { quitAndStopIndexing() }
    }

    private func presentDiskAccessSetup(root: URL, reconcile: Bool) {
        epoch += 1; scheduledSearch?.cancel(); searchPending = false; statusInFlight = false
        session = nil; status = nil; ready = false; failed = false; lastFailure = ""
        browser.invalidate(); pendingSelection = nil
        lifecycle.async { [self] in ownedSession?.stop(); ownedSession = nil }
        pendingAccessStart = (root, reconcile)
        rootPath = root.path; rootLabel.stringValue = root.path == "/" ? "This Mac" : root.path
        rootLabel.toolTip = root.path; resultsLabel.stringValue = ""
        emptyLabel.isHidden = true; resultsScroll.isHidden = true; accessSetupView.isHidden = false
        search.isEnabled = false; chooseButton.isEnabled = true; diskButton.isEnabled = true
    }

    @objc private func confirmDiskAccessSetup() {
        guard let pending = pendingAccessStart else { return }
        diskAccessSetup.acknowledge()
        start(root: pending.root, reconcile: pending.reconcile)
    }

    @objc private func openDiskAccessSettings() {
        let link = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        if !NSWorkspace.shared.open(link) {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        }
    }

    private func pollStatus() {
        guard !quitting, !failed else { return }
        guard let session, !statusInFlight else { return }
        statusInFlight = true
        let expectedEpoch = epoch
        var statusRequest = LiveRequest(operation: "status"); statusRequest.client = browser.client
        statusRequests.async { [self] in
            let running = session.isRunning
            let failure = running ? "" : session.failureDescription()
            let result = Result { try callResident(statusRequest, directory: session.directory) }
            DispatchQueue.main.async { [self] in
                guard epoch == expectedEpoch, !quitting else { return }
                statusInFlight = false
                guard running else { reportFailure(failure.isEmpty ? "The index service has stopped. Choose File → Reconnect Index to try again." : failure); return }
                switch result {
                case .success(let response):
                    guard let current = response.status, response.error == nil else {
                        reportFailure(response.error ?? "The index service did not return a status."); return
                    }
                    if current.state == "failed" { reportFailure(current.lastError ?? "The index could not be opened."); return }
                    let wasReady = ready
                    ready = current.manifest != nil; updateStatus(current)
                    if !ready && wasReady { browser.invalidate(); updateActions() }
                    let changed = browser.needsRefresh(for: current)
                    // Fast queries should reflect changes promptly; expensive work
                    // still backs off while retaining the displayed generation.
                    let canRefresh = !browser.isBuilding && !browser.isLoadingPage && !searchPending &&
                        Date().timeIntervalSince(browser.lastAttemptFinished) >= browser.liveRefreshDelay
                    if ready && ((!wasReady && !browser.isBuilding && !searchPending) || (changed && canRefresh)) {
                        pendingSelection = selectedHit?.identity
                        pendingSelectionIsAnchor = pendingSelection == nil
                        if pendingSelection == nil {
                            let visible = table.rows(in: table.visibleRect)
                            if visible.location != NSNotFound { pendingSelection = browser.hit(at: visible.location)?.identity }
                        }
                        scheduleSearch(background: browser.hasResult)
                    }
                case .failure(let error):
                    lastFailure = String(describing: error)
                    // launchd may be restarting the agent. Keep polling instead
                    // of making a transient restart a permanent disconnected UI.
                    if ready {
                        ready = false; updateActions()
                    }
                }
            }
        }
    }

    private func updateStatus(_ value: ResidentStatus) {
        // Keep background work in Index Details, without an animated status bar.
        status = value
    }

    private var composing: Bool { (search.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    func controlTextDidChange(_ obj: Notification) {
        scheduledSearch?.cancel(); searchPending = false; pendingSelection = nil
        pendingSelectionIsAnchor = false
        browser.prepareForQuery()
        emptyLabel.isHidden = false
        emptyLabel.stringValue = ready ? "Searching…" : "Your results will appear here when the index is ready."
        if ready { resultsLabel.stringValue = "Searching…" }
        scheduleSearch()
    }

    private func scheduleSearch(background: Bool = false) {
        guard ready, !quitting, !composing else { return }
        scheduledSearch?.cancel(); searchPending = true
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.searchPending = false
            guard !self.composing, let session = self.session, self.ready else { return }
            let descriptor = self.table.sortDescriptors.first
            let sort = descriptor?.key.flatMap(BrowseSort.init(rawValue:))
            self.restoreAnchorOnly = self.pendingSelectionIsAnchor
            let visible = self.table.rows(in: self.table.visibleRect)
            let firstRow = visible.location == NSNotFound ? 0 : visible.location
            self.refreshViewport = background ? self.table.enclosingScrollView?.contentView.bounds.origin : nil
            self.refreshAnchorRow = background ? (self.pendingSelectionIsAnchor ? firstRow : self.table.selectedRow) : nil
            let kept = self.browser.begin(directory: session.directory, query: self.search.stringValue, sort: sort,
                ascending: descriptor?.ascending ?? true, selection: self.pendingSelection,
                preservingResults: background, viewportOffset: firstRow - (self.refreshAnchorRow ?? firstRow))
            self.pendingSelection = nil
            if !kept {
                self.refreshViewport = nil; self.refreshAnchorRow = nil
                let message = "Searching…"
                self.emptyLabel.stringValue = message; self.emptyLabel.isHidden = false
                self.resultsLabel.stringValue = message
            }
        }
        scheduledSearch = work
        // Coalesce notifications in the current main-queue turn without a fixed
        // input delay. ResultBrowser drops retired work before transport.
        DispatchQueue.main.async(execute: work)
    }

    private func display(_ response: LiveResponse) {
        defer { applyingResult = false }
        emptyLabel.stringValue = "No matching files or folders"; emptyLabel.isHidden = browser.total > 0
        let descriptor = table.sortDescriptors.first
        let sortName = ["name": "Name", "path": "Location", "size": "Size", "modified": "Date Modified"][descriptor?.key ?? ""] ?? ""
        let order = descriptor?.ascending == false ? "descending" : "ascending"
        let ordering = descriptor == nil ? "Unsorted" : sortName + " " + order
        let timing = descriptor == nil ? "Search" : "Search + sort"
        resultsLabel.stringValue = "\(browser.total.formatted(.number.locale(Locale(identifier: "en_US")))) \(browser.total == 1 ? "result" : "results") · \(ordering)" + String(format: " · \(timing) %.1f ms", browser.searchElapsedMs ?? 0)
        resultsLabel.toolTip = resultsLabel.stringValue
        let refreshing = refreshViewport != nil
        if let row = response.selectedRow, row >= 0 && row < browser.total {
            if restoreAnchorOnly { table.deselectAll(nil) }
            else { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            if !refreshing { table.scrollRowToVisible(row) }
        } else {
            table.deselectAll(nil)
            if !refreshing && browser.total > 0 { table.scrollRowToVisible(0) }
        }
        if var origin = refreshViewport, let scroll = table.enclosingScrollView {
            if let before = refreshAnchorRow, before >= 0, let after = response.selectedRow {
                origin.y += CGFloat(after - before) * (table.rowHeight + table.intercellSpacing.height)
            }
            let clip = scroll.contentView
            let proposed = NSRect(origin: origin, size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin); scroll.reflectScrolledClipView(clip)
        }
        refreshViewport = nil; refreshAnchorRow = nil
        browser.showRows(table.rows(in: table.visibleRect))
        updateActions()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard ready else { return }
        pendingSelection = selectedHit?.identity
        pendingSelectionIsAnchor = false
        // begin() submits the previous result ID before cancelling its lease,
        // allowing the service to reuse the completed order for direction changes.
        scheduleSearch()
    }

    private func queryFailed(_ message: String) {
        lastFailure = message
        if browser.hasResult {
            updateActions(); return
        }
        table.reloadData(); updateActions()
        emptyLabel.stringValue = "Search is unavailable. Open Index Details for help."; emptyLabel.isHidden = false
        resultsLabel.stringValue = "Search unavailable"
    }

    private func reportFailure(_ message: String) {
        failed = true; ready = false; lastFailure = message
        chooseButton.isEnabled = true; diskButton.isEnabled = true
        emptyLabel.stringValue = "Your index is unavailable. Open Index Details for help."; emptyLabel.isHidden = false
        browser.invalidate(); updateActions()
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard row >= 0 else { return }
        let colors = NSColor.alternatingContentBackgroundColors
        rowView.backgroundColor = colors[row % colors.count]
    }

    func numberOfRows(in tableView: NSTableView) -> Int { browser.total }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < browser.total, let id = tableColumn?.identifier else { return nil }
        let hit = browser.hit(at: row)
        let field = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? NSTextField(labelWithString: "")
        field.identifier = id; field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = id.rawValue == "path" ? .byTruncatingMiddle : .byTruncatingTail
        field.textColor = id.rawValue == "name" ? .labelColor : .secondaryLabelColor
        guard let hit else {
            field.stringValue = id.rawValue == "name" ? "Loading…" : ""
            field.toolTip = nil; return field
        }
        switch id.rawValue {
        case "name": field.stringValue = (hit.isDirectory == true ? "▸ " : "") + (hit.path as NSString).lastPathComponent
        case "path": field.stringValue = (hit.path as NSString).deletingLastPathComponent
        case "size":
            field.stringValue = hit.isDirectory == true ? "—" : hit.size.map { Int64(clamping: $0).formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US"))) } ?? "—"
        default: field.stringValue = hit.modificationSeconds.map { dates.string(from: Date(timeIntervalSince1970: Double($0))) } ?? "—"
        }
        field.toolTip = hit.path
        return field
    }

    private func deferRefreshForInteraction() {
        guard browser.hasResult, browser.isBuilding else { return }
        browser.cancelRefresh(); refreshViewport = nil; refreshAnchorRow = nil
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !applyingResult { deferRefreshForInteraction() }
        updateActions()
    }
    private var selectedHit: LiveHit? {
        guard ready, browser.query == search.stringValue else { return nil }
        return browser.hit(at: table.selectedRow)
    }
    private func updateActions() { openButton.isEnabled = selectedHit != nil; revealButton.isEnabled = selectedHit != nil }

    @objc private func openSelected() {
        guard let hit = selectedHit else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(URL(fileURLWithPath: hit.path), configuration: configuration) { [weak self] _, error in
            if let error { DispatchQueue.main.async { self?.showMessage("Unable to Open File", text: error.localizedDescription) } }
        }
    }

    @objc private func revealSelected() {
        guard let hit = selectedHit else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: hit.path)])
    }

    @objc private func focusSearch() { window.makeKeyAndOrderFront(nil); window.makeFirstResponder(search); search.selectText(nil) }
    @objc private func wholeDisk() { start(root: URL(fileURLWithPath: "/", isDirectory: true)) }
    @objc private func restart() { start(root: URL(fileURLWithPath: rootPath, isDirectory: true), reconcile: true) }
    @objc private func about() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development build"
        showMessage("AnyFile", text: "Version \(version)\nFast file search for your Mac.\nYour files and index stay on your Mac.")
    }

    @objc private func showDetails() {
        let locale = Locale(identifier: "en_US")
        var lines = ["Search scope: \(rootPath)",
            "Search by part of a filename, or use * and ? to match a full filename. * matches any number of characters; ? matches one Unicode character.",
            "All matches are available as you scroll. Results use index order until you click a column heading. Names use natural numeric order; equal values use the full path as a stable tie-breaker."]
        if session?.isBackground == true {
            lines.append("Background indexing: running. Closing or quitting the search app keeps the index up to date.")
        } else if usesBackgroundIndexing {
            lines.append(failed ? "Background indexing: unavailable. Reopen AnyFile to retry."
                : "Background indexing: connecting…")
        } else {
            lines.append("Indexing runs only during this diagnostic session.")
        }
        if session?.isBackground == true {
            lines.append("If protected folders are missing, allow Full Disk Access for AnyFile Indexer too. Use AnyFile → Show Background Indexer in Finder to locate it, then File → Reconnect Index after granting access.")
        }
        if let status, let manifest = status.manifest {
            lines += ["Indexed items: \(manifest.entryCount.formatted(.number.locale(locale)))",
                      "Last updated: \(dates.string(from: manifest.completedAt))",
                      "File changes may take a moment to appear in search results."]
            lines.append("Recovery: \(status.recovery)")
            if let path = status.storageRelocationFrom {
                lines.append("Previous index location: \(path)")
                lines.append("Items checked after moving the index: \(status.storageRelocationInspectedEntries ?? 0)")
            }
            if status.state == "scanning" || status.reconciling == true {
                lines.append("Checking files in the background: \((status.scannedEntries ?? 0).formatted(.number.locale(locale))) items checked.")
            }
            if status.restoringIdentities == true { lines.append("The saved file list is available. Live updates are being prepared.") }
            if status.replayingHistory == true { lines.append("Catching up with changes made while AnyFile was closed.") }
            if status.compacting == true { lines.append("The index is being optimized in the background.") }
            if status.resumedFromHistory == true {
                lines.append("The saved index was restored and changes were recovered from file system history.")
                if let scopes = status.startupRescanScopes, !scopes.isEmpty {
                    lines.append("Checked \(scopes.count) locations whose file system history was unavailable.")
                }
            }
            lines.append("Full checks this session: \(status.fullScans)")
            if let ms = status.searchableAfterMs { lines.append(String(format: "Index ready after: %.2f seconds", ms / 1000)) }
            lines += IndexPreparationDetails.stageLines(for: status)
            let coverage = manifest.coverage
            if coverage.isPartial { lines.append("Some locations are unavailable or the index capacity was reached. Live updates can still continue.") }
            if coverage.errors > 0 {
                lines.append("\nUnavailable items: \(coverage.errors). Showing up to 20 examples:")
                lines += coverage.samples.map { "\($0.path)\n\($0.message)" }
                lines.append("\nTo search protected folders, add AnyFile in System Settings → Privacy & Security → Full Disk Access, then choose File → Reconnect Index.")
            }
            if coverage.reachedLimit { lines.append("\nThe index capacity (\(status.entryLimit.map { $0.formatted(.number.locale(locale)) } ?? "configured limit") items) was reached. Some results are missing. This is separate from result paging.") }
            if !coverage.excludedPaths.isEmpty { lines.append("\nExcluded locations (index storage, virtual devices and duplicate volume paths):\n" + coverage.excludedPaths.joined(separator: "\n")) }
            if let error = status.lastError { lines.append("\nUpdate error: \(error)") }
            if let error = status.maintenanceError { lines.append("\nIndex maintenance error: \(error)") }
        } else {
            if failed { lines.append("The index is not connected.") }
            else { lines += IndexPreparationDetails.lines(for: status) }
            lines.append("AnyFile prepares an index on first launch. You can type a search while it works. On later launches, it restores the saved index and catches up with changes when file system history is available.")
        }
        if !lastFailure.isEmpty { lines.append("\nLast error: \(lastFailure)") }
        if let session { lines.append("\nIndex storage: \(session.directory.path)") }
        let panel = NSAlert(); panel.messageText = "Index Details"; panel.addButton(withTitle: "Close")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 620, height: 320))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false; text.isSelectable = true; text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.isHorizontallyResizable = false; text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true; text.string = lines.joined(separator: "\n")
        scroll.documentView = text; panel.accessoryView = scroll
        panel.beginSheetModal(for: window)
    }

    private func showMessage(_ title: String, text: String) {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = text
        alert.beginSheetModal(for: window)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(quitAndStopIndexing) || menuItem.action == #selector(openBackgroundSettings) {
            return usesBackgroundIndexing && !backgroundChangeInFlight
        }
        if menuItem.action == #selector(openSelected) || menuItem.action == #selector(revealSelected) { return selectedHit != nil }
        if menuItem.action == #selector(chooseRoot) || menuItem.action == #selector(wholeDisk) || menuItem.action == #selector(restart) { return chooseButton.isEnabled }
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.moveDown(_:)), browser.total > 0 {
            window.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0); return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if selectedHit != nil { openSelected() }
            else if browser.total > 0 { window.makeFirstResponder(table); table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
            return true
        }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        quitting = true; epoch += 1; scheduledSearch?.cancel(); timer?.invalidate(); browser.invalidate()
        window.orderOut(nil)
        browser.whenTransportDrained { [self] in
            lifecycle.async { [self] in
                ownedSession?.stop(); ownedSession = nil
                MainRunLoop.perform { sender.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }
}
