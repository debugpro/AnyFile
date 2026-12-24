import Foundation
import Darwin
import CoreServices
import SearchCore
import CFilesystemSupport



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
    var beforeBufferedCommit: (() throws -> Void)?
    var persistencePathLimit = 16384
    var periodicTimerFired: (() -> Void)?
    var captureTopology: (() throws -> VolumeEventScope)?
    var beforeVolumeWatcherStart: (() throws -> Void)?
    var beforeReconciliationSeed: (() throws -> Void)?
    var isNoBrowseMount: ((String) -> Bool)?
    var noBrowseSettleMilliseconds: Double?
    var droppedEventStormWindowMilliseconds: Double?
    var droppedEventCooldownSeconds: ((Int) -> Double)?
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
    private var durableSnapshot: PagedFileIndexSnapshot?
    private var bufferedBase: IncrementalTree?
    private var bufferedPaths = Set<String>()
    private var bufferedPathBytes = 0
    private var bufferedCoordinates = false
    private var bufferedPosition: RecoveryPosition?
    private var persistenceScheduled = false
    private var acceleratedPersistenceScheduled = false
    private var persistenceRetryAt: Double = 0
    private var installingMaintenance = false
    private let persistenceSeconds: Double
    private let reconcileInterval: Double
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
    private var durableEventIDState: UInt64 = 0
    private var durableVolumeCheckpointState: VolumeEventCheckpoint?
    private var checkpointScheduled = false
    private var lastCheckpointAt: Double = 0
    private var lastFlushAt: Double = 0
    private var stopped = false
    private let ingressLock = NSLock()
    private var incoming: [String: UInt32] = [:]
    private var incomingPermissionDirs = Set<String>()
    private var incomingShallow = Set<String>()
    private var incomingFull = false
    private var incomingFullReasons = Set<String>()
    private var incomingDiagnostics: [[String: String]] = []
    private var incomingTopologyChanged = false
    private var incomingTopologyPaths = Set<String>()
    private var topologyPending = false
    private var pendingTopologyPaths = Set<String>()
    private var deferredNoBrowseMounts = Set<String>()
    private var topologySettledAt: Double = 0
    private var topologyCaptureFailures = 0
    private var repairFailureStreak = 0
    private var droppedEventStormStreak = 0
    private var lastDroppedFullScanAt: Double = 0
    private var droppedEventCooldownUntil: Double = 0
    private var droppedEventDeferLoggedUntil: Double = 0
    private var activeScanHasDropReason = false
    private var pendingFullReasons = Set<String>()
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
                forceReconcile: Bool = false, persistenceSeconds: Double = 0) throws {
        try self.init(store: store, root: path, limit: limit, strict: strict,
                      reconcileSeconds: reconcileSeconds, backgroundStartup: backgroundStartup, hooks: ResidentTestHooks(),
                      forceReconcile: forceReconcile, persistenceSeconds: persistenceSeconds)
    }
    init(store: PersistentIndexStore, root path: String, limit: Int, strict: Bool,
         reconcileSeconds: Double, backgroundStartup: Bool, hooks: ResidentTestHooks, forceReconcile: Bool = false,
         persistenceSeconds: Double = 0) throws {
        guard limit > 0, reconcileSeconds >= 1, persistenceSeconds.isFinite, persistenceSeconds >= 0 else { throw invalidIndex("invalid resident configuration") }
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve root") }
        root = String(cString: resolved); free(resolved)
        directory = store.directory; self.limit = limit; self.strict = strict
        backgroundWork = backgroundStartup; self.hooks = hooks
        self.forceReconcile = forceReconcile
        self.persistenceSeconds = persistenceSeconds
        self.reconcileInterval = reconcileSeconds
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
            durableEventIDState = restored.eventID
            durableVolumeCheckpointState = restored.volumeCheckpoint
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
                    if volumeScope != restored.volumeCheckpoint?.scope || volumeScope?.isCurrent() != true { requireFullScan("inventory-changed-during-startup") }
                    let scopes = volumeScope?.rescanPaths ?? []
                    for path in scopes { if let path = tree?.normalizedEventPath(path) { dirty.insert(path) } }
                    updateInfo { $0.startupRescanScopes = scopes }
                } else if !useDevice {
                    // Mounts/journals may change during decoding or replay. Do not use
                    // a checkpoint accepted against the earlier inventory in that case.
                    if hostScope != restored.hostScope || hostScope != (try? HostEventScope.capture(root: root, storage: writer!.storage)) { requireFullScan("host-scope-changed-during-startup") }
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
                dirty.removeAll(); shallowDirty.removeAll(); full = false; pendingFullReasons.removeAll()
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
            self.hooks.periodicTimerFired?()
            // Replayable volumes do not need periodic full enumeration. Poll
            // only mounts without journals while the captured inventory holds.
            if let scope = self.volumeScope, scope.isCurrent() {
                if self.volumeWatcher?.readOnlyRepairPaths().isEmpty == false {
                    self.topologyPending = true; self.schedule(); return
                }
                let paths = self.volumeWatcher?.periodicRepairPaths() ?? Set(scope.rescanPaths)
                self.updateInfo {
                    $0.staticReadOnlyScopes = Set(scope.rescanPaths).subtracting(paths).sorted()
                    $0.readOnlyPeriodicSkips = ($0.readOnlyPeriodicSkips ?? 0) + UInt64(Set(scope.rescanPaths).subtracting(paths).count)
                    if !paths.isEmpty { $0.periodicRepairBatches = ($0.periodicRepairBatches ?? 0) + 1 }
                }
                for path in paths {
                    if path == self.root { self.requireFullScan("periodic-unjournaled-root") }
                    else { self.dirty.insert(path) }
                }
                if self.full || !self.dirty.isEmpty { self.schedule() }
                return
            }
            if self.volumeScope != nil { self.topologyPending = true }
            else { self.requireFullScan("periodic-unverified-history") }
            self.schedule()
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
            self.requireFullScan("explicit-reconnect"); self.schedule(delay: 0)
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
            do { try persistBuffered() }
            catch { updateInfo { $0.lastError = String(describing: error) } }
            // An older cursor remains safe after a crash; an orderly stop can
            // cheaply save the latest fully inspected no-change batch.
            do { try persistPendingCheckpoint() }
            catch { updateInfo { $0.lastError = String(describing: error) } }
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
    private func recordRepair(_ stage: String, _ detail: String, fields: [String: String] = [:]) {
        var event = fields
        event["time"] = String(Date().timeIntervalSince1970)
        event["stage"] = stage; event["detail"] = String(detail.prefix(2048))
        updateInfo { $0.repairEvents = Self.appendingRepairEvent(event, to: $0.repairEvents ?? []) }
    }
    /// Bounded diagnostics (64). Raw mount/flag `event` rows are noisy (a macOS
    /// update emits 10-15 per burst) and must not evict the rare failure/decision
    /// rows that explain a repair storm, so they are dropped first.
    static func appendingRepairEvent(_ event: [String: String], to existing: [[String: String]]) -> [[String: String]] {
        var events = existing
        events.append(event)
        while events.count > 64 {
            if let noisy = events.firstIndex(where: { $0["stage"] == "event" }) { events.remove(at: noisy) }
            else { events.removeFirst() }
        }
        return events
    }
    /// A changed root journal/object is a genuine OS reset, not a failed repair:
    /// it keeps its own reason (and the immutable-subtree preservation) and must
    /// not feed the failure backoff.
    static func isRootJournalReset(_ message: String) -> Bool {
        message.contains("watched root event journal changed") || message.contains("watched root object changed")
    }
    /// 5s, 15s, 45s, 135s, then 300s. Repeated failures of the same repair must not
    /// become a back-to-back full-disk scan loop.
    static func dropStormCooldownSeconds(streak: Int) -> Double {
        guard streak > 0 else { return 0 }
        let schedule: [Double] = [15, 30, 60]
        return schedule[min(streak - 1, schedule.count - 1)]
    }
    private var isDroppedEventOnlyFullScan: Bool {
        !pendingFullReasons.isEmpty &&
        pendingFullReasons.allSatisfy {
            $0 == "user-dropped-events" || $0 == "kernel-dropped-events" || $0 == "scan-invalidated-by-events"
        }
    }
    private func recordDroppedEventStormIfNeeded(reasons: Set<String>, now: Double) {
        guard reasons.contains("user-dropped-events") || reasons.contains("kernel-dropped-events") else { return }
        let stormWindowMs = hooks.droppedEventStormWindowMilliseconds ?? (persistenceSeconds >= 10 ? 120_000 : 0)
        guard stormWindowMs > 0 else { return }
        let inRecentStorm = (lastDroppedFullScanAt > 0 && now - lastDroppedFullScanAt <= stormWindowMs) ||
            reconciliationID != nil || droppedEventCooldownUntil > now
        if !inRecentStorm {
            droppedEventStormStreak = 0
            droppedEventCooldownUntil = 0
            return
        }
        let streak = max(1, droppedEventStormStreak)
        let cooldown = hooks.droppedEventCooldownSeconds?(streak) ?? Self.dropStormCooldownSeconds(streak: streak)
        guard cooldown > 0 else { return }
        droppedEventCooldownUntil = max(droppedEventCooldownUntil, now + cooldown * 1000)
    }
    static func repairRetryDelay(failureStreak: Int) -> Double {
        guard failureStreak > 1 else { return 5 }
        return min(300, 5 * pow(3, Double(min(failureStreak - 1, 6))))
    }
    static func isNoBrowseMount(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        return fs.f_flags & UInt32(MNT_DONTBROWSE) != 0
    }
    private func isDeferredDuringTopologySettle(_ path: String) -> Bool {
        guard path != root else { return false }
        let rescan = volumeScope?.rescanPaths ?? []
        return pendingTopologyPaths.contains { inside(path, $0) || inside($0, path) } ||
            rescan.contains { inside(path, $0) || inside($0, path) }
    }
    private func measuredIO<T>(_ phase: String, _ body: () throws -> T) rethrows -> T {
        var before: (UInt64, UInt64) = (0, 0)
        let valid = withUnsafeMutablePointer(to: &before) { ptr in
            ptr.withMemoryRebound(to: UInt64.self, capacity: 2) { af_process_disk_io($0) == 0 }
        }
        let began = monotonicMilliseconds()
        defer {
            var after: (UInt64, UInt64) = (0, 0)
            let ok = valid && withUnsafeMutablePointer(to: &after) { ptr in
                ptr.withMemoryRebound(to: UInt64.self, capacity: 2) { af_process_disk_io($0) == 0 }
            }
            if ok {
                updateInfo {
                    var values = $0.phaseIO?[phase] ?? [:]
                    values["calls", default: 0] += 1
                    values["readBytes", default: 0] += after.0 >= before.0 ? after.0 - before.0 : 0
                    values["writeBytes", default: 0] += after.1 >= before.1 ? after.1 - before.1 : 0
                    values["microseconds", default: 0] += UInt64(max(0, monotonicMilliseconds() - began) * 1000)
                    if $0.phaseIO == nil { $0.phaseIO = [:] }
                    $0.phaseIO![phase] = values
                }
            }
        }
        return try body()
    }
    private func requireFullScan(_ reason: String) {
        if !pendingFullReasons.contains(reason) { recordRepair("request-full", reason) }
        full = true
        pendingFullReasons.insert(reason)
    }

    private static func fullScanReasons(flags: UInt32) -> Set<String> {
        var reasons = Set<String>()
        for (flag, reason) in [(kFSEventStreamEventFlagUserDropped, "user-dropped-events"),
                               (kFSEventStreamEventFlagKernelDropped, "kernel-dropped-events"),
                               (kFSEventStreamEventFlagEventIdsWrapped, "event-ids-wrapped"),
                               (kFSEventStreamEventFlagRootChanged, "watched-root-changed")] {
            if flags & UInt32(flag) != 0 { reasons.insert(reason) }
        }
        return reasons
    }
    private func publish(_ snapshot: PagedFileIndexSnapshot, durable: Bool = true, updatesRecovery: Bool = true) {
        if durable { durableSnapshot = snapshot }
        if updatesRecovery {
            pendingCheckpoint = nil
            lastCheckpointAt = monotonicMilliseconds()
        }
        publication.lock()
        current = snapshot; info.manifest = snapshot.manifest; info.lastStorageWrite = writer?.lastWrite
        info.storageReclamationPasses = writer.map { UInt64($0.reclamationPasses) }
        info.storageRevision = UUID()
        info.memoryUpdate = snapshot.memoryUpdate; info.identitySession = snapshot.identitySession
        info.pendingPersistence = bufferedBase != nil
        if durable, let write = writer?.lastWrite {
            info.durablePublications = (info.durablePublications ?? 0) + 1
            info.indexPayloadBytesWritten = (info.indexPayloadBytesWritten ?? 0) + UInt64(max(0, write.writtenBytes))
            info.payloadBytesByWriteMode = info.payloadBytesByWriteMode ?? [:]
            info.payloadBytesByWriteMode![write.mode, default: 0] += UInt64(max(0, write.writtenBytes))
        } else if !durable { info.memoryPublications = (info.memoryPublications ?? 0) + 1 }
        publication.unlock()
        if durable {
            scheduleCompaction()
            scheduleStorageCompression()
        }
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
        guard !installingMaintenance, bufferedBase == nil, backgroundWork, !stopped, !deviceRebaseInProgress, compactionID == nil, storageCompressionID == nil, let snapshot = current,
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
                    self.installingMaintenance = true
                    defer { self.installingMaintenance = false }
                    try self.persistBuffered()
                    if let installed = try writer.installCompactionState(result.get()), let latest = self.current {
                        if let restored = installed.restored, let snapshot = restored.mappedSnapshot {
                            self.tree?.entries = restored.tree.entries
                            self.publish(try snapshot.repacked(preservingRowsOf: latest), updatesRecovery: false)
                        } else {
                            self.publish(PagedFileIndexSnapshot(manifest: installed.manifest, pages: latest.pages,
                                memoryUpdate: latest.memoryUpdate, identities: latest.identities), updatesRecovery: false)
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
        guard !installingMaintenance, bufferedBase == nil, backgroundWork, !stopped, !deviceRebaseInProgress, compactionID == nil,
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
                    self.installingMaintenance = true
                    defer { self.installingMaintenance = false }
                    try self.persistBuffered()
                    if let prepared = try result.get(), let installed = try writer.installStorageCompression(prepared),
                       let restored = installed.restored, let snapshot = restored.mappedSnapshot, let latest = self.current {
                        self.tree?.entries = restored.tree.entries
                        self.publish(try snapshot.repacked(preservingRowsOf: latest), updatesRecovery: false)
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
                              volumeScope suppliedScope: VolumeEventScope? = nil,
                              volumeCheckpoint: VolumeEventCheckpoint? = nil) throws {
        let active = try supplied ?? RootBinding.capture(root), epoch = UUID()
        let capturedScope = usesVolumeEvents ? try suppliedScope ?? VolumeEventScope.capture(root: root, storage: writer!.storage) : nil
        let nextHostScope = perDevice || usesVolumeEvents ? nil : try? HostEventScope.capture(root: root, storage: writer!.storage)
        let cutoff = Date().timeIntervalSince1970
        let boundary = usesVolumeEvents ? 0 : perDevice ? (since ?? max(deviceBoundary(active, before: cutoff), binding == active ? pendingID : 0)) :
            (nextHostScope == nil ? 0 : since ?? FSEventsGetCurrentEventId())
        guard boundary < UInt64.max else { throw invalidIndex("invalid event boundary") }
        if let capturedScope {
            // Construct the replacement volume streams BEFORE tearing down the live
            // watcher. If a transient mount disappears during stream startup, the old
            // watcher stays healthy so repairVolumeTopology can retry without a full scan.
            let stageLock = NSLock()
            var promoted = false
            var staged: [[FileEvent]] = []
            try hooks.beforeVolumeWatcherStart?()
            let isCurrent: (() -> Bool)? = volumeScope != nil ? hooks.captureTopology.map { capture in { (try? capture()) == capturedScope } } : nil
            let newWatcher = try VolumeFileEvents(scope: capturedScope, since: volumeCheckpoint,
                deviceHistoryBoundary: hooks.deviceHistoryBoundary, isCurrent: isCurrent) { [weak self] events in
                stageLock.lock()
                if !promoted {
                    staged.append(events)
                    stageLock.unlock()
                    return
                }
                stageLock.unlock()
                self?.receive(events, epoch: epoch)
            }
            watcher?.stop(); watcher = nil; volumeWatcher?.stop(); volumeWatcher = nil
            directoryHistoryWatcher?.stop(); directoryHistoryWatcher = nil
            volumeScope = capturedScope
            topologyPending = false
            pendingTopologyPaths.removeAll()
            deferredNoBrowseMounts.removeAll()
            topologySettledAt = 0
            topologyCaptureFailures = 0
            hostScope = nil
            deviceBoundaryCutoff = nil
            ingressLock.lock()
            streamEpoch = epoch; incoming.removeAll(); incomingPermissionDirs.removeAll(); incomingShallow.removeAll(); incomingFull = false; incomingID = 0; drainQueued = false
            incomingFullReasons.removeAll(); incomingTopologyChanged = false; incomingTopologyPaths.removeAll()
            incomingVolumeIDs.removeAll()
            incomingVolumeKeys = Set(capturedScope.volumes.compactMap { $0.binding == nil ? nil : $0.key })
            ingressLock.unlock()
            binding = active; pendingID = 0; watchStartID = 0; dirty.removeAll(); shallowDirty.removeAll(); full = false; self.perDevice = perDevice
            recoveryValidated = false
            volumeWatcher = newWatcher; volumeStart = newWatcher.startCheckpoint
            pendingVolumeIDs = newWatcher.startCheckpoint.cursors
            stageLock.lock()
            promoted = true
            let replay = staged; staged.removeAll()
            stageLock.unlock()
            for batch in replay { receive(batch, epoch: epoch) }
            return
        }
        watcher?.stop(); watcher = nil; volumeWatcher?.stop(); volumeWatcher = nil
        directoryHistoryWatcher?.stop(); directoryHistoryWatcher = nil
        volumeScope = nil
        topologyPending = false
        pendingTopologyPaths.removeAll()
        deferredNoBrowseMounts.removeAll()
        topologySettledAt = 0
        topologyCaptureFailures = 0
        hostScope = nextHostScope
        deviceBoundaryCutoff = perDevice && !usesVolumeEvents && since == nil && boundary == 0 ? cutoff : nil
        ingressLock.lock()
        streamEpoch = epoch; incoming.removeAll(); incomingPermissionDirs.removeAll(); incomingShallow.removeAll(); incomingFull = false; incomingID = 0; drainQueued = false
        incomingFullReasons.removeAll(); incomingTopologyChanged = false; incomingTopologyPaths.removeAll()
        incomingVolumeIDs.removeAll()
        incomingVolumeKeys = []
        ingressLock.unlock()
        binding = active; pendingID = boundary; watchStartID = boundary; dirty.removeAll(); shallowDirty.removeAll(); full = false; self.perDevice = perDevice
        recoveryValidated = false
        volumeStart = nil; pendingVolumeIDs.removeAll()
        // A full scan covers everything before stream creation. Replaying a conservative
        // disk-history boundary here can otherwise repeatedly redeliver the same root event.
        watcher = try FileEvents(binding: active, since: since ?? 0, perDevice: perDevice,
            latency: 0.35, noDefer: false) { [weak self] events in self?.receive(events, epoch: epoch) }
        try retryInitialDeviceBoundary()
        if let since {
            directoryHistoryWatcher = try FileEvents(binding: active, since: since, perDevice: perDevice,
                directoryHistory: true) { [weak self] events in self?.receive(events, epoch: epoch) }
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
            try hooks.beforeReconciliationSeed?()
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
    /// Resolve the logical repair scopes for an event. Live single-directory events
    /// on `/System/Volumes/Data` itself must not fan out into firmlinks (`/Users`,
    /// `/Library`, `/Applications`, `/private`, `/opt`). Recursive root events on
    /// `/System/Volumes/Data` collapse to `"/"` so they run once via background
    /// reconciliation (with `PreservedReconcilePlan`) instead of synchronously
    /// refreshing all six firmlinks in `dirty` before `begin-full`. Plain offline
    /// directory-history events (`scansChildrenOnly`) still expand firmlinks.
    static func eventRepairScopes(for event: FileEvent, root: String) -> [String] {
        var eventPath = event.path
        while eventPath.count > 1 && eventPath.hasSuffix("/") { eventPath.removeLast() }
        let isLiveSingleDirectoryEvent = !event.directoryHistory &&
            (event.scansRootChildrenOnly || event.isDirectoryPermissionEvent)
        if root == "/", event.volumeKey != nil, !isLiveSingleDirectoryEvent, !event.scansChildrenOnly,
           eventPath == root || eventPath == WholeDiskLayout.dataPrefix {
            return [root]
        }
        return root == "/" && event.volumeKey != nil && !isLiveSingleDirectoryEvent ?
            VolumeEventScope.repairPaths(mount: eventPath, root: root) :
            [root == "/" ? WholeDiskLayout.logicalPath(eventPath) : eventPath]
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
            if event.validatesReadOnlyMounts { incomingTopologyChanged = true }
            var reasons = Self.fullScanReasons(flags: event.flags)
            if event.mappingFailure != nil {
                reasons.remove("user-dropped-events"); reasons.insert("event-path-mapping-failed")
            }
            if !reasons.isEmpty || event.flags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 {
                var detail = ["time": String(Date().timeIntervalSince1970), "stage": "event",
                    "path": String(event.path.prefix(512)), "flags": String(event.flags), "id": String(event.id),
                    "stream": event.volumeKey ?? "host", "detail": reasons.sorted().joined(separator: ",")]
                if let raw = event.mappingFailure { detail["rawPath"] = raw }
                incomingDiagnostics.append(detail)
                if incomingDiagnostics.count > 32 { incomingDiagnostics.removeFirst(incomingDiagnostics.count - 32) }
            }
            if !reasons.isEmpty { incomingFull = true; incomingFullReasons.formUnion(reasons) }
            if event.flags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 {
                // A mount outside the indexed inventory is not evidence that
                // every indexed file changed. Validate inventory on our queue.
                incomingTopologyChanged = true
                var mountPath = root == "/" ? WholeDiskLayout.logicalPath(event.path) : event.path
                while mountPath.count > 1 && mountPath.hasSuffix("/") { mountPath.removeLast() }
                if mountPath != root, inside(mountPath, root),
                   !eventExclusions.contains(where: { inside(mountPath, $0) }) {
                    incomingTopologyPaths.insert(mountPath)
                }
            }
            if let key = event.volumeKey {
                if !incomingVolumeKeys.contains(key) {
                    incomingFull = true; incomingFullReasons.insert("unknown-volume-event")
                    incomingDiagnostics.append(["time": String(Date().timeIntervalSince1970), "stage": "event",
                        "path": String(event.path.prefix(512)), "flags": String(event.flags), "id": String(event.id),
                        "stream": key, "detail": "unknown-volume-event"])
                    if incomingDiagnostics.count > 32 { incomingDiagnostics.removeFirst(incomingDiagnostics.count - 32) }
                }
                else if !event.historyDone {
                    if event.id < UInt64.max { incomingVolumeIDs[key] = max(incomingVolumeIDs[key] ?? 0, event.id) }
                    else {
                        incomingFull = true; incomingFullReasons.insert("invalid-event-id")
                        incomingDiagnostics.append(["time": String(Date().timeIntervalSince1970), "stage": "event",
                            "path": String(event.path.prefix(512)), "flags": String(event.flags), "id": String(event.id),
                            "stream": key, "detail": "invalid-event-id"])
                        if incomingDiagnostics.count > 32 { incomingDiagnostics.removeFirst(incomingDiagnostics.count - 32) }
                    }
                }
            } else if !usesVolumeEvents && !event.historyDone && event.id < UInt64.max {
                incomingID = max(incomingID, event.id)
            }
            // FSEvents.h defines HistoryDone as a replay sentinel, but does not
            // promise its ID is a durable applied-event boundary. Only actual
            // event callbacks advance cursors; the sentinel releases the waiter.
            // Pure xattr/FinderInfo/owner events on regular files do not change
            // any indexed field, so skip enqueueing them after advancing cursors.
            if !event.historyDone && !event.requiresFullScan && !event.validatesReadOnlyMounts &&
               !event.isIgnoredFileMetadataEvent {
                for var path in Self.eventRepairScopes(for: event, root: root) {
                    if path.hasPrefix("/System/Volumes/Data/"), !inside(path, root) { path = String(path.dropFirst(20)) }
                    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                    // Own index writes must not fill the bounded inbox and force a sweep.
                    if inside(path, root), !eventExclusions.contains(where: { inside(path, $0) }) {
                        // A typed root-directory event describes that directory,
                        // not every descendant. Root identity is checked again
                        // before publication; dropped/coalesced events stay recursive.
                        if event.scansChildrenOnly || event.scansRootChildrenOnly { incomingShallow.insert(path) }
                        else if event.isDirectoryPermissionEvent && incoming[path] == nil { incomingPermissionDirs.insert(path) }
                        else { incomingPermissionDirs.remove(path); incoming[path, default: 0] |= event.flags }
                    }
                }
            }
            if incoming.count + incomingPermissionDirs.count + incomingShallow.count > 4096 {
                // A burst in one subtree needs one recursive repair, not a disk sweep.
                // Shallow events may safely widen to recursive scopes here.
                let combined = Set(incoming.keys).union(incomingPermissionDirs).union(incomingShallow)
                if let scopes = compactEventPaths(combined, root: root) {
                    incoming = Dictionary(uniqueKeysWithValues: scopes.map { ($0, UInt32(0)) })
                    incomingPermissionDirs.removeAll(keepingCapacity: true)
                    incomingShallow.removeAll(keepingCapacity: true)
                } else {
                    incomingFull = true
                    incomingFullReasons.insert("event-inbox-overflow")
                    incomingDiagnostics.append(["time": String(Date().timeIntervalSince1970), "stage": "event",
                        "path": root, "flags": "0", "id": "0", "stream": "inbox", "detail": "event-inbox-overflow"])
                    if incomingDiagnostics.count > 32 { incomingDiagnostics.removeFirst(incomingDiagnostics.count - 32) }
                    incoming.removeAll(keepingCapacity: true); incomingPermissionDirs.removeAll(keepingCapacity: true); incomingShallow.removeAll(keepingCapacity: true)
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
        let events = incoming, permissionDirs = incomingPermissionDirs, shallow = incomingShallow
        let force = incomingFull, id = incomingID, volumeIDs = incomingVolumeIDs
        let reasons = incomingFullReasons, topology = incomingTopologyChanged
        let topologyPaths = incomingTopologyPaths; incomingTopologyPaths.removeAll(keepingCapacity: true)
        let diagnostics = incomingDiagnostics; incomingDiagnostics.removeAll(keepingCapacity: true)
        incomingFullReasons.removeAll(); incomingTopologyChanged = false
        incomingPermissionDirs.removeAll(keepingCapacity: true)
        incomingShallow.removeAll(keepingCapacity: true)
        incoming.removeAll(keepingCapacity: true); incomingFull = false; incomingID = 0; drainQueued = false
        incomingVolumeIDs.removeAll(keepingCapacity: true)
        ingressLock.unlock()
        guard !stopped, let tree else { return }
        if !diagnostics.isEmpty {
            updateInfo {
                var events = $0.repairEvents ?? []
                for item in diagnostics { events = Self.appendingRepairEvent(item, to: events) }
                $0.repairEvents = events
            }
        }
        if !topologyPaths.isEmpty { pendingTopologyPaths.formUnion(topologyPaths) }
        if topology {
            topologyPending = true
            // Let rapid macOS mount/unmount bursts (e.g. Software Update's ~1.2s
            // mnt1 + tmp-mount sequence) settle before capturing topology / restarting streams.
            let settleMs: Double = persistenceSeconds >= 10 ? 1_500 : 250
            topologySettledAt = max(topologySettledAt, monotonicMilliseconds() + settleMs)
        }
        pendingFullReasons.formUnion(reasons)
        recordDroppedEventStormIfNeeded(reasons: reasons, now: monotonicMilliseconds())
        if force || !events.isEmpty || !permissionDirs.isEmpty || !shallow.isEmpty { verifiedDeletionPaths = nil }
        if reconciliationID != nil && force { reconciliationInvalidated = true }
        if perDevice || hostScope != nil { pendingID = max(pendingID, id) }; full = full || force
        for (key, id) in volumeIDs { pendingVolumeIDs[key] = max(pendingVolumeIDs[key] ?? 0, id) }
        var recursivePaths = Array(events.keys)
        var shallowPaths = shallow
        // For xattr/chown directory events, recurse only when that directory itself
        // or a direct child had a read/permission error. Changing xattr/owner on an
        // already-readable parent cannot unlock an unrelated deeply nested 0o000 subtree.
        for rawPath in permissionDirs {
            guard let path = tree.normalizedEventPath(rawPath) else { continue }
            if tree.hasDirectOrSelfUncertainty(path) { recursivePaths.append(path) }
            else { shallowPaths.insert(path) }
        }
        for rawPath in recursivePaths {
            if let path = tree.normalizedEventPath(rawPath) {
                if path == root {
                    requireFullScan("recursive-root-event")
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
                else { requireFullScan("dirty-path-overflow"); dirty.removeAll() }
            }
        }
        for rawPath in shallowPaths {
            if let path = tree.normalizedEventPath(rawPath) {
                shallowDirty.insert(path)
                // Root metadata and coalesced directory events can arrive during
                // every sweep. Replay their direct children instead of repeatedly
                // discarding an otherwise usable full scan.
                if reconciliationID != nil && !reconciliationInvalidated {
                    reconciliationShallowPaths.insert(path)
                    if reconciliationShallowPaths.count + reconciliationPaths.count > 4096 {
                        if let scopes = compactEventPaths(reconciliationPaths.union(reconciliationShallowPaths), root: root) {
                            reconciliationPaths = scopes
                            reconciliationShallowPaths.removeAll(keepingCapacity: true)
                        } else {
                            reconciliationInvalidated = true
                            reconciliationShallowPaths.removeAll()
                        }
                    }
                }
            }
        }
        if dirty.count + shallowDirty.count > 4096 {
            if let scopes = compactEventPaths(dirty.union(shallowDirty), root: root) {
                dirty = scopes; shallowDirty.removeAll()
            } else { requireFullScan("dirty-path-overflow"); dirty.removeAll(); shallowDirty.removeAll() }
        }
        if full { recoveryValidated = false }
        // Ignored own-storage events must not cause a checkpoint-write/event feedback loop.
        if scheduleWork && (full || topologyPending || !dirty.isEmpty || !shallowDirty.isEmpty) {
            // Keep first update after idle snappy (0.25s), coalesce sustained
            // background churn into 1.0s windows, and wait for topology storms to settle.
            let now = monotonicMilliseconds()
            let onlyDeferredWork = topologyPending && now < topologySettledAt &&
                !dirty.contains(where: { !isDeferredDuringTopologySettle($0) }) &&
                !shallowDirty.contains(where: { !isDeferredDuringTopologySettle($0) })
            let delay: Double
            if full {
                var target = now + 250
                if topologyPending { target = max(target, topologySettledAt) }
                if isDroppedEventOnlyFullScan, droppedEventCooldownUntil > now { target = max(target, droppedEventCooldownUntil) }
                delay = max(0.25, (target - now) / 1000)
            } else if (dirty.isEmpty && shallowDirty.isEmpty && topologyPending) || onlyDeferredWork {
                delay = max(0.05, (topologySettledAt - now) / 1000)
            } else if !topologyPending && persistenceSeconds >= 10 &&
               lastFlushAt > 0 && now - lastFlushAt < 2_000 {
                delay = 1.0
            } else {
                delay = 0.25
            }
            schedule(delay: delay)
        }
    }
    private func schedule(delay: Double = 0.25) {
        updateInfo { $0.pendingPaths = full ? 1 : dirty.count + shallowDirty.count; $0.state = "pending" }
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flush() }
    }
    private func validateRoot() throws {
        do {
            var info = stat()
            guard lstat(root, &info) == 0 else { throw posixError("Read watched root") }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw invalidIndex("watched root is no longer a directory") }
            if let binding {
                guard ObjectObservation(info) == binding.object else {
                    throw invalidIndex("watched root object changed: device \(binding.device) -> \(info.st_dev), inode \(binding.object.inode) -> \(info.st_ino)")
                }
                guard let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { throw invalidIndex("watched root event journal is unavailable") }
                let currentUUID = CFUUIDCreateString(nil, uuid)! as String
                guard currentUUID == binding.journalUUID else {
                    throw invalidIndex("watched root event journal changed: \(binding.journalUUID) -> \(currentUUID)")
                }
            }
        } catch {
            updateInfo { $0.lastRootValidationFailure = String(describing: error) }
            throw error
        }
    }

    /// Restart only after every retained volume can replay from its durable
    /// cursor. New/replaced volumes are scanned from pre-stream boundaries.
    /// A crash before publication still sees the old inventory and repairs it.
    private func repairVolumeTopology() throws -> Bool {
        topologyPending = false
        guard let old = volumeScope, let writer else { return false }
        let next: VolumeEventScope
        do {
            next = try hooks.captureTopology?() ?? VolumeEventScope.capture(root: root, storage: writer.storage)
        } catch {
            topologyCaptureFailures += 1
            recordRepair("topology-capture-retry", String(describing: error), fields: ["attempt": String(topologyCaptureFailures)])
            // Keep the existing streams and dirty paths alive during transient
            // mount disappearance. Bounded retries yield to incoming callbacks.
            if topologyCaptureFailures < 3, !full, volumeWatcher != nil {
                topologyPending = true
                topologySettledAt = monotonicMilliseconds() + (persistenceSeconds >= 10 ? 1_000 : 250)
                return true
            }
            throw error
        }
        let runtimeRepairs = volumeWatcher?.readOnlyRepairPaths() ?? []
        if old == next, runtimeRepairs.isEmpty {
            topologyCaptureFailures = 0
            topologySettledAt = 0
            pendingTopologyPaths.removeAll()
            deferredNoBrowseMounts.removeAll()
            updateInfo { $0.ignoredTopologyEvents = ($0.ignoredTopologyEvents ?? 0) + 1 }
            return true
        }
        guard !full, reconciliationID == nil, recoveryValidated else {
            recordRepair("topology-fallback", "history is not validated or reconciliation is pending")
            return false
        }
        // Hidden `MNT_DONTBROWSE` mounts (such as MobileSoftwareUpdate's ~11s
        // `/Volumes/msu-target-*` system-volume snapshots) frequently unmount seconds
        // later. Give newly-appeared hidden mounts one stabilization window before
        // indexing 450k temporary files and rewriting durable state.
        let addedVolumes = next.volumes.filter { candidate in !old.volumes.contains(where: { $0.mount == candidate.mount }) }
        let removedOrChangedOld = old.volumes.filter { !next.volumes.contains($0) }
        let noBrowseSettleMs = hooks.noBrowseSettleMilliseconds ?? (persistenceSeconds >= 10 ? 15_000 : 0)
        if noBrowseSettleMs > 0, !addedVolumes.isEmpty, removedOrChangedOld.isEmpty, runtimeRepairs.isEmpty,
           addedVolumes.allSatisfy({ hooks.isNoBrowseMount?($0.mount) ?? Self.isNoBrowseMount($0.mount) }),
           !addedVolumes.allSatisfy({ deferredNoBrowseMounts.contains($0.mount) }) {
            for vol in addedVolumes {
                deferredNoBrowseMounts.insert(vol.mount)
                let logical = root == "/" ? WholeDiskLayout.logicalPath(vol.mount) : vol.mount
                if logical != root, inside(logical, root) { pendingTopologyPaths.insert(logical) }
            }
            topologyPending = true
            topologySettledAt = monotonicMilliseconds() + noBrowseSettleMs
            recordRepair("topology-nobrowse-defer", addedVolumes.map(\.mount).joined(separator: ", "))
            return true
        }
        try persistBuffered(forTopologyTransition: true)
        try persistPendingCheckpoint(forTopologyTransition: true)
        guard let saved = try writer.recoveryHeader()?.volumeCheckpoint, saved.scope == old else {
            recordRepair("topology-fallback", "durable inventory differs from active streams")
            return false
        }
        var boundaries = next.boundaries(using: hooks.deviceHistoryBoundary)
        // Freshly mounted journaled volumes can initially return a 0 time boundary.
        // Try seeding once before falling back to a whole-disk reconciliation.
        if let seed = hooks.journalBoundarySeed {
            for volume in next.volumes where volume.binding != nil && !old.volumes.contains(volume) && boundaries[volume.key] == 0 {
                let value = seed(volume.binding!, next.storage)
                if value > 0 && value < UInt64.max { boundaries[volume.key] = value }
            }
        }
        guard let plan = saved.transitioning(to: next, boundaries: boundaries,
                                              additionalRepairs: runtimeRepairs,
                                              ceilings: next.cursorCeilings()) else {
            let changes = old.volumes.filter { !next.volumes.contains($0) }.map { "old:\($0.mount) journal=\($0.journalUUID ?? "nil")" } +
                next.volumes.filter { !old.volumes.contains($0) }.map { "new:\($0.mount) journal=\($0.journalUUID ?? "nil")" }
            recordRepair("topology-fallback", "no safe transition: " + changes.joined(separator: "; "),
                fields: ["boundaries": String(describing: boundaries)])
            return false
        }
        let checkpoint = plan.checkpoint, scopes = plan.paths
        let retainedPaths = dirty, retainedShallow = shallowDirty
        let previousWatcher = volumeWatcher
        do {
            try startWatcher(perDevice: false, volumeScope: next, volumeCheckpoint: checkpoint)
        } catch {
            // Because startWatcher keeps the old volumeWatcher alive on failure,
            // a transient mount flicker during stream startup can retry without a full scan.
            if String(describing: error).contains("mounted volume scope changed while starting streams") {
                topologyCaptureFailures += 1
                recordRepair("topology-stream-retry", String(describing: error), fields: ["attempt": String(topologyCaptureFailures)])
                if topologyCaptureFailures < 3, !full, volumeWatcher != nil {
                    topologyPending = true
                    topologySettledAt = monotonicMilliseconds() + (persistenceSeconds >= 10 ? 1_500 : 250)
                    return true
                }
            }
            throw error
        }
        guard volumeScope == next, let watcher = volumeWatcher, watcher.waitForHistory() else {
            throw invalidIndex("volume transition history is unavailable")
        }
        watcher.flushPendingEvents(); watcher.finishDirectoryHistory()
        drainInbox(scheduleWork: false)
        let scopeStillCurrent = hooks.captureTopology.map { (try? $0()) == next } ?? next.isCurrent()
        guard !full, scopeStillCurrent else {
            throw invalidIndex("volume inventory changed during scoped repair")
        }
        topologyPending = false
        pendingTopologyPaths.removeAll()
        deferredNoBrowseMounts.formIntersection(Set(next.volumes.map(\.mount)))
        if let previousWatcher { watcher.inheritReadOnlyCoverage(from: previousWatcher) }
        dirty.formUnion(retainedPaths); dirty.formUnion(scopes)
        // Unjournaled writable volumes still need gap coverage when streams
        // restart. Only continuously verified static volumes may skip it.
        dirty.formUnion(previousWatcher?.readOnlyRepairPaths() ?? [])
        dirty.formUnion(watcher.periodicRepairPaths())
        shallowDirty.formUnion(retainedShallow)
        // The ensuing serialized refresh covers every new volume before any
        // new inventory/cursor is acknowledged by the writer.
        recoveryValidated = true
        updateInfo {
            $0.scopedVolumeRepairs = ($0.scopedVolumeRepairs ?? 0) + 1
            $0.lastRepairScopes = scopes.sorted()
        }
        return true
    }

    private func reconcile() throws {
        guard let writer else { return }
        try validateRoot()
        guard reconciliationID == nil else { full = true; return }
        try prepareReconciliationBoundary()
        topologyCaptureFailures = 0
        topologySettledAt = 0
        let reasons = pendingFullReasons.isEmpty ? [current == nil ? "initial-index" : "startup-history-unavailable"] : pendingFullReasons.sorted()
        pendingFullReasons.removeAll()
        updateInfo {
            $0.fullScanAttempts = ($0.fullScanAttempts ?? 0) + 1
            $0.lastFullScanReason = reasons.joined(separator: ", ")
            $0.fullScanReasons = $0.fullScanReasons ?? [:]
            for reason in reasons { $0.fullScanReasons![reason, default: 0] += 1 }
            $0.lastRepairScopes = [root]
        }
        recordRepair("begin-full", reasons.joined(separator: ", "))
        let began = monotonicMilliseconds()
        if backgroundWork, let priorTree = tree, identityBinding?.preservesIdentity(binding!) == true {
            let id = UUID(), root = root, storage = writer.storage, limit = limit, strict = strict
            let reference = priorTree.entries, hook = hooks.backgroundScanned
            let allowPreservation = !forceReconcile &&
                !reasons.contains("scan-invalidated-by-events") &&
                !reasons.contains("update-or-scan-failed") &&
                !reasons.contains("periodic-unjournaled-root")
            let preservedPlan: PreservedReconcilePlan = allowPreservation ?
                PreservedReconcilePlan.capture(root: root, prior: priorTree,
                    validatedReadOnlyMounts: volumeWatcher?.validatedReadOnlyMounts() ?? [],
                    limit: limit) : .empty
            let scanLimit = max(1, limit - preservedPlan.nodeCount)
            let scanExclusions = preservedPlan.paths
            reconciliationID = id; reconciliationPaths.removeAll(); reconciliationShallowPaths.removeAll(); reconciliationInvalidated = false
            updateInfo { $0.reconciling = true; $0.scannedEntries = 0; $0.state = "watching" }
            scanQueue.async { [weak self] in
                let result = Result { try DirectoryIndexer.referencedScan(root: root, excluding: storage, limit: scanLimit,
                    strict: strict, reference: reference, additionalExclusions: scanExclusions,
                    progress: { [weak self] count in self?.updateInfo { $0.scannedEntries = count } }) }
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
                        if self.activeScanHasDropReason {
                            self.droppedEventStormStreak = min(3, max(1, self.droppedEventStormStreak + 1))
                            self.lastDroppedFullScanAt = monotonicMilliseconds()
                        }
                        self.activeScanHasDropReason = false
                        self.requireFullScan("scan-invalidated-by-events")
                        let now = monotonicMilliseconds()
                        let wait = self.isDroppedEventOnlyFullScan && self.droppedEventCooldownUntil > now ?
                            max(0.25, (self.droppedEventCooldownUntil - now) / 1000) : 0.25
                        self.schedule(delay: wait)
                        return
                    }
                    do {
                        try self.finishReconciliation(.referenced(result.get()), began: began, scannedAt: scannedAt,
                            replaying: paths, shallowDirectories: shallow, preserved: preservedPlan)
                        if self.full || self.topologyPending || !self.dirty.isEmpty || !self.shallowDirty.isEmpty { self.schedule() }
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
                                      replaying paths: Set<String> = [], shallowDirectories: Set<String> = [],
                                      preserved: PreservedReconcilePlan = .empty) throws {
        try persistBuffered()
        guard let writer else { return }
        let scanned = scan.summary
        guard scanned.root == root else { throw invalidIndex("watched root resolved to a different path") }
        if !preserved.isEmpty {
            guard preserved.verify(validatedReadOnlyMounts: volumeWatcher?.validatedReadOnlyMounts() ?? [],
                replayedPaths: paths, shallowDirectories: shallowDirectories) else {
                throw invalidIndex("preserved immutable subtree changed during reconciliation")
            }
        }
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
        if !preserved.isEmpty {
            guard prior != nil else { throw invalidIndex("preserved reconciliation requires prior tree") }
        }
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
            ReconciliationDeltaBatch.prefersCoordinates(scan, previousCount: $0.entries.count,
                preservedCount: preserved.nodeCount)
        } ?? false
        hooks.reconciliationPlanChosen?(coordinatePlan)
        var replacement: IncrementalTree
        if let prior {
            replacement = try IncrementalTree(reconciling: scan, previous: prior,
                captureChangedPaths: !coordinatePlan, changeBudget: hooks.changeCaptureBudget,
                preservedSubtrees: preserved.paths, preservedNodeCount: preserved.nodeCount)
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
        finishCommittedReconciliation(&replacement, scanned: scanned, position: position, began: began,
            writer: writer, preservedCount: preserved.nodeCount)
    }
    private func finishCommittedReconciliation(_ replacement: inout IncrementalTree, scanned: ScanSummary,
                                               position: RecoveryPosition, began: Double, writer: IndexWriter,
                                               preservedCount: Int = 0) {
        let extra = preservedCount > 0 ? " preserved=\(preservedCount)" : ""
        recordRepair("finish-full", "entries=\(replacement.entries.count) scanned=\(scanned.count)\(extra) elapsedMs=\(monotonicMilliseconds() - began)")
        installCommittedTree(&replacement)
        identityBinding = binding; lastFullScan = position.lastFullScan
        recoveryValidated = true
        repairFailureStreak = 0
        if activeScanHasDropReason {
            lastDroppedFullScanAt = monotonicMilliseconds()
            droppedEventStormStreak = min(3, droppedEventStormStreak + 1)
            activeScanHasDropReason = false
        }
        volumeWatcher?.updateReadOnlyCoverage(replacement)
        timer?.schedule(deadline: .now() + reconcileInterval, repeating: reconcileInterval)
        let reclamation = writer.lastWrite?.reclamation ?? writer.collectGarbage()
        durableEventIDState = position.eventID
        durableVolumeCheckpointState = position.volumeCheckpoint
        updateInfo {
            $0.storageReclamationPasses = UInt64(writer.reclamationPasses)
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
    /// Publish a transient query generation. Its token never reaches the writer.
    /// Returns true when the buffer reached capacity and should flush immediately.
    private func buffer(_ replacement: inout IncrementalTree, changes: ReconciliationDeltaBatch,
                        position: RecoveryPosition) throws -> Bool {
        guard let previous = current, let durable = durableSnapshot, let tree,
              var ids = try previous.identities?.applying(changes, root: root, entries: replacement.entries) else {
            throw invalidIndex("buffered update requires verified identities")
        }
        let candidate = try previous.applying(changes, root: root, entries: replacement.entries)
        if bufferedBase == nil { bufferedBase = tree }
        if replacement.requiresCoordinateChanges { bufferedCoordinates = true }
        if !bufferedCoordinates {
            for path in replacement.changedPaths where bufferedPaths.insert(path).inserted {
                bufferedPathBytes += path.utf8.count
            }
            if bufferedPaths.count > hooks.persistencePathLimit || bufferedPathBytes > 4 * 1024 * 1024 {
                bufferedCoordinates = true
            }
        }
        if bufferedCoordinates { bufferedPaths.removeAll(); bufferedPathBytes = 0 }
        let token = SnapshotToken()
        ids.setToken(token)
        let old = durable.manifest
        let manifest = IndexManifest(formatVersion: old.formatVersion, token: token, root: root,
            startedAt: Date(), completedAt: Date(), entryCount: replacement.entries.count,
            coverage: replacement.coverage, segment: old.segment, segmentBytes: old.segmentBytes,
            normalization: old.normalization, base: old.base, deltas: old.deltas)
        let snapshot = PagedFileIndexSnapshot(manifest: manifest, pages: candidate.pages,
            memoryUpdate: candidate.report, identities: ids)
        bufferedPosition = position
        replacement.entries = ids.entryTable
        installCommittedTree(&replacement)
        publish(snapshot, durable: false)
        let allocatedSinceDurable = ids.nextID - (durable.identities?.nextID ?? ids.nextID)
        let largePending = bufferedCoordinates || allocatedSinceDurable >= 16384
        if (hooks.persistencePathLimit < 16384 && largePending) || allocatedSinceDurable >= 524_288 {
            return true
        }
        if largePending, persistenceSeconds > 20, !acceleratedPersistenceScheduled {
            acceleratedPersistenceScheduled = true
            queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, !self.stopped else { return }
                self.acceleratedPersistenceScheduled = false
                self.flushBufferedFromTimer()
            }
        }
        if !persistenceScheduled {
            persistenceScheduled = true
            let delay = largePending ? min(persistenceSeconds, 20) : persistenceSeconds
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.stopped else { return }
                self.persistenceScheduled = false
                self.flushBufferedFromTimer()
            }
        }
        return false
    }

    private func flushBufferedFromTimer() {
        guard bufferedBase != nil else { return }
        if !full && reconciliationID == nil {
            do { try validateRoot() }
            catch { retryReconciliation(error); return }
        }
        do {
            try persistBuffered(allowUnvalidatedRoot: true)
            if full || topologyPending || !dirty.isEmpty || !shallowDirty.isEmpty { schedule(delay: 0.01) }
        } catch { retryPersistence(error) }
    }

    private func retryPersistence(_ error: Error) {
        persistenceRetryAt = monotonicMilliseconds() + max(5, persistenceSeconds) * 1000
        updateInfo { $0.lastError = String(describing: error); $0.state = "degraded" }
        guard !persistenceScheduled else { return }
        persistenceScheduled = true
        queue.asyncAfter(deadline: .now() + max(5, persistenceSeconds)) { [weak self] in
            guard let self, !self.stopped else { return }
            self.persistenceScheduled = false
            self.flushBufferedFromTimer()
        }
    }

    private func persistBuffered(allowUnvalidatedRoot: Bool = false, forTopologyTransition: Bool = false) throws {
        guard bufferedBase != nil else { return }
        if !allowUnvalidatedRoot && !full && reconciliationID == nil { try validateRoot() }
        try measuredIO("persist-buffer") { try persistBufferedImpl(forTopologyTransition: forTopologyTransition) }
    }
    private func persistBufferedImpl(forTopologyTransition: Bool = false) throws {
        guard let base = bufferedBase, let previous = durableSnapshot, let latest = current,
              let writer, var replacement = tree, var position = bufferedPosition else { return }
        if full || reconciliationID != nil || !recoveryValidated {
            position = RecoveryPosition(binding: position.binding, eventID: 0,
                lastFullScan: position.lastFullScan, hostScope: position.hostScope, volumeCheckpoint: nil)
        } else if topologyPending && !forTopologyTransition {
            let durable = try writer.recoveryHeader()
            position = RecoveryPosition(binding: position.binding, eventID: durable?.eventID ?? 0,
                lastFullScan: durable?.lastFullScan ?? position.lastFullScan,
                hostScope: durable?.hostScope ?? position.hostScope, volumeCheckpoint: durable?.volumeCheckpoint)
        }
        let changes: ReconciliationDeltaBatch = bufferedCoordinates ?
            .coordinates(try CoordinateDeltaBatch(from: base.entries, to: replacement.entries,
                oldIdentities: previous.identities, newIdentities: latest.identities)) :
            .paths(DeltaSegment.reconciliationBatch(from: base, to: replacement, touching: bufferedPaths,
                oldIdentities: previous.identities, newIdentities: latest.identities))
        try hooks.beforeBufferedCommit?()
        let snapshot = try writer.commitPaged(previous: previous, replacement: replacement, changes: changes,
            token: writer.nextToken(), position: position, prepared: latest)
        if let ids = snapshot.identities { replacement.entries = ids.entryTable }
        bufferedBase = nil; bufferedPaths.removeAll(); bufferedPathBytes = 0
        bufferedCoordinates = false; bufferedPosition = nil; persistenceRetryAt = 0
        durableEventIDState = position.eventID
        durableVolumeCheckpointState = position.volumeCheckpoint
        installCommittedTree(&replacement)
        publish(snapshot)
        updateInfo {
            $0.durableEventID = position.eventID
            $0.durableVolumeCursors = position.volumeCheckpoint?.cursors
            $0.lastError = nil
            if $0.state == "degraded" { $0.state = replacement.coverage.isPartial ? "partial" : "watching" }
        }
    }

    private func flush() {
        guard !stopped, let writer, tree != nil else { return }
        scheduled = false
        lastFlushAt = monotonicMilliseconds()
        if bufferedBase != nil, persistenceRetryAt > monotonicMilliseconds() {
            schedule(delay: max(0.25, (persistenceRetryAt - monotonicMilliseconds()) / 1000))
            return
        }
        if topologyPending, reconciliationID == nil, !full {
            let now = monotonicMilliseconds()
            if now < topologySettledAt {
                let hasReadyWork = dirty.contains { !isDeferredDuringTopologySettle($0) } ||
                    shallowDirty.contains { !isDeferredDuringTopologySettle($0) }
                if !hasReadyWork {
                    schedule(delay: max(0.05, (topologySettledAt - now) / 1000))
                    return
                }
            } else {
                do {
                    if try !repairVolumeTopology() { requireFullScan("volume-inventory-changed") }
                } catch {
                    recordRepair("topology-failed", String(describing: error))
                    requireFullScan("volume-transition-repair-failed")
                    updateInfo { $0.lastError = String(describing: error) }
                }
                if !full, dirty.isEmpty, shallowDirty.isEmpty {
                    if topologyPending {
                        schedule(delay: max(0.05, (topologySettledAt - monotonicMilliseconds()) / 1000))
                    } else {
                        // An unrelated mount did not change any indexed scope or
                        // applied cursor. Do not manufacture a checkpoint write.
                        updateInfo { $0.pendingPaths = 0; $0.state = tree!.coverage.isPartial ? "partial" : "watching" }
                    }
                    return
                }
            }
        }
        guard var replacement = tree else { return }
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
            do { try validateRoot() } catch { needsFull = true; requireFullScan("root-validation-failed") }
        }
        // Never split a required repair, an active scan replay or mixed work.
        // Each turn yields back to status/search and newly arriving events.
        let deferMountPaths = topologyPending && reconciliationID == nil && !needsFull &&
            monotonicMilliseconds() < topologySettledAt
        var paths = deferMountPaths ? dirty.filter { !isDeferredDuringTopologySettle($0) } : dirty
        let shallow = deferMountPaths ? shallowDirty.filter { !isDeferredDuringTopologySettle($0) } : shallowDirty
        if !needsFull && reconciliationID == nil && shallow.isEmpty && !deferMountPaths {
            let verified = verifiedDeletionPaths == paths
            if let batch = deletionBatch(paths, missing: verified ? { _ in true } : isConfirmedMissing) {
                paths = batch
                verifiedDeletionPaths = dirty.subtracting(batch)
            } else { verifiedDeletionPaths = nil }
        } else { verifiedDeletionPaths = nil }
        updateInfo { $0.state = "updating" }
        if needsFull {
            let now = monotonicMilliseconds()
            if topologyPending && now < topologySettledAt {
                schedule(delay: max(0.05, (topologySettledAt - now) / 1000))
                return
            }
            if isDroppedEventOnlyFullScan && now < droppedEventCooldownUntil {
                if droppedEventDeferLoggedUntil != droppedEventCooldownUntil {
                    droppedEventDeferLoggedUntil = droppedEventCooldownUntil
                    recordRepair("drop-storm-defer", "coalescing burst", fields: [
                        "streak": String(max(1, droppedEventStormStreak)),
                        "waitSeconds": String(Int(((droppedEventCooldownUntil - now) / 1000).rounded(.up)))
                    ])
                }
                schedule(delay: max(0.05, (droppedEventCooldownUntil - now) / 1000))
                return
            }
            // Flush already-published buffered updates before tearing down the
            // watcher; if disk persistence fails, keep `full` and pending paths.
            do { try persistBuffered(allowUnvalidatedRoot: true) }
            catch { retryPersistence(error); return }
            let savedReasons = pendingFullReasons
            activeScanHasDropReason = savedReasons.contains("user-dropped-events") || savedReasons.contains("kernel-dropped-events")
            droppedEventCooldownUntil = 0
            droppedEventDeferLoggedUntil = 0
            let priorTopologyFailures = topologyCaptureFailures
            let previousWatcher = volumeWatcher
            dirty.removeAll(); shallowDirty.removeAll(); full = false
            do {
                // Also repairs a stream invalidated by root replacement/unmount.
                try startWatcher(perDevice: perDevice)
                if let previousWatcher, let watcher = volumeWatcher {
                    watcher.inheritReadOnlyCoverage(from: previousWatcher)
                }
                try reconcile()
            } catch {
                let message = String(describing: error)
                let attempt = priorTopologyFailures + 1
                if (message.contains("mounted volume scope changed while starting streams") ||
                    message.contains("mounted volume scope changed while seeding streams")),
                   attempt < 3 {
                    topologyCaptureFailures = attempt
                    pendingFullReasons.formUnion(savedReasons)
                    full = true
                    topologyPending = true
                    let retryMs: Double = persistenceSeconds >= 10 ? 1_500 : 250
                    topologySettledAt = monotonicMilliseconds() + retryMs
                    recordRepair("full-start-retry", message, fields: ["attempt": String(attempt)])
                    schedule(delay: retryMs / 1000)
                    return
                }
                retryReconciliation(error); return
            }
            if !dirty.isEmpty || !shallowDirty.isEmpty || (full && reconciliationID == nil) {
                schedule(delay: 0.01)
            } else if topologyPending && reconciliationID == nil {
                schedule(delay: max(0.05, (topologySettledAt - monotonicMilliseconds()) / 1000))
            }
            hooks.incrementalBatchFinished?(status())
            return
        }
        dirty.subtract(paths); shallowDirty.subtract(shallow)
        let hasRemaining = !dirty.isEmpty || !shallowDirty.isEmpty
        do {
            try validateRoot()
            let began = monotonicMilliseconds(), startedAt = Date()
            // Until a required full reconciliation finishes, never persist a resumable
            // cursor that could skip the missing events after an unexpected exit.
            // While a transient topology capture retry is pending, retain the prior
            // durable checkpoint instead of overwriting it with nil.
            let position: RecoveryPosition
            if (hasRemaining || topologyPending) && !full && reconciliationID == nil && recoveryValidated {
                if let buffered = bufferedPosition, buffered.volumeCheckpoint?.scope == volumeScope {
                    position = buffered
                } else {
                    let durable = try writer.recoveryHeader()
                    position = RecoveryPosition(binding: binding!, eventID: durable?.eventID ?? 0,
                        lastFullScan: durable?.lastFullScan ?? lastFullScan,
                        hostScope: durable?.hostScope ?? hostScope, volumeCheckpoint: durable?.volumeCheckpoint)
                }
            } else {
                position = RecoveryPosition(binding: binding!, eventID: !full && !topologyPending && reconciliationID == nil && recoveryValidated ? pendingID : 0,
                    lastFullScan: lastFullScan, hostScope: hostScope,
                    volumeCheckpoint: !full && !topologyPending && reconciliationID == nil && recoveryValidated ? volumeScope.map {
                        VolumeEventCheckpoint(scope: $0, cursors: pendingVolumeIDs)
                    } : nil)
            }
            let inspected = try measuredIO("refresh") {
                try replacement.refresh(paths: paths, limit: limit, bestEffort: !strict,
                    shallowDirectories: shallow, changeBudget: hooks.changeCaptureBudget,
                    inspectedScope: { self.recordInspectedScope($0, count: $1) })
            }
            try validateRoot()
            var persisted = false
            let changes = try ReconciliationDeltaBatch.incremental(from: tree!, to: replacement)
            hooks.incrementalCoordinatePlanChosen?(replacement.requiresCoordinateChanges)
            if !changes.isEmpty || replacement.coverage != tree?.coverage {
                if persistenceSeconds > 0, durableSnapshot?.manifest.usesMappedBase == true,
                   changes.count <= 524_288 {
                    let needsEarlyFlush = try measuredIO("memory-update") {
                        try buffer(&replacement, changes: changes, position: position)
                    }
                    if needsEarlyFlush {
                        do {
                            try persistBuffered(allowUnvalidatedRoot: true)
                            persisted = true
                        } catch { retryPersistence(error); return }
                    }
                } else {
                    // Dense bursts keep the existing streamed/compaction path;
                    // do not build a large transient query overlay just to flush it.
                    do { try persistBuffered(allowUnvalidatedRoot: true) }
                    catch {
                        dirty.formUnion(paths); shallowDirty.formUnion(shallow)
                        retryPersistence(error); return
                    }
                    let snapshot = try measuredIO("commit-direct") {
                        try writer.commitPaged(previous: current!, replacement: replacement,
                            changes: changes,
                            token: writer.nextToken(), startedAt: startedAt, position: position)
                    }
                    if let identities = snapshot.identities { replacement.entries = identities.entryTable }
                    durableEventIDState = position.eventID
                    durableVolumeCheckpointState = position.volumeCheckpoint
                    installCommittedTree(&replacement)
                    publish(snapshot)
                    persisted = true
                }
            } else if bufferedBase != nil {
                bufferedPosition = position
            } else if let current, let identities = current.identities {
                persisted = try checkpointPosition(position.state(token: current.manifest.token, identities: identities))
            }
            // Persistence already reclaims after its atomic commit. A memory
            // publication/no-op event must not enumerate index storage again.
            let reclamation = writer.lastWrite?.reclamation ?? ReclamationReport()
            volumeWatcher?.updateReadOnlyCoverage(replacement)
            updateInfo {
                $0.reclamation = reclamation
                $0.storageReclamationPasses = UInt64(writer.reclamationPasses)
                $0.incrementalBatches += 1; $0.lastInspectedEntries = inspected
                $0.incrementalInspectedEntries = ($0.incrementalInspectedEntries ?? 0) + UInt64(max(0, inspected))
                $0.workingSetRelocations = replacement.relocatedSubtrees
                $0.lastUpdateMs = monotonicMilliseconds() - began
                $0.lastError = nil; $0.pendingPaths = 0; $0.state = replacement.coverage.isPartial ? "partial" : "watching"
                if persisted {
                    $0.durableEventID = position.eventID
                    $0.durableVolumeCursors = position.volumeCheckpoint?.cursors
                }
            }
        } catch {
            retryReconciliation(error)
            return
        }
        let nowAfter = monotonicMilliseconds()
        let hasReadyRemaining = (full && reconciliationID == nil) ||
            (!(topologyPending && nowAfter < topologySettledAt) && (!dirty.isEmpty || !shallowDirty.isEmpty)) ||
            dirty.contains(where: { !isDeferredDuringTopologySettle($0) }) ||
            shallowDirty.contains(where: { !isDeferredDuringTopologySettle($0) })
        if hasReadyRemaining {
            schedule(delay: 0.01)
        } else if (topologyPending || !dirty.isEmpty || !shallowDirty.isEmpty) && reconciliationID == nil {
            schedule(delay: max(0.05, (topologySettledAt - nowAfter) / 1000))
        }
        hooks.incrementalBatchFinished?(status())
    }
    private func recordInspectedScope(_ path: String, count: Int) {
        guard count > 0 else { return }
        updateInfo {
            var scopes = $0.inspectedByDirectory ?? [:]
            if scopes[path] != nil || scopes.count < 32 { scopes[path, default: 0] += UInt64(count) }
            else if let smallest = scopes.min(by: { $0.value < $1.value }), UInt64(count) > smallest.value {
                $0.otherInspectedEntries = ($0.otherInspectedEntries ?? 0) + smallest.value
                scopes.removeValue(forKey: smallest.key); scopes[path] = UInt64(count)
            } else { $0.otherInspectedEntries = ($0.otherInspectedEntries ?? 0) + UInt64(count) }
            $0.inspectedByDirectory = scopes
        }
    }

    /// Metadata/content events frequently leave the indexed row unchanged.
    /// Coalesce only their cursors; actual file-index edits stay durable before
    /// publication. A crash replays from the older durable cursor.
    private func checkpointPosition(_ state: RecoveryState) throws -> Bool {
        // Avoid redundant SQLite F_FULLFSYNC writes when neither cursor nor scope changed.
        if state.eventID == durableEventIDState && state.volumeCheckpoint == durableVolumeCheckpointState {
            pendingCheckpoint = nil
            return false
        }
        let interval = max(5000.0, persistenceSeconds * 1000)
        let elapsed = monotonicMilliseconds() - lastCheckpointAt
        if elapsed >= interval {
            try measuredIO("checkpoint") { try writer!.savePosition(state) }
            durableEventIDState = state.eventID
            durableVolumeCheckpointState = state.volumeCheckpoint
            pendingCheckpoint = nil; lastCheckpointAt = monotonicMilliseconds()
            return true
        }
        pendingCheckpoint = state
        if !checkpointScheduled {
            checkpointScheduled = true
            queue.asyncAfter(deadline: .now() + max(0, interval - elapsed) / 1000) { [weak self] in
                guard let self else { return }
                self.checkpointScheduled = false
                guard !self.stopped, self.recoveryValidated, !self.full, !self.topologyPending,
                      self.reconciliationID == nil,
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

    /// Only acknowledge an already-applied durable generation. A delayed
    /// topology checkpoint cannot be mistaken for missing history on the next
    /// mount change, nor advance over an unpublished memory generation.
    private func persistPendingCheckpoint(forTopologyTransition: Bool = false) throws {
        guard let state = pendingCheckpoint, bufferedBase == nil, !full, (!topologyPending || forTopologyTransition),
              reconciliationID == nil, recoveryValidated,
              let durable = durableSnapshot, current?.manifest.token == durable.manifest.token,
              state.token == durable.manifest.token, let ids = durable.identities,
              state.session == ids.session, state.nextID == ids.nextID,
              state.binding == binding, state.volumeCheckpoint?.scope == volumeScope else { return }
        if state.eventID == durableEventIDState && state.volumeCheckpoint == durableVolumeCheckpointState {
            pendingCheckpoint = nil
            return
        }
        try validateRoot()
        try measuredIO("checkpoint") { try writer!.savePosition(state) }
        durableEventIDState = state.eventID
        durableVolumeCheckpointState = state.volumeCheckpoint
        pendingCheckpoint = nil; lastCheckpointAt = monotonicMilliseconds()
        updateInfo { $0.durableEventID = state.eventID; $0.durableVolumeCursors = state.volumeCheckpoint?.cursors }
    }
    /// A serialized durability barrier for an owner preparing a service handoff.
    func flushAppliedCheckpoint() throws {
        try queue.sync { try persistBuffered(); try persistPendingCheckpoint() }
    }
    /// Called only after the durable commit/checkpoint has succeeded. Event
    /// ingress and reconciliation replay have their own pending path sets.
    private func installCommittedTree(_ replacement: inout IncrementalTree) {
        replacement.discardCommittedChanges()
        tree = replacement
        hooks.committedTreeRetained?(replacement.changedPaths.count)
    }

    private func retryReconciliation(_ error: Error) {
        let message = String(describing: error)
        let reset = Self.isRootJournalReset(message)
        if !reset { repairFailureStreak += 1 }
        let delay = reset ? 5 : Self.repairRetryDelay(failureStreak: repairFailureStreak)
        recordRepair("repair-failed", message, fields: ["streak": String(repairFailureStreak), "retryInSeconds": String(Int(delay))])
        verifiedDeletionPaths = nil
        // No failed candidate is published. Retry even without another filesystem event.
        requireFullScan(reset ? "root-validation-failed" : "update-or-scan-failed")
        recoveryValidated = false
        if reconciliationID != nil { reconciliationInvalidated = true }
        schedule(delay: delay)
        updateInfo { $0.lastError = message; $0.state = "degraded" }
    }
}
