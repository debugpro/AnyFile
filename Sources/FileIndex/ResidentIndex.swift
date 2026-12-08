import Foundation
import Darwin
import CoreServices
import SearchCore



struct ResidentTestHooks {
    var deviceHistoryBoundary: ((Int32, TimeInterval) -> UInt64)?
    var journalBoundarySeed: ((RootBinding, String) -> UInt64)?
    var snapshotRestored: (() -> Void)?
    var backgroundScanned: (() -> Void)?
    var compactionPreparing: (() -> Void)?
    var storageCompressionPreparing: (() -> Void)?
    var forceHostEvents = false
    var forceVolumeEvents = false
    var historyReplayed: (() -> Void)?
    var eventsObserved: (([FileEvent]) -> Void)?
    var deviceRebasePrepared: (() -> Void)?
    var committedTreeRetained: ((Int) -> Void)?
    /// Deterministic inbox tests inject events explicitly. Real streams may
    /// legitimately coalesce startup writes into an ancestor/root repair event.
    var suppressNativeEvents = false
    var reconciliationPlanChosen: ((Bool) -> Void)?
    var recordReconciliationPlanChosen: ((Bool) -> Void)?
    var changeCaptureBudget: ChangePathBudget? = .resident
    var incrementalCoordinatePlanChosen: ((Bool) -> Void)?
    var incrementalBatchFinished: ((ResidentStatus) -> Void)?
}

/// Serialized updates and a short publication lock. Search owns a complete immutable generation.
public final class ResidentIndex {
    public let root: String
    public let directory: URL
    private let limit: Int
    private let strict: Bool
    private let backgroundWork: Bool
    private let forceReconcile: Bool
    private let hooks: ResidentTestHooks
    private let queue = DispatchQueue(label: "anyfile.index-updates", qos: .utility, autoreleaseFrequency: .workItem)
    private let scanQueue = DispatchQueue(label: "anyfile.reconciliation", qos: .utility, autoreleaseFrequency: .workItem)
    private let compactionQueue = DispatchQueue(label: "anyfile.compaction", qos: .utility, autoreleaseFrequency: .workItem)
    private var memoryReclamationQueued = false
    private var compactionID: UUID?
    private var storageCompressionID: UUID?
    private var storageCompressionControl: CompressionControl?
    private var lastStorageCompressionAttempt: String?
    private var lastCompactionAttempt: SnapshotToken?
    private var reconciliationID: UUID?
    private var reconciliationPaths = Set<String>()
    private var reconciliationShallowPaths = Set<String>()
    private var reconciliationInvalidated = false
    private let publication = NSLock()
    private var current: PagedFileIndexSnapshot?
    private var info = ResidentStatus()
    private var writer: IndexWriter?
    private var watcher: FileEvents?
    private var volumeWatcher: VolumeFileEvents?
    private var directoryHistoryWatcher: FileEvents?
    private var timer: DispatchSourceTimer?
    private var tree: IncrementalTree?
    private var dirty = Set<String>()
    private var shallowDirty = Set<String>()
    private var verifiedDeletionPaths: Set<String>?
    private var full = false
    private var scheduled = false
    private var pendingCheckpoint: RecoveryState?
    private var checkpointScheduled = false
    private var lastCheckpointAt: Double = 0
    private var stopped = false
    private let ingressLock = NSLock()
    private var incoming: [String: UInt32] = [:]
    private var incomingShallow = Set<String>()
    private var incomingFull = false
    private var drainQueued = false
    private var incomingID: UInt64 = 0
    private var incomingVolumeIDs: [String: UInt64] = [:]
    private var incomingVolumeKeys = Set<String>()
    private var streamEpoch = UUID()
    private var pendingID: UInt64 = 0
    private var watchStartID: UInt64 = 0
    private var deviceBoundaryCutoff: TimeInterval?
    private var binding: RootBinding?
    private var identityBinding: RootBinding?
    private var lastFullScan = Date.distantPast
    private var perDevice = true
    private var hostScope: HostEventScope?
    private var volumeScope: VolumeEventScope?
    private var volumeStart: VolumeEventCheckpoint?
    private var pendingVolumeIDs: [String: UInt64] = [:]
    private var usesVolumeEvents: Bool { !hooks.forceHostEvents && (root == "/" || hooks.forceVolumeEvents) }
    private var recoveryValidated = false
    private var deviceRebaseInProgress = false
    private var lastMigrationAttempt: SnapshotToken?
    private var eventExclusions: [String] = [] // Initialized before any stream is started.

    public convenience init(store: PersistentIndexStore, root path: String, limit: Int = 1_000_000,
                strict: Bool = false, reconcileSeconds: Double = 300, backgroundStartup: Bool = false,
                forceReconcile: Bool = false) throws {
        try self.init(store: store, root: path, limit: limit, strict: strict,
                      reconcileSeconds: reconcileSeconds, backgroundStartup: backgroundStartup, hooks: ResidentTestHooks(),
                      forceReconcile: forceReconcile)
    }
    init(store: PersistentIndexStore, root path: String, limit: Int, strict: Bool,
         reconcileSeconds: Double, backgroundStartup: Bool, hooks: ResidentTestHooks, forceReconcile: Bool = false) throws {
        guard limit > 0, reconcileSeconds >= 1 else { throw invalidIndex("invalid resident configuration") }
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve root") }
        root = String(cString: resolved); free(resolved)
        directory = store.directory; self.limit = limit; self.strict = strict
        backgroundWork = backgroundStartup; self.hooks = hooks
        self.forceReconcile = forceReconcile
        writer = try IndexWriter(directory: store.directory)
        eventExclusions = [writer!.storage] + (root == "/" ? WholeDiskLayout.exclusions : [])
        info.entryLimit = limit
        if backgroundStartup {
            queue.async(qos: .userInitiated) { [weak self] in
                guard let self else { return }
                do { try self.bootstrap(reconcileSeconds: reconcileSeconds) }
                catch { self.updateInfo { $0.state = "failed"; $0.lastError = String(describing: error) } }
            }
        } else { try queue.sync { try autoreleasepool { try bootstrap(reconcileSeconds: reconcileSeconds) } } }
    }

    private func bootstrap(reconcileSeconds: Double) throws {
        let store = PersistentIndexStore(directory: directory)
        let active = try RootBinding.capture(root)
        // Capture changes while the saved snapshot is being decoded, not only afterwards.
        let useDevice = root != "/" && !hooks.forceHostEvents && !usesVolumeEvents
        if backgroundWork { try startWatcher(binding: active, perDevice: useDevice) }
        var restored: RecoveryState?
        do {
            let recoveryBegan = monotonicMilliseconds()
            let savedState = try writer!.recoveryHeader()
            let deviceScope = usesVolumeEvents && !forceReconcile ?
                try? VolumeEventScope.capture(root: root, storage: writer!.storage) : nil
            let deviceRemapping: VolumeDeviceRemapping? = savedState.flatMap { saved in
                guard let deviceScope, let plan = try? VolumeDeviceRemapping(saved: saved,
                    currentBinding: active, current: deviceScope), plan.translation.changesNumbers,
                    plan.checkpoint.canResume(in: deviceScope, currentEventIDs: deviceScope.cursorCeilings()) else { return nil }
                return plan
            }
            if var state = savedState, state.binding.preservesIdentity(active) || deviceRemapping != nil {
                var mappedStages: [String: Double] = [:]
                var loaded = try store.loadTree(profile: { mappedStages = $0 })
                guard loaded.manifest.token == state.token, loaded.manifest.root == root else { throw invalidIndex("recovery snapshot mismatch") }
                if var snapshot = loaded.mappedSnapshot {
                    guard let identities = snapshot.identities, identities.token == state.token,
                          identities.session == state.session, identities.nextID == state.nextID else {
                        throw invalidIndex("mapped recovery identity header mismatch")
                    }
                    var searchableAt: Double?, deviceRebaseMs: Double?
                    if let plan = deviceRemapping {
                        guard !loaded.manifest.coverage.reachedLimit, loaded.manifest.entryCount <= limit,
                              plan.checkpoint.scope.isCurrent() else { throw invalidIndex("device rebase scope no longer valid") }
                        let viewBegan = monotonicMilliseconds()
                        loaded.tree.entries = try loaded.tree.entries.remappingDevices(plan.translation)
                        let projectedIDs = try identities.rebindingRecords(to: loaded.tree.entries)
                        let pages = try snapshot.pages.map { try $0.rebinding(to: loaded.tree.entries) }
                        let projected = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: pages,
                            memoryUpdate: snapshot.memoryUpdate, identities: projectedIDs)
                        searchableAt = monotonicMilliseconds() - recoveryBegan
                        // Queries can read this bounded projection while the durable
                        // base is rewritten. Never mix a new-number delta with an
                        // old-number base, and never prepare compaction of this view.
                        deviceRebaseInProgress = true
                        defer { deviceRebaseInProgress = false }
                        updateInfo { $0.replayingHistory = true; $0.searchableAfterMs = searchableAt
                            $0.recovery = "rebasing persisted volume device numbers" }
                        publish(projected); hooks.deviceRebasePrepared?()
                        let position = RecoveryPosition(binding: plan.binding, eventID: state.eventID,
                            lastFullScan: state.lastFullScan, volumeCheckpoint: plan.checkpoint)
                        let newState = position.state(token: try writer!.nextToken(), identities: projectedIDs)
                        loaded = try writer!.commitMapped(pages: pages, identities: projectedIDs, root: root,
                            coverage: snapshot.manifest.coverage, token: newState.token,
                            startedAt: snapshot.manifest.startedAt, recovery: newState, mode: "deviceRebase")
                        snapshot = loaded.mappedSnapshot!; state = newState
                        deviceRebaseMs = monotonicMilliseconds() - viewBegan
                    } else if !state.binding.preservesIdentity(active) {
                        throw invalidIndex("device change lacks a mapped recovery plan")
                    }
                    tree = loaded.tree; identityBinding = state.binding; lastFullScan = state.lastFullScan
                    let elapsed = monotonicMilliseconds() - recoveryBegan
                    updateInfo { $0.recoveryStageMs = ["mappedBaseAndTails": elapsed - (deviceRebaseMs ?? 0)]
                        $0.recoveryStageMs?.merge(mappedStages) { _, new in new }
                        if let deviceRebaseMs { $0.recoveryStageMs?["deviceRebase"] = deviceRebaseMs }
                        $0.searchableAfterMs = searchableAt ?? elapsed; $0.restoringIdentities = false
                        $0.recoverySearchRows = SearchColumnReuseReport(copiedRows: snapshot.count, normalizedRows: 0) }
                    publish(snapshot); hooks.snapshotRestored?(); restored = state
                } else {
                guard state.binding.preservesIdentity(active) else { throw invalidIndex("legacy recovery device changed") }
                let replayAt = monotonicMilliseconds()
                let (pages, reuse, _) = try PagedFileIndexSnapshot.restoring(loaded.tree, columns: loaded.columns, capturePaths: false)
                let pagesAt = monotonicMilliseconds()
                let memory = MemoryUpdateReport(pages: pages.count, reusedPages: 0, rebuiltRows: loaded.tree.entries.count,
                                               rebuiltSearchRows: loaded.tree.entries.count)
                if backgroundWork {
                    // File data has passed segment checksums and hierarchy validation. Stable
                    // identity data is still untrusted: expose read-only rows, never updates.
                    updateInfo { $0.restoringIdentities = true; $0.searchableAfterMs = pagesAt - recoveryBegan }
                    publish(PagedFileIndexSnapshot(manifest: loaded.manifest, pages: pages, memoryUpdate: memory, identities: nil))
                    hooks.snapshotRestored?()
                }
                var identityStages: [String: Double] = [:]
                let recordsAt = monotonicMilliseconds()
                var bindingRows: IdentityBindingReport?
                let identities = try writer!.restoreIdentities(state: state, tree: &loaded.tree,
                    profile: { identityStages = $0 },
                    report: { bindingRows = $0 })
                let identitiesAt = monotonicMilliseconds()
                // Identity restoration may COW the record pages retained by the
                // provisional reader. Publish views of the verified records;
                // obsolete pages live only as long as an actual old query.
                let verifiedPages = try pages.map { try $0.rebinding(to: loaded.tree.entries) }
                let snapshot = PagedFileIndexSnapshot(manifest: loaded.manifest, pages: verifiedPages, memoryUpdate: memory, identities: identities)
                tree = loaded.tree; identityBinding = state.binding; lastFullScan = state.lastFullScan
                updateInfo { $0.recoveryStageMs = ["decodeReplay": replayAt - recoveryBegan, "pages": pagesAt - replayAt,
                    "identityRead": recordsAt - pagesAt, "identities": identitiesAt - recordsAt]
                    $0.recoveryStageMs?.merge(identityStages) { _, new in new }
                    $0.recoverySearchRows = reuse; $0.recoveryIdentityRows = bindingRows
                    $0.searchableAfterMs = backgroundWork ? pagesAt - recoveryBegan : identitiesAt - recoveryBegan }
                publish(snapshot)
                updateInfo { $0.restoringIdentities = false }
                restored = state
                }
            } else if savedState != nil {
                updateInfo { $0.recovery = "full reconciliation: watched root identity or device changed" }
            }
        } catch {
            // Corrupt/mismatched recovery metadata is rebuildable; never trust its cursor.
            tree = nil
            publication.lock(); current = nil; info.manifest = nil; info.identitySession = nil; publication.unlock()
            updateInfo { $0.restoringIdentities = false; $0.searchableAfterMs = nil
                $0.replayingHistory = false
                $0.recovery = "full reconciliation: invalid saved recovery state (\(error))" }
        }
        let activeVolumeScope = usesVolumeEvents ? try? VolumeEventScope.capture(root: root, storage: writer!.storage) : nil
        if !forceReconcile, let state = restored, let scope = activeVolumeScope, let current,
           let relocation = try? VolumeStorageRelocation(saved: state, binding: active, current: scope,
               manifest: current.manifest, limit: limit, currentEventIDs: scope.cursorCeilings()) {
            do {
                var replacement = tree!
                let inspected = try replacement.refresh(paths: [], limit: limit, bestEffort: !strict,
                    relocatingStorageFrom: relocation.previousStorage, changeBudget: hooks.changeCaptureBudget)
                guard scope.isCurrent() else { throw invalidIndex("volume scope changed during storage relocation") }
                let position = RecoveryPosition(binding: state.binding, eventID: state.eventID,
                    lastFullScan: state.lastFullScan, volumeCheckpoint: relocation.checkpoint)
                let snapshot: PagedFileIndexSnapshot
                let changes = try ReconciliationDeltaBatch.incremental(from: tree!, to: replacement)
                hooks.incrementalCoordinatePlanChosen?(replacement.requiresCoordinateChanges)
                if !changes.isEmpty || replacement.coverage != current.manifest.coverage {
                    snapshot = try writer!.commitPaged(previous: current, replacement: replacement,
                        changes: changes,
                        token: writer!.nextToken(), startedAt: Date(), position: position)
                    if let identities = snapshot.identities { replacement.entries = identities.entryTable }
                    installCommittedTree(&replacement)
                    publish(snapshot)
                } else {
                    snapshot = current
                    try writer!.savePosition(position.state(token: snapshot.manifest.token, identities: snapshot.identities!))
                }
                restored = position.state(token: snapshot.manifest.token, identities: snapshot.identities!)
                updateInfo { $0.storageRelocationFrom = relocation.previousStorage
                    $0.storageRelocationInspectedEntries = inspected }
            } catch {
                // Leave the old checkpoint ineligible for the new path. Normal
                // full reconciliation remains the fallback for an uncertain repair.
                updateInfo { $0.recovery = "full reconciliation: storage relocation repair failed (\(error))" }
            }
        }
        // Restoring validated rows also restores their durable checkpoint. An
        // empty replay may now defer its next checkpoint write, so status must
        // not depend on that otherwise unnecessary write to initialize cursors.
        if let restored {
            updateInfo {
                $0.durableEventID = restored.eventID
                $0.durableVolumeCursors = restored.volumeCheckpoint?.cursors
            }
        }
        let activeHostScope = useDevice || usesVolumeEvents ? nil : try? HostEventScope.capture(root: root, storage: writer!.storage)
        let resumable = !forceReconcile && restored.flatMap { state in current.map { snapshot in
            usesVolumeEvents ? state.canResumeVolumes(binding: active, scope: activeVolumeScope, manifest: snapshot.manifest,
                limit: limit, currentEventIDs: activeVolumeScope?.cursorCeilings() ?? [:]) :
                useDevice ? state.canResume(binding: active, manifest: snapshot.manifest, limit: limit, interval: reconcileSeconds) :
                state.canResumeHost(binding: active, scope: activeHostScope, manifest: snapshot.manifest,
                    limit: limit, interval: reconcileSeconds, currentEventID: FSEventsGetCurrentEventId())
        } } == true
        if resumable, let restored {
            let historyBegan = monotonicMilliseconds()
            try startWatcher(binding: active, since: usesVolumeEvents ? nil : restored.eventID, perDevice: useDevice,
                             volumeCheckpoint: usesVolumeEvents ? restored.volumeCheckpoint : nil)
            let history = usesVolumeEvents ? "independent per-volume" : useDevice ? "per-volume" : "same-boot host"
            updateInfo { $0.state = "catchingUp"; $0.replayingHistory = true
                $0.recovery = "replaying persisted \(history) event history" }
            let fileHistoryReady = volumeWatcher?.waitForHistory() ?? watcher!.waitForHistory()
            let directoryHistoryReady = directoryHistoryWatcher?.waitForHistory() ?? true
            if fileHistoryReady && directoryHistoryReady {
                hooks.historyReplayed?()
                // HistoryDone separates stored events from live delivery; it does
                // not flush the daemon's latency buffer. A historical source path
                // may already be absent while its rename destination is still in
                // that buffer. Apply both together before retiring stable IDs.
                // Call off the event callback queues, whose handlers only enqueue.
                if let volumeWatcher {
                    volumeWatcher.flushPendingEvents()
                    volumeWatcher.finishDirectoryHistory()
                } else {
                    directoryHistoryWatcher?.flushPendingEvents()
                    watcher?.flushPendingEvents()
                    directoryHistoryWatcher?.finishDirectoryHistory(); directoryHistoryWatcher = nil
                }
                drainInbox(scheduleWork: false)
                if usesVolumeEvents {
                    if volumeScope != restored.volumeCheckpoint?.scope || volumeScope?.isCurrent() != true { full = true }
                    let scopes = volumeScope?.rescanPaths ?? []
                    for path in scopes { if let path = tree?.normalizedEventPath(path) { dirty.insert(path) } }
                    updateInfo { $0.startupRescanScopes = scopes }
                } else if !useDevice {
                    // Mounts/journals may change during decoding or replay. Do not use
                    // a checkpoint accepted against the earlier inventory in that case.
                    if hostScope != restored.hostScope || hostScope != (try? HostEventScope.capture(root: root, storage: writer!.storage)) { full = true }
                    let scopes = hostScope?.rescanPaths ?? []
                    for path in scopes { if let path = tree?.normalizedEventPath(path) { dirty.insert(path) } }
                    updateInfo { $0.startupRescanScopes = scopes }
                }
                if full {
                    updateInfo { $0.recovery = "full reconciliation: historical events require rescan" }
                    try startWatcher(perDevice: useDevice); try reconcile()
                } else {
                    recoveryValidated = true
                    flush()
                    updateInfo { if $0.lastError == nil {
                        $0.recovery = "resumed from persisted \(history) event history"; $0.resumedFromHistory = true
                        $0.historyReplayMs = monotonicMilliseconds() - historyBegan
                        $0.historyInspectedEntries = $0.lastInspectedEntries
                    } }
                }
            } else {
                updateInfo { $0.recovery = "full reconciliation: history replay timed out" }
                try startWatcher(perDevice: useDevice); try reconcile()
            }
            updateInfo { $0.replayingHistory = false }
        } else {
            updateInfo { $0.replayingHistory = false }
            if restored != nil { updateInfo { $0.recovery = forceReconcile ? "full reconciliation: explicitly requested" :
                (usesVolumeEvents ? "full reconciliation: per-volume checkpoint missing or volume/journal/device/configuration changed" :
                 "full reconciliation: checkpoint missing/expired or boot/volume/configuration changed") } }
            // A restored GUI can apply changes accumulated during decoding before its sweep.
            if watcher == nil && volumeWatcher == nil { try startWatcher(perDevice: useDevice) }
            if tree != nil {
                drainInbox(scheduleWork: false)
                if !full && (!dirty.isEmpty || !shallowDirty.isEmpty) { flush() }
                dirty.removeAll(); shallowDirty.removeAll(); full = false
            }
            try reconcile()
        }
        migrateLegacyIndexIfNeeded()
        scheduleMemoryReclamation(entries: current?.count ?? 0)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Valid volume histories survive long offline intervals. Do not immediately
        // erase that benefit with an expired wall-clock sweep on reopen. Permission
        // and advisory-history repair still runs after one online interval; explicit
        // reconnect and uncertain event scopes repair immediately.
        let remaining = reconciliationID != nil || (usesVolumeEvents && resumable) ? reconcileSeconds :
            max(1, reconcileSeconds - max(0, Date().timeIntervalSince(lastFullScan)))
        timer.schedule(deadline: .now() + remaining, repeating: reconcileSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.full = true; self.schedule()
        }
        self.timer = timer; timer.resume()
    }

    public func snapshot() throws -> FileIndexSnapshot {
        let (snapshot, _) = try view()
        return try snapshot.materialized()
    }
    public func status() -> ResidentStatus {
        publication.lock(); defer { publication.unlock() }; return info
    }
    /// Explicit user action, serialized with incoming events and checkpoints.
    public func requestReconciliation() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.full = true; self.schedule(delay: 0)
        }
    }
    public func view() throws -> (PagedFileIndexSnapshot, ResidentStatus) {
        publication.lock(); defer { publication.unlock() }
        guard let current else { throw invalidIndex("resident index is not ready") }
        return (current, info)
    }
    public func stop() {
        queue.sync {
            guard !stopped else { return }
            // An older cursor remains safe after a crash; an orderly stop can
            // cheaply save the latest fully inspected no-change batch.
            if let state = pendingCheckpoint, recoveryValidated, !full, reconciliationID == nil,
               state.token == current?.manifest.token {
                try? writer?.savePosition(state)
            }
            pendingCheckpoint = nil
            stopped = true; timer?.cancel(); timer = nil; watcher?.stop(); watcher = nil
            volumeWatcher?.stop(); volumeWatcher = nil
            directoryHistoryWatcher?.stop(); directoryHistoryWatcher = nil; writer = nil
            storageCompressionControl?.cancel(); storageCompressionControl = nil; storageCompressionID = nil
            reconciliationID = nil; compactionID = nil
            updateInfo { $0.state = "stopped"; $0.reconciling = false; $0.compacting = false; $0.compressingStorage = false }
        }
    }
    deinit { storageCompressionControl?.cancel(); timer?.cancel(); watcher?.stop(); volumeWatcher?.stop(); directoryHistoryWatcher?.stop() }

    private func updateInfo(_ body: (inout ResidentStatus) -> Void) {
        publication.lock(); body(&info); publication.unlock()
    }
    private func publish(_ snapshot: PagedFileIndexSnapshot) {
        pendingCheckpoint = nil
        lastCheckpointAt = monotonicMilliseconds()
        publication.lock()
        current = snapshot; info.manifest = snapshot.manifest; info.lastStorageWrite = writer?.lastWrite
        info.storageRevision = UUID()
        info.memoryUpdate = snapshot.memoryUpdate; info.identitySession = snapshot.identitySession
        publication.unlock()
        scheduleCompaction()
        scheduleStorageCompression()
    }
    private func scheduleMemoryReclamation(entries: Int) {
        guard entries >= 100_000, !stopped, !memoryReclamationQueued else { return }
        memoryReclamationQueued = true
        // Enqueue after the current work item: its scan/compaction columns and
        // autoreleased objects must die before asking malloc to release caches.
        // This neither discards live snapshots nor evicts mapped index pages.
        // Never run per query/update or while holding the publication lock.
        queue.async { [weak self] in
            guard let self else { return }
            self.memoryReclamationQueued = false
            guard !self.stopped else { return }
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }
    private func scheduleCompaction() {
        guard backgroundWork, !stopped, !deviceRebaseInProgress, compactionID == nil, storageCompressionID == nil, let snapshot = current,
              snapshot.manifest.usesMappedBase, snapshot.identities != nil, CompactionPolicy.shouldPrepare(snapshot.manifest),
              lastCompactionAttempt != snapshot.manifest.token else { return }
        guard let writer else { return }
        let id = UUID(), hook = hooks.compactionPreparing, stagingDirectory = writer.canonical
        let entryCount = snapshot.count
        compactionID = id; lastCompactionAttempt = snapshot.manifest.token
        writer.deltaPackBoundary = snapshot.manifest.token
        // Mapped identities share the base. One immutable generation is pinned
        // while preparing, including the authoritative IDs encoded in the file.
        let input = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: snapshot.pages,
                                          memoryUpdate: snapshot.memoryUpdate, identities: snapshot.identities)
        updateInfo { $0.compacting = true }
        compactionQueue.async { [weak self] in
            hook?()
            let result = Result { try PreparedCompaction(input, directory: stagingDirectory) }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.compactionID == id, let writer = self.writer else { return }
                self.compactionID = nil
                writer.deltaPackBoundary = nil
                self.updateInfo { $0.compacting = false }
                do {
                    if let installed = try writer.installCompactionState(result.get()), let latest = self.current {
                        if let restored = installed.restored, let snapshot = restored.mappedSnapshot {
                            self.tree?.entries = restored.tree.entries
                            self.publish(try snapshot.repacked(preservingRowsOf: latest))
                        } else {
                            self.publish(PagedFileIndexSnapshot(manifest: installed.manifest, pages: latest.pages,
                                memoryUpdate: latest.memoryUpdate, identities: latest.identities))
                        }
                    }
                    self.updateInfo { $0.maintenanceError = nil }
                    self.scheduleMemoryReclamation(entries: entryCount)
                    self.scheduleCompaction()
                    self.scheduleStorageCompression()
                } catch {
                    // Maintenance failure must not discard live updates or force a full sweep.
                    self.updateInfo { $0.maintenanceError = String(describing: error) }
                }
            }
        }
    }
    /// The first searchable publication never waits for compression. Reserve one
    /// idle task per immutable base, mutually exclusive with full compaction.
    /// A per-task token prevents stopped residents from starting delayed I/O.
    private func scheduleStorageCompression() {
        guard backgroundWork, !stopped, !deviceRebaseInProgress, compactionID == nil,
              storageCompressionID == nil, let snapshot = current, snapshot.identities != nil,
              let writer, lastStorageCompressionAttempt != snapshot.manifest.segment,
              PreparedStorageCompression.eligible(snapshot.manifest, directory: writer.canonical) else { return }
        let id = UUID(), control = CompressionControl(), manifest = snapshot.manifest, directory = writer.canonical
        let hook = hooks.storageCompressionPreparing
        storageCompressionID = id; storageCompressionControl = control
        lastStorageCompressionAttempt = manifest.segment
        updateInfo { $0.compressingStorage = true }
        compactionQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard !control.isStopping else { return }
            hook?()
            let result = Result { try PreparedStorageCompression(manifest: manifest, directory: directory, control: control) }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped, self.storageCompressionID == id, let writer = self.writer else { return }
                self.storageCompressionID = nil; self.storageCompressionControl = nil
                do {
                    if let prepared = try result.get(), let installed = try writer.installStorageCompression(prepared),
                       let restored = installed.restored, let snapshot = restored.mappedSnapshot, let latest = self.current {
                        self.tree?.entries = restored.tree.entries
                        self.publish(try snapshot.repacked(preservingRowsOf: latest))
                        self.scheduleMemoryReclamation(entries: snapshot.count)
                    }
                    self.updateInfo { $0.compressingStorage = false }
                    self.scheduleCompaction()
                    self.scheduleStorageCompression()
                } catch { self.updateInfo { $0.compressingStorage = false; $0.maintenanceError = String(describing: error) } }
            }
        }
    }
    /// Serialize the one-time migration with updates, while already-published
    /// queries remain readable. The bounded FSEvents inbox keeps incoming work.
    private func migrateLegacyIndexIfNeeded() {
        guard !stopped, reconciliationID == nil, compactionID == nil, let writer,
              let snapshot = current, !snapshot.manifest.usesMappedBase,
              lastMigrationAttempt != snapshot.manifest.token, let identities = snapshot.identities else { return }
        lastMigrationAttempt = snapshot.manifest.token
        do {
            guard var state = try writer.recoveryHeader(), state.token == snapshot.manifest.token,
                  state.session == identities.session, state.nextID == identities.nextID else {
                throw invalidIndex("legacy migration checkpoint mismatch")
            }
            state.token = try writer.nextToken()
            let restored = try writer.commitMapped(pages: snapshot.pages, identities: identities, root: root,
                coverage: snapshot.manifest.coverage, token: state.token, startedAt: snapshot.manifest.startedAt,
                recovery: state, mode: "mappedMigration")
            tree?.entries = restored.tree.entries
            publish(restored.mappedSnapshot!)
            try writer.reclaimMappedDatabase()
            updateInfo { $0.maintenanceError = nil }
        } catch { updateInfo { $0.maintenanceError = String(describing: error) } }
    }
    private func startWatcher(binding supplied: RootBinding? = nil, since: UInt64? = nil, perDevice: Bool = true,
                              volumeCheckpoint: VolumeEventCheckpoint? = nil) throws {
        watcher?.stop(); watcher = nil; volumeWatcher?.stop(); volumeWatcher = nil
        directoryHistoryWatcher?.stop(); directoryHistoryWatcher = nil
        let active = try supplied ?? RootBinding.capture(root), epoch = UUID()
        volumeScope = usesVolumeEvents ? try VolumeEventScope.capture(root: root, storage: writer!.storage) : nil
        hostScope = perDevice || usesVolumeEvents ? nil : try? HostEventScope.capture(root: root, storage: writer!.storage)
        let cutoff = Date().timeIntervalSince1970
        let boundary = usesVolumeEvents ? 0 : perDevice ? (since ?? max(deviceBoundary(active, before: cutoff), binding == active ? pendingID : 0)) :
            (hostScope == nil ? 0 : since ?? FSEventsGetCurrentEventId())
        guard boundary < UInt64.max else { throw invalidIndex("invalid event boundary") }
        deviceBoundaryCutoff = perDevice && !usesVolumeEvents && since == nil && boundary == 0 ? cutoff : nil
        ingressLock.lock()
        streamEpoch = epoch; incoming.removeAll(); incomingShallow.removeAll(); incomingFull = false; incomingID = 0; drainQueued = false
        incomingVolumeIDs.removeAll()
        incomingVolumeKeys = Set(volumeScope?.volumes.compactMap { $0.binding == nil ? nil : $0.key } ?? [])
        ingressLock.unlock()
        binding = active; pendingID = boundary; watchStartID = boundary; dirty.removeAll(); shallowDirty.removeAll(); full = false; self.perDevice = perDevice
        recoveryValidated = false
        volumeStart = nil; pendingVolumeIDs.removeAll()
        // A full scan covers everything before stream creation. Replaying a conservative
        // disk-history boundary here can otherwise repeatedly redeliver the same root event.
        if let volumeScope {
            let watcher = try VolumeFileEvents(scope: volumeScope, since: volumeCheckpoint,
                deviceHistoryBoundary: hooks.deviceHistoryBoundary) { [weak self] events in
                self?.receive(events, epoch: epoch)
            }
            volumeWatcher = watcher; volumeStart = watcher.startCheckpoint
            pendingVolumeIDs = watcher.startCheckpoint.cursors
        } else {
            watcher = try FileEvents(binding: active, since: since ?? 0, perDevice: perDevice) { [weak self] events in self?.receive(events, epoch: epoch) }
            try retryInitialDeviceBoundary()
            if let since {
                directoryHistoryWatcher = try FileEvents(binding: active, since: since, perDevice: perDevice,
                    directoryHistory: true) { [weak self] events in self?.receive(events, epoch: epoch) }
            }
        }
    }
    private func deviceBoundary(_ binding: RootBinding, before time: TimeInterval) -> UInt64 {
        hooks.deviceHistoryBoundary?(binding.device, time) ?? binding.boundary(before: time)
    }
    /// Only a required full scan may create a private marker. The initial live
    /// watcher also runs while restoring a valid saved index; seeding that stream
    /// would add writes/waiting to a restart that needs no enumeration at all.
    private func prepareReconciliationBoundary() throws {
        if let volumeWatcher {
            try volumeWatcher.prepareInitialBoundary(seed: hooks.journalBoundarySeed)
            volumeStart = volumeWatcher.startCheckpoint
            for (key, value) in volumeWatcher.startCheckpoint.cursors {
                pendingVolumeIDs[key] = max(pendingVolumeIDs[key] ?? 0, value)
            }
        } else if perDevice, watchStartID == 0, let binding {
            let seed = hooks.journalBoundarySeed?(binding, writer!.storage) ??
                JournalBoundarySeed.capture(binding: binding, storage: writer!.storage)
            guard seed < UInt64.max else { throw invalidIndex("invalid journal marker boundary") }
            if seed > 0 {
                // Delivered BEFORE enumeration; never a post-scan high-water ID.
                watchStartID = seed; pendingID = max(pendingID, seed)
                deviceBoundaryCutoff = nil
            }
        }
    }
    /// The first journal lookup may return no boundary. Retry at most once after
    /// stream creation and once before publishing the scan, ALWAYS for the same
    /// pre-stream time. Looking up "now" here could skip changes made while the
    /// scanner was elsewhere. Zero remains non-resumable if history is unavailable.
    private func retryInitialDeviceBoundary() throws {
        guard watchStartID == 0, let cutoff = deviceBoundaryCutoff, let binding else { return }
        try validateRoot()
        let recovered = deviceBoundary(binding, before: cutoff)
        guard recovered < UInt64.max else { throw invalidIndex("invalid retried event boundary") }
        if recovered > 0 {
            watchStartID = recovered; pendingID = max(pendingID, recovered)
        }
        // The post-start attempt may leave zero; finishReconciliation clears the
        // cutoff after its final attempt. Restarting the watcher captures a new time.
    }
    // Also used by deterministic dropped-event tests; production receives only OS callbacks.
    func receive(_ events: [FileEvent], epoch: UUID? = nil) {
        if hooks.suppressNativeEvents && epoch != nil { return }
        hooks.eventsObserved?(events)
        // Bound the inbox BEFORE hopping to the update queue: an ongoing large scan
        // must not accumulate an unbounded queue of retained callback arrays.
        ingressLock.lock()
        guard epoch == nil || epoch == streamEpoch else { ingressLock.unlock(); return }
        for event in events {
            if event.requiresFullScan { incomingFull = true }
            if let key = event.volumeKey {
                if !incomingVolumeKeys.contains(key) { incomingFull = true }
                else if !event.historyDone {
                    if event.id < UInt64.max { incomingVolumeIDs[key] = max(incomingVolumeIDs[key] ?? 0, event.id) }
                    else { incomingFull = true }
                }
            } else if !usesVolumeEvents && !event.historyDone && event.id < UInt64.max {
                incomingID = max(incomingID, event.id)
            }
            // FSEvents.h defines HistoryDone as a replay sentinel, but does not
            // promise its ID is a durable applied-event boundary. Only actual
            // event callbacks advance cursors; the sentinel releases the waiter.
            if !event.historyDone && !event.requiresFullScan {
                // A coalesced Data-volume ancestor event covers firmlink children
                // outside its physical prefix. Repair their logical paths as well.
                let scopes = root == "/" && event.volumeKey != nil ?
                    VolumeEventScope.repairPaths(mount: event.path, root: root) :
                    [root == "/" ? WholeDiskLayout.logicalPath(event.path) : event.path]
                for var path in scopes {
                    if path.hasPrefix("/System/Volumes/Data/"), !inside(path, root) { path = String(path.dropFirst(20)) }
                    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                    // Own index writes must not fill the bounded inbox and force a sweep.
                    if inside(path, root), !eventExclusions.contains(where: { inside(path, $0) }) {
                        // A typed root-directory event describes that directory,
                        // not every descendant. Root identity is checked again
                        // before publication; dropped/coalesced events stay recursive.
                        if event.scansChildrenOnly || (path == root && event.scansRootChildrenOnly) { incomingShallow.insert(path) }
                        else { incoming[path, default: 0] |= event.flags }
                    }
                }
            }
            if incoming.count + incomingShallow.count > 4096 {
                // A burst in one subtree needs one recursive repair, not a disk sweep.
                // Shallow events may safely widen to recursive scopes here.
                if let scopes = compactEventPaths(Set(incoming.keys).union(incomingShallow), root: root) {
                    incoming = Dictionary(uniqueKeysWithValues: scopes.map { ($0, UInt32(0)) })
                    incomingShallow.removeAll(keepingCapacity: true)
                } else {
                    incomingFull = true
                    incoming.removeAll(keepingCapacity: true); incomingShallow.removeAll(keepingCapacity: true)
                }
            }
        }
        guard !drainQueued else { ingressLock.unlock(); return }
        drainQueued = true
        ingressLock.unlock()
        queue.async { [weak self] in self?.drainInbox() }
    }
    private func drainInbox(scheduleWork: Bool = true) {
        ingressLock.lock()
        let events = incoming, shallow = incomingShallow, force = incomingFull, id = incomingID, volumeIDs = incomingVolumeIDs
        incomingShallow.removeAll(keepingCapacity: true)
        incoming.removeAll(keepingCapacity: true); incomingFull = false; incomingID = 0; drainQueued = false
        incomingVolumeIDs.removeAll(keepingCapacity: true)
        ingressLock.unlock()
        guard !stopped, let tree else { return }
        if force || !events.isEmpty || !shallow.isEmpty { verifiedDeletionPaths = nil }
        if reconciliationID != nil && force { reconciliationInvalidated = true }
        if perDevice || hostScope != nil { pendingID = max(pendingID, id) }; full = full || force
        for (key, id) in volumeIDs { pendingVolumeIDs[key] = max(pendingVolumeIDs[key] ?? 0, id) }
        for rawPath in events.keys {
            if let path = tree.normalizedEventPath(rawPath) {
                if path == root {
                    full = true
                    if reconciliationID != nil { reconciliationInvalidated = true }
                } else {
                    // Keep precise work even while an unknown-history repair is
                    // pending. Its publication must retain a non-resumable cursor.
                    dirty.insert(path)
                    if reconciliationID != nil && !reconciliationInvalidated {
                        reconciliationPaths.insert(path)
                        if reconciliationPaths.count > 4096 {
                            if let scopes = compactEventPaths(reconciliationPaths, root: root) { reconciliationPaths = scopes }
                            else { reconciliationInvalidated = true; reconciliationPaths.removeAll() }
                        }
                    }
                }
            }
            if dirty.count > 4096 {
                if let scopes = compactEventPaths(dirty, root: root) { dirty = scopes }
                else { full = true; dirty.removeAll() }
            }
        }
        for rawPath in shallow {
            if let path = tree.normalizedEventPath(rawPath) {
                shallowDirty.insert(path)
                // Root metadata and coalesced directory events can arrive during
                // every sweep. Replay their direct children instead of repeatedly
                // discarding an otherwise usable full scan.
                if reconciliationID != nil && !reconciliationInvalidated {
                    reconciliationShallowPaths.insert(path)
                    if reconciliationShallowPaths.count + reconciliationPaths.count > 4096 {
                        reconciliationInvalidated = true
                        reconciliationShallowPaths.removeAll()
                    }
                }
            }
        }
        if dirty.count + shallowDirty.count > 4096 {
            if let scopes = compactEventPaths(dirty.union(shallowDirty), root: root) {
                dirty = scopes; shallowDirty.removeAll()
            } else { full = true; dirty.removeAll(); shallowDirty.removeAll() }
        }
        if full { recoveryValidated = false }
        // Ignored own-storage events must not cause a checkpoint-write/event feedback loop.
        if scheduleWork && (full || !dirty.isEmpty || !shallowDirty.isEmpty) { schedule() }
    }
    private func schedule(delay: Double = 0.25) {
        updateInfo { $0.pendingPaths = full ? 1 : dirty.count + shallowDirty.count; $0.state = "pending" }
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flush() }
    }
    private func validateRoot() throws {
        var info = stat()
        guard lstat(root, &info) == 0 else { throw posixError("Read watched root") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw invalidIndex("watched root is no longer a directory") }
        if let binding {
            guard ObjectObservation(info) == binding.object,
                  let uuid = FSEventsCopyUUIDForDevice(info.st_dev),
                  CFUUIDCreateString(nil, uuid)! as String == binding.journalUUID else { throw invalidIndex("watched root or event database changed") }
        }
    }
    private func reconcile() throws {
        guard let writer else { return }
        try validateRoot()
        guard reconciliationID == nil else { full = true; return }
        try prepareReconciliationBoundary()
        let began = monotonicMilliseconds()
        if backgroundWork, tree != nil, identityBinding?.preservesIdentity(binding!) == true {
            let id = UUID(), root = root, storage = writer.storage, limit = limit, strict = strict
            let reference = tree!.entries, hook = hooks.backgroundScanned
            reconciliationID = id; reconciliationPaths.removeAll(); reconciliationShallowPaths.removeAll(); reconciliationInvalidated = false
            updateInfo { $0.reconciling = true; $0.scannedEntries = 0; $0.state = "watching" }
            scanQueue.async { [weak self] in
                let result = Result { try DirectoryIndexer.referencedScan(root: root, excluding: storage, limit: limit,
                    strict: strict, reference: reference, progress: { [weak self] count in self?.updateInfo { $0.scannedEntries = count } }) }
                let scannedAt = monotonicMilliseconds()
                hook?()
                self?.queue.async { [weak self] in
                    guard let self, !self.stopped, self.reconciliationID == id else { return }
                    self.drainInbox(scheduleWork: false)
                    let paths = self.reconciliationPaths, invalidated = self.reconciliationInvalidated
                    let shallow = self.reconciliationShallowPaths
                    self.reconciliationID = nil; self.reconciliationPaths.removeAll(); self.reconciliationShallowPaths.removeAll()
                    // Keep the activity visible through the final merge and transaction.
                    // A nested-mount fallback may already have started another sweep.
                    defer {
                        if self.reconciliationID == nil {
                            self.updateInfo { $0.reconciling = false; $0.scannedEntries = nil }
                        }
                    }
                    if invalidated {
                        self.full = true; self.schedule()
                        return
                    }
                    do {
                        try self.finishReconciliation(.referenced(result.get()), began: began, scannedAt: scannedAt,
                            replaying: paths, shallowDirectories: shallow)
                        if self.full || !self.dirty.isEmpty || !self.shallowDirty.isEmpty { self.schedule() }
                    } catch { self.retryReconciliation(error) }
                }
            }
            return
        }
        updateInfo { $0.state = "scanning"; $0.scannedEntries = 0; $0.startupPhase = "scanning"; $0.startupStageMs = nil }
        let scanned = try DirectoryIndexer.scan(root: root, excluding: writer.storage, limit: limit,
                                               strict: strict, token: writer.nextToken(), progress: { count in
            self.updateInfo { $0.scannedEntries = count }
        })
        let scannedAt = monotonicMilliseconds()
        updateInfo {
            $0.startupPhase = "preparing"; $0.scannedEntries = scanned.search.count
            $0.startupStageMs = ["scan": scannedAt - began]
        }
        try finishReconciliation(.full(scanned), began: began, scannedAt: scannedAt)
    }
    private func finishReconciliation(_ scan: DirectoryScan, began: Double, scannedAt: Double,
                                      replaying paths: Set<String> = [], shallowDirectories: Set<String> = []) throws {
        guard let writer else { return }
        let scanned = scan.summary
        guard scanned.root == root else { throw invalidIndex("watched root resolved to a different path") }
        if perDevice && scan.containsDevice(otherThan: binding!.object.device) {
            // A single device cursor cannot cover nested mounts. Restart host monitoring
            // BEFORE rescanning; persist identities but no resumable device cursor.
            updateInfo { $0.recovery = "full reconciliation: multiple devices require host monitoring" }
            try startWatcher(perDevice: false); try reconcile(); return
        }
        try validateRoot()
        try retryInitialDeviceBoundary()
        deviceBoundaryCutoff = nil
        let prior = identityBinding?.preservesIdentity(binding!) == true ? tree : nil
        if prior == nil, paths.isEmpty, shallowDirectories.isEmpty {
            guard case .full(let initial) = scan else { throw invalidIndex("reference scan identity changed") }
            let source = try CanonicalMappedBaseSource(initial: initial)
            let canonicalAt = monotonicMilliseconds()
            updateInfo {
                $0.startupPhase = "saving"
                $0.startupStageMs = ["scan": scannedAt - began, "canonicalColumns": canonicalAt - scannedAt]
            }
            // No prior identity session and no intervening sweep paths to apply.
            // Initial IDs follow canonical row order, exactly as the old mutable
            // tree path. Build the working tree only from the validated mapping.
            try validateRoot()
            if let volumeScope, !volumeScope.isCurrent() { throw invalidIndex("volume scope changed during reconciliation") }
            let position = RecoveryPosition(binding: binding!, eventID: watchStartID, lastFullScan: Date(),
                hostScope: hostScope, volumeCheckpoint: volumeStart)
            let durable = try writer.commitMapped(source: source, root: root, coverage: scanned.coverage,
                startedAt: scanned.startedAt,
                recovery: position.state(token: source.token, session: source.stableSession, nextID: source.nextStableID))
            var replacement = durable.tree
            replacement.adoptScanCoverage(scanned)
            let committedAt = monotonicMilliseconds()
            publish(durable.mappedSnapshot!)
            updateInfo { $0.startupStageMs = ["scan": scannedAt - began, "canonicalColumns": canonicalAt - scannedAt,
                "workingSet": 0, "pages": 0, "identities": 0, "commit": committedAt - canonicalAt] }
            finishCommittedReconciliation(&replacement, scanned: scanned, position: position, began: began, writer: writer)
            return
        }
        let canonical: CanonicalScan?
        if prior == nil {
            guard case .full(let initial) = scan else { throw invalidIndex("reference scan identity changed") }
            canonical = try CanonicalScan(initial)
        } else { canonical = nil }
        let canonicalAt = monotonicMilliseconds()
        var canonicalNodes: [UInt64] = []
        if canonical != nil { canonicalNodes.reserveCapacity(scanned.count) }
        let coordinatePlan = prior.map {
            ReconciliationDeltaBatch.prefersCoordinates(scan, previousCount: $0.entries.count)
        } ?? false
        hooks.reconciliationPlanChosen?(coordinatePlan)
        var replacement: IncrementalTree
        if let prior {
            replacement = try IncrementalTree(reconciling: scan, previous: prior,
                captureChangedPaths: !coordinatePlan, changeBudget: hooks.changeCaptureBudget)
        }
        else {
            replacement = IncrementalTree(canonical!.scanned, storage: writer.storage,
                onInsert: { local, _ in canonicalNodes.append(local) })
        }
        // The sweep may have read a directory before a live change was committed. Re-read
        // every intervening event scope before comparing with the newest published tree.
        var touched = replacement.changedPaths
        if !paths.isEmpty || !shallowDirectories.isEmpty {
            _ = try replacement.refresh(paths: paths, limit: limit, bestEffort: !strict,
                shallowDirectories: shallowDirectories, changeBudget: hooks.changeCaptureBudget)
            touched.formUnion(replacement.changedPaths)
        }
        try validateRoot()
        let treeAt = monotonicMilliseconds()
        // Replay may restore the same observation at a recycled local coordinate.
        // Compare both against the newest generation before rebinding identities.
        let changes: ReconciliationDeltaBatch?
        if let old = prior {
            changes = try ReconciliationDeltaBatch.make(from: old, to: replacement, previous: current,
                coordinatePlan: coordinatePlan, touching: touched)
        } else { changes = nil }
        hooks.recordReconciliationPlanChosen?(changes?.usedRecordHint ?? false)
        if let volumeScope, !volumeScope.isCurrent() { throw invalidIndex("volume scope changed during reconciliation") }
        let position = RecoveryPosition(binding: binding!, eventID: watchStartID, lastFullScan: Date(), hostScope: hostScope,
                                        volumeCheckpoint: volumeStart)
        if changes == nil || !changes!.isEmpty || prior?.coverage != replacement.coverage {
            let snapshot: PagedFileIndexSnapshot
            if let changes, let current {
                snapshot = try writer.commitPaged(previous: current, replacement: replacement,
                    changes: changes, token: writer.nextToken(), startedAt: scanned.startedAt, position: position)
            } else {
                // Sort once, reuse scan columns, and prepare memory before committing disk state.
                let canonical = canonical!
                let pages = try canonical.pages(entries: replacement.entries, orderedNodes: canonicalNodes)
                let pagesAt = monotonicMilliseconds()
                let identities = try EntryIdentities(orderedNodes: canonicalNodes, entries: replacement.entries)
                let identityAt = monotonicMilliseconds()
                let durable = try writer.commitMapped(pages: pages, identities: identities, root: root,
                    coverage: replacement.coverage, token: canonical.scanned.search.token,
                    startedAt: scanned.startedAt,
                    recovery: position.state(token: canonical.scanned.search.token, identities: identities))
                snapshot = durable.mappedSnapshot!
                let committedAt = monotonicMilliseconds()
                updateInfo { $0.startupStageMs = ["scan": scannedAt - began, "workingSet": treeAt - canonicalAt,
                    "canonicalColumns": canonicalAt - scannedAt, "pages": pagesAt - treeAt,
                    "identities": identityAt - pagesAt, "commit": committedAt - identityAt] }
            }
            if let identities = snapshot.identities { replacement.entries = identities.entryTable }
            publish(snapshot)
        } else if let current, let identities = current.identities {
            try writer.savePosition(position.state(token: current.manifest.token, identities: identities))
            // The published identities share the old tree. An unchanged sweep
            // must reuse those nodes too, otherwise two complete trees would
            // remain resident and the next small edit would rebind every ID.
            // Keep the new scan's coverage/uncertainty bookkeeping independently.
            if let prior { replacement.entries = prior.entries }
        }
        finishCommittedReconciliation(&replacement, scanned: scanned, position: position, began: began, writer: writer)
    }
    private func finishCommittedReconciliation(_ replacement: inout IncrementalTree, scanned: ScanSummary,
                                               position: RecoveryPosition, began: Double, writer: IndexWriter) {
        installCommittedTree(&replacement)
        identityBinding = binding; lastFullScan = position.lastFullScan
        recoveryValidated = true
        let reclamation = writer.collectGarbage()
        updateInfo {
            $0.reclamation = reclamation
            $0.fullScans += 1; $0.lastInspectedEntries = scanned.count
            $0.workingSetRelocations = 0
            $0.lastUpdateMs = monotonicMilliseconds() - began
            $0.lastError = nil; $0.pendingPaths = 0; $0.state = replacement.coverage.isPartial ? "partial" : "watching"
            $0.scannedEntries = nil
            $0.startupPhase = nil
            $0.durableEventID = position.eventID
            $0.durableVolumeCursors = position.volumeCheckpoint?.cursors
        }
        migrateLegacyIndexIfNeeded()
        scheduleMemoryReclamation(entries: scanned.count)
    }
    private func flush() {
        guard !stopped, let writer, var replacement = tree else { return }
        scheduled = false
        // A dropped event invalidates the scan candidate, not later precise
        // updates. Publish those while the scan runs, without acknowledging lost
        // history or starting a second scan. The existing scan still gets retried.
        if full && reconciliationID != nil && dirty.isEmpty && shallowDirty.isEmpty { return }
        // An inaccessible directory is normal during best-effort indexing. Readable
        // changes must not turn every event into another complete disk scan.
        // Publish known changes before starting (or retrying) the slow repair.
        // startWatcher resets its inbox; consuming these paths as part of a
        // candidate that can later be invalidated would lose their live update.
        var needsFull = full && reconciliationID == nil && dirty.isEmpty && shallowDirty.isEmpty
        if full && reconciliationID == nil && !needsFull {
            // Precise paths only apply to the captured root identity. Rebind a
            // replaced root/event journal instead of retrying an invalid binding
            // forever while fresh native callbacks keep adding paths.
            do { try validateRoot() } catch { needsFull = true }
        }
        // Never split a required repair, an active scan replay or mixed work.
        // Each turn yields back to status/search and newly arriving events.
        var paths = dirty
        let shallow = shallowDirty
        if !needsFull && reconciliationID == nil && shallow.isEmpty {
            let verified = verifiedDeletionPaths == paths
            if let batch = deletionBatch(paths, missing: verified ? { _ in true } : isConfirmedMissing) {
                paths = batch
                verifiedDeletionPaths = dirty.subtracting(batch)
            } else { verifiedDeletionPaths = nil }
        } else { verifiedDeletionPaths = nil }
        dirty.subtract(paths); shallowDirty.removeAll()
        if needsFull { full = false; dirty.removeAll() }
        let hasRemaining = !dirty.isEmpty
        updateInfo { $0.state = "updating" }
        do {
            if needsFull {
                // Also repairs a stream invalidated by root replacement/unmount.
                try startWatcher(perDevice: perDevice)
                try reconcile()
            } else {
                try validateRoot()
                let began = monotonicMilliseconds(), startedAt = Date()
                // Until a required full reconciliation finishes, never persist a resumable
                // cursor that could skip the missing events after an unexpected exit.
                let position: RecoveryPosition
                if hasRemaining {
                    // Publication may advance, but replay must still cover the
                    // unprocessed suffix after a crash or an orderly stop.
                    let durable = try writer.recoveryHeader()
                    position = RecoveryPosition(binding: binding!, eventID: durable?.eventID ?? 0,
                        lastFullScan: durable?.lastFullScan ?? lastFullScan,
                        hostScope: durable?.hostScope ?? hostScope, volumeCheckpoint: durable?.volumeCheckpoint)
                } else {
                    position = RecoveryPosition(binding: binding!, eventID: !full && reconciliationID == nil && recoveryValidated ? pendingID : 0,
                        lastFullScan: lastFullScan, hostScope: hostScope,
                        volumeCheckpoint: !full && reconciliationID == nil && recoveryValidated ? volumeScope.map {
                            VolumeEventCheckpoint(scope: $0, cursors: pendingVolumeIDs)
                        } : nil)
                }
                let inspected = try replacement.refresh(paths: paths, limit: limit, bestEffort: !strict,
                    shallowDirectories: shallow, changeBudget: hooks.changeCaptureBudget)
                try validateRoot()
                var persisted = false
                let changes = try ReconciliationDeltaBatch.incremental(from: tree!, to: replacement)
                hooks.incrementalCoordinatePlanChosen?(replacement.requiresCoordinateChanges)
                if !changes.isEmpty || replacement.coverage != tree?.coverage {
                    let snapshot = try writer.commitPaged(previous: current!, replacement: replacement,
                        changes: changes,
                        token: writer.nextToken(), startedAt: startedAt, position: position)
                    if let identities = snapshot.identities { replacement.entries = identities.entryTable }
                    installCommittedTree(&replacement)
                    publish(snapshot)
                    persisted = true
                } else if let current, let identities = current.identities {
                    persisted = try checkpointPosition(position.state(token: current.manifest.token, identities: identities))
                }
                let reclamation = writer.collectGarbage()
                updateInfo {
                    $0.reclamation = reclamation
                    $0.incrementalBatches += 1; $0.lastInspectedEntries = inspected
                    $0.workingSetRelocations = replacement.relocatedSubtrees
                    $0.lastUpdateMs = monotonicMilliseconds() - began
                    $0.lastError = nil; $0.pendingPaths = 0; $0.state = replacement.coverage.isPartial ? "partial" : "watching"
                    if persisted {
                        $0.durableEventID = position.eventID
                        $0.durableVolumeCursors = position.volumeCheckpoint?.cursors
                    }
                }
            }
        } catch {
            retryReconciliation(error)
            return
        }
        if !dirty.isEmpty || !shallowDirty.isEmpty || (full && reconciliationID == nil) { schedule(delay: 0.01) }
        hooks.incrementalBatchFinished?(status())
    }
    /// Metadata/content events frequently leave the indexed row unchanged.
    /// Coalesce only their cursors; actual file-index edits stay durable before
    /// publication. A crash replays from the older durable cursor.
    private func checkpointPosition(_ state: RecoveryState) throws -> Bool {
        let interval = 5000.0
        let elapsed = monotonicMilliseconds() - lastCheckpointAt
        if elapsed >= interval {
            try writer!.savePosition(state)
            pendingCheckpoint = nil; lastCheckpointAt = monotonicMilliseconds()
            return true
        }
        pendingCheckpoint = state
        if !checkpointScheduled {
            checkpointScheduled = true
            queue.asyncAfter(deadline: .now() + max(0, interval - elapsed) / 1000) { [weak self] in
                guard let self else { return }
                self.checkpointScheduled = false
                guard !self.stopped, self.recoveryValidated, !self.full, self.reconciliationID == nil,
                      let state = self.pendingCheckpoint, state.token == self.current?.manifest.token,
                      self.writer != nil else { return }
                do {
                    if try self.checkpointPosition(state) {
                        self.updateInfo {
                            $0.durableEventID = state.eventID
                            $0.durableVolumeCursors = state.volumeCheckpoint?.cursors
                        }
                    }
                } catch { self.retryReconciliation(error) }
            }
        }
        return false
    }
    /// Called only after the durable commit/checkpoint has succeeded. Event
    /// ingress and reconciliation replay have their own pending path sets.
    private func installCommittedTree(_ replacement: inout IncrementalTree) {
        replacement.discardCommittedChanges()
        tree = replacement
        hooks.committedTreeRetained?(replacement.changedPaths.count)
    }

    private func retryReconciliation(_ error: Error) {
        verifiedDeletionPaths = nil
        // No failed candidate is published. Retry even without another filesystem event.
        full = true
        recoveryValidated = false
        if reconciliationID != nil { reconciliationInvalidated = true }
        schedule(delay: 5)
        updateInfo { $0.lastError = String(describing: error); $0.state = "degraded" }
    }
}
