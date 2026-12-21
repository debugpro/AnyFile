import Foundation
import Darwin
import SearchCore

/// `session` is retained for wire compatibility; it now identifies the persisted lineage.


struct ObjectObservation: Hashable, Codable {
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let generation: UInt32
    let type: UInt32
    init(_ info: stat) {
        device = UInt64(UInt32(bitPattern: info.st_dev)); inode = UInt64(info.st_ino)
        birthSeconds = Int64(info.st_birthtimespec.tv_sec); birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        generation = info.st_gen; type = UInt32(info.st_mode & S_IFMT)
    }
    init(device: UInt64, inode: UInt64, birthSeconds: Int64, birthNanoseconds: Int64, generation: UInt32, type: UInt32) {
        self.device = device; self.inode = inode; self.birthSeconds = birthSeconds
        self.birthNanoseconds = birthNanoseconds; self.generation = generation; self.type = type
    }
    // Missing birth time cannot distinguish inode reuse well enough for move correlation.
    var canCorrelateMove: Bool { birthSeconds != 0 || birthNanoseconds != 0 }
}

struct EntryObservation: Equatable, Codable {
    let object: ObjectObservation
    let links: UInt16
    init(_ info: stat) { object = ObjectObservation(info); links = info.st_nlink }
    init(object: ObjectObservation, links: UInt16) { self.object = object; self.links = links }
    // Directory link counts also include child directories; they are not file hard-link counts.
    var canCorrelateMove: Bool { object.canCorrelateMove && (object.type == UInt32(S_IFDIR) || links == 1) }
}

/// Selection identities share the immutable COW tree with the working set.
/// Only integer mappings are owned here: no second full-path or observation table.
struct EntryIdentities {
    private struct Node {
        let id: UInt64
        let entry: TreeEntry
        var observation: EntryObservation? { entry.observation }
    }
    let session: UUID
    private(set) var nextID: UInt64 = 1
    private var entries: EntryTable
    /// The exact coordinate space retained by these bindings. Rebase callers
    /// install this together with query pages, never keep the prior mutable tree.
    var entryTable: EntryTable { entries }
    var lineage: UUID { bindings.lineage }
    func rebindingRecords(to replacement: EntryTable) throws -> EntryIdentities {
        guard replacement.lineage == entries.lineage, replacement.count == entries.count,
              replacement.root == entries.root else { throw invalidIndex("identity record rebind changed coordinates") }
        var result = self; result.entries = replacement; return result
    }
    func stableID(atLocal local: UInt64) -> UInt64? { bindingStable(atLocal: local) }
    private var bindings: IdentityBindings
    private(set) var usedPackedMoveCorrelations = false
    /// Present for restored/replayed generations. Live updates receive their
    /// publication token later, so a pending candidate deliberately clears it.
    private(set) var token: SnapshotToken?

    var mappedIdentityRows: Int { bindings.mappedBaseRows }
    var identityLocalPages: Int { bindings.allocatedLocalPages }
    var identityLocalOverlayBytes: Int { bindings.localOverlayValueBytes }
    var identityReverseOverrides: Int { bindings.reverseOverrideCount }

    /// Only the pristine tree built from this exact validated segment may use
    /// base-row coordinates. Never attach base IDs after replay/reconciliation.
    init(base: MappedIdentityColumns, entries: EntryTable) throws {
        guard entries.mappedIdentityBase === base, entries.count == base.count else {
            throw invalidIndex("mapped identity provenance or count mismatch")
        }
        session = base.session; nextID = base.nextID; token = base.token
        self.entries = entries; bindings = IdentityBindings(base: base, lineage: entries.lineage)
    }

    /// Canonical scanner rows already provide exact local coordinates. Their
    /// order is the same as the canonical pages, hence preserves initial IDs.
    init(orderedNodes: [UInt64], entries: EntryTable) throws {
        session = UUID(); self.entries = entries; bindings = IdentityBindings(lineage: entries.lineage)
        guard orderedNodes.count == entries.count else { throw invalidIndex("initial identity coordinate count") }
        for local in orderedNodes {
            guard entries.entry(atNode: local) != nil else { throw invalidIndex("missing initial identity coordinate") }
            try bind(local: local, stable: allocate())
        }
    }

    init(pages: [FilePage], entries supplied: EntryTable? = nil) throws {
        session = UUID()
        if let supplied { entries = supplied }
        else {
            // Compatibility for callers without a working set. Production always
            // supplies its existing tree, avoiding a second hierarchy.
            var table = EntryTable()
            for page in pages { for (path, entry) in zip(page.paths, page.entries) { table[path] = entry } }
            entries = table
        }
        bindings = IdentityBindings(lineage: entries.lineage)
        for page in pages {
            for path in page.paths {
                guard let local = entries.localNode(at: path), bindingStable(atLocal: local) == nil else {
                    throw invalidIndex("missing or duplicate initial identity path")
                }
                try bind(local: local, stable: allocate())
            }
        }
        guard bindings.count == entries.count else { throw invalidIndex("initial identity count mismatch") }
    }
    init(state: RecoveryState, records: [IdentityRecord], tree: inout IncrementalTree,
         sharedPaths: PagedSlotMap<String>? = nil, report: ((IdentityBindingReport) -> Void)? = nil) throws {
        session = state.session; nextID = state.nextID; token = state.token
        // Do not retain the tree until observation restoration is complete; doing
        // so would force every metadata page to copy during this constructor.
        entries = EntryTable(root: tree.root); bindings = IdentityBindings(lineage: tree.entries.lineage)
        guard records.count == tree.entries.count, nextID > 0, recoveryPathEqual(state.binding.root, tree.entries.root) else {
            throw invalidIndex("identity record count or root mismatch")
        }
        var localNodes: [UInt64] = []; localNodes.reserveCapacity(records.count)
        var counts = IdentityBindingReport()
        for (row, record) in records.enumerated() {
            guard record.id > 0, record.id < nextID, bindingLocal(forStable: record.id) == nil else { throw invalidIndex("invalid persisted identity") }
            let restored: (nodeID: UInt64, entry: TreeEntry)
            if let binding = record.binding {
                guard binding.parentRow >= -1, binding.parentRow < row, IdentityNode.validName(binding.name) else {
                    throw invalidIndex("invalid identity binding coordinates")
                }
                let parentPath = binding.parentRow == -1 ? state.binding.root : records[binding.parentRow].path
                guard recoveryPathEqual(record.path, (parentPath == "/" ? "" : parentPath) + "/" + binding.name) else {
                    throw invalidIndex("identity binding path mismatch")
                }
                let parent = binding.parentRow == -1 ? 0 : localNodes[binding.parentRow]
                restored = try tree.entries.restoreIdentity(record.observation, name: binding.name, parent: parent)
                counts.parentRows += 1
            } else {
                restored = try tree.entries.restoreIdentity(record.observation, at: record.path)
                counts.pathRows += 1
            }
            localNodes.append(restored.nodeID)
            if let sharedPaths {
                guard let shared = sharedPaths[restored.nodeID], recoveryPathEqual(shared, record.path) else {
                    throw invalidIndex("identity shared path mismatch")
                }
            }
            try bind(local: restored.nodeID, stable: record.id)
        }
        entries = tree.entries
        report?(counts)
    }
    /// Two SQLite passes in one read snapshot: compact edges first, checksummed
    /// observations second. The graph is released before record pages are edited.
    init(state: RecoveryState, tree: inout IncrementalTree,
         edges: () throws -> RecoveryIdentityEdges,
         observations: (_ visit: (IdentityNode) throws -> Void) throws -> Void,
         profile: (([String: Double]) -> Void)? = nil,
         report: ((IdentityBindingReport) -> Void)? = nil) throws {
        session = state.session; nextID = state.nextID; token = state.token; entries = EntryTable(root: tree.root)
        bindings = IdentityBindings(lineage: tree.entries.lineage)
        guard nextID > 0, recoveryPathEqual(state.binding.root, tree.root) else {
            throw invalidIndex("identity root mismatch")
        }
        let began = monotonicMilliseconds()
        // A separate call scope prevents the edge arena from surviving into the
        // observation pass, including in unoptimized builds.
        func resolve() throws -> (PagedIdentityMap, PagedIdentityMap, Double) {
            let graph = try edges(), readAt = monotonicMilliseconds()
            let maps = try graph.bindings(in: tree.entries)
            return (maps.local, maps.stable, readAt)
        }
        let (local, stable, readAt) = try resolve()
        bindings = try IdentityBindings(validatedLocal: local, validatedStable: stable, lineage: tree.entries.lineage)
        let boundAt = monotonicMilliseconds()
        var seen = 0
        try observations { node in
            guard let local = bindingLocal(forStable: node.id), let id = UInt32(exactly: local) else {
                throw invalidIndex("unbound identity observation")
            }
            _ = try tree.entries.restoreObservation(node.observation, nodeID: id)
            seen += 1
        }
        guard seen == tree.entries.count else { throw invalidIndex("identity observation count mismatch") }
        entries = tree.entries
        profile?(["identityRows": readAt - began, "identityBindings": boundAt - readAt,
                  "identityObservations": monotonicMilliseconds() - boundAt])
        report?(IdentityBindingReport(parentRows: seen, pathRows: 0))
    }
    private func node(at path: String) -> Node? {
        entries.localNode(at: path).flatMap { node(atLocal: $0) }
    }
    private func node(atLocal local: UInt64) -> Node? {
        guard let id = bindingStable(atLocal: local),
              let entry = entries.entry(atNode: local) else { return nil }
        return Node(id: id, entry: entry)
    }
    func record(at path: String) -> IdentityRecord? {
        node(at: path).map { IdentityRecord(path: path, id: $0.id, observation: $0.observation) }
    }
    func diskNode(at path: String, root: String) throws -> IdentityNode? {
        guard let local = entries.localNode(at: path) else { return nil }
        return try diskNode(local: local, root: root)
    }
    func diskNode(local: UInt64, root: String) throws -> IdentityNode? {
        guard let stable = bindingStable(atLocal: local),
              let edge = entries.edge(atNode: local), let entry = entries.entry(atNode: local) else { return nil }
        let parent: UInt64
        if let id = bindingStable(atLocal: edge.parent) { parent = id }
        else {
            guard let path = entries.path(atNode: edge.parent), recoveryPathEqual(path, root) else {
                throw invalidIndex("missing identity parent")
            }
            parent = 0
        }
        return IdentityNode(id: stable, parent: parent, name: edge.name, observation: entry.observation)
    }
    /// Lightweight binding metadata for IdentityDelta upserts: avoids reading
    /// originalBytes (name) when the caller already has the canonical path.
    func upsertBinding(local: UInt64, root: String) throws -> (id: UInt64, parent: UInt64, observation: EntryObservation?)? {
        guard let coordinate = UInt32(exactly: local),
              let stable = bindingStable(atLocal: local),
              let parentLocal = entries.parentNode(at: coordinate),
              let entry = entries.entry(atNode: local) else { return nil }
        let parent: UInt64
        if let id = bindingStable(atLocal: UInt64(parentLocal)) { parent = id }
        else {
            guard parentLocal == 0 || entries.path(atNode: UInt64(parentLocal)).map({ recoveryPathEqual($0, root) }) == true else {
                throw invalidIndex("missing identity parent")
            }
            parent = 0
        }
        return (stable, parent, entry.observation)
    }
    func diskNodes(root: String) throws -> [IdentityNode] {
        var result: [IdentityNode] = []; result.reserveCapacity(entries.count)
        try forEachDiskNode(root: root) { result.append($0) }
        return result
    }
    func diskNode(stable: UInt64, root: String) throws -> IdentityNode? {
        guard let local = bindingLocal(forStable: stable) else { return nil }
        return try diskNode(local: local, root: root)
    }
    func directChildNodes(of path: String) -> [UInt32] { entries.directChildNodes(of: path) }
    func forEachDiskNode(root: String, _ body: (IdentityNode) throws -> Void) throws {
        var count = 0
        try bindings.forEachStable { stable, coordinate in
            let local = UInt64(coordinate)
            guard let node = try diskNode(local: local, root: root), node.id == stable else { throw invalidIndex("invalid full identity binding") }
            try body(node); count += 1
        }
        guard count == entries.count else { throw invalidIndex("full identity record count") }
    }
    private mutating func allocate() throws -> UInt64 {
        guard nextID < UInt64.max else { throw invalidIndex("entry identity exhausted") }
        defer { nextID += 1 }; return nextID
    }
    private func bindingStable(atLocal local: UInt64) -> UInt64? {
        guard let coordinate = UInt32(exactly: local) else { return nil }
        return bindings.stable(at: coordinate)
    }
    private func bindingLocal(forStable stable: UInt64) -> UInt64? {
        bindings.local(for: stable).map(UInt64.init)
    }
    private mutating func bind(local: UInt64, stable: UInt64) throws {
        guard let coordinate = UInt32(exactly: local) else { throw invalidIndex("invalid identity coordinate") }
        try bindings.bind(local: coordinate, stable: stable)
    }
    private mutating func unbind(local: UInt64, stable: UInt64) throws {
        guard let coordinate = UInt32(exactly: local) else { throw invalidIndex("invalid identity coordinate") }
        try bindings.unbind(local: coordinate, expectedStable: stable)
    }
    func identity(at path: String) -> StableEntryID? {
        guard let local = entries.localNode(at: path), let stable = bindingStable(atLocal: local) else { return nil }
        return StableEntryID(session: session, value: stable)
    }
    /// A query page's local coordinates are meaningful only in this tree
    /// lineage. Owned/legacy pages deliberately use the path-based fallback.
    func identity(atLocal local: UInt32, lineage: UUID) -> StableEntryID? {
        guard lineage == bindings.lineage, entries.containsNode(UInt64(local)),
              let stable = bindingStable(atLocal: UInt64(local)) else { return nil }
        return StableEntryID(session: session, value: stable)
    }
    func parentIdentity(atLocal local: UInt32, lineage: UUID) -> StableEntryID? {
        guard lineage == bindings.lineage, entries.containsNode(UInt64(local)),
              let parent = entries.parentNode(at: local) else { return nil }
        return identity(atLocal: parent, lineage: lineage)
    }
    func path(for identity: StableEntryID) -> String? {
        guard identity.session == session, let local = bindingLocal(forStable: identity.value),
              bindingStable(atLocal: local) == identity.value, entries.containsNode(local) else { return nil }
        return entries.path(atNode: local)
    }
    func contains(_ identity: StableEntryID) -> Bool {
        guard identity.session == session, let local = bindingLocal(forStable: identity.value) else { return false }
        return bindingStable(atLocal: local) == identity.value && entries.containsNode(local)
    }
    private func sameObject(_ old: Node, _ new: TreeEntry) -> Bool {
        if let a = old.observation, let b = new.observation { return a.object == b.object }
        // Synthetic/legacy snapshots have no birth observation. Never correlate their moves.
        return old.observation == nil && new.observation == nil && old.entry.metadata.device == new.metadata.device &&
            old.entry.metadata.inode == new.metadata.inode && old.entry.metadata.mode & 0o170000 == new.metadata.mode & 0o170000
    }
    private struct MoveCandidates {
        var removedID: UInt64 = 0
        var removed: UInt8 = 0
        var added: UInt8 = 0
    }
    func applying(_ changes: some DeltaBatch, root: String, entries replacement: EntryTable? = nil) throws -> EntryIdentities {
        // Referenced batches lend their existing full paths. Array callers keep
        // the root-relative boundary API without another retained tuple array.
        let updates = changes.indices.lazy.map { (changes.fullPath(at: $0, root: root), changes.entry(at: $0)) }
        var result = self; result.token = nil; result.usedPackedMoveCorrelations = false
        // Decide same-path identity once, against the original generation.
        // Count both correlation sides before allocating a table: pure creates,
        // deletes and metadata batches have no possible move intersection.
        // Four transient bytes per change replace repeated old-generation path
        // resolution in both move correlation and unbinding. Zero is the virtual
        // root, never a present indexed node; local coordinates fit UInt32.
        let verified: VerifiedLocalNodes? = replacement.flatMap { replacement in
            guard recoveryPathEqual(root, entries.root), recoveryPathEqual(root, replacement.root),
                  let value = changes.verifiedLocalNodes(before: entries, after: replacement),
                  value.count == changes.count, value.matches(before: entries, after: replacement) else { return nil }
            return value
        }
        // A complete verified batch can change records without changing any
        // binding. Defer the per-change assignment arena until it is needed.
        // A mixed batch reuses this checked prefix rather than comparing its
        // objects a second time after the first identity-affecting change.
        var unchangedPrefix = 0
        if let verified, let replacement, entries.count == replacement.count,
           entries.lineage == replacement.lineage, bindings.lineage == replacement.lineage {
            for row in changes.indices {
                let local = verified.before(at: row)
                guard local != 0, local == verified.after(at: row),
                      let old = node(atLocal: UInt64(local)), let entry = changes.entry(at: row),
                      sameObject(old, entry) else { break }
                unchangedPrefix += 1
            }
            if unchangedPrefix == changes.count {
                result.entries = replacement
                guard result.bindings.count == result.entries.count else {
                    throw invalidIndex("updated identity count mismatch")
                }
                return result
            }
        }
        var assigned = [UInt64](repeating: 0, count: changes.count)
        var oldLocals = verified == nil ? [UInt32](repeating: 0, count: changes.count) : []
        func oldLocal(at row: Int) -> UInt32 {
            if let verified { return verified.before(at: row) }
            return oldLocals[row]
        }
        var removedCount = 0, addedCount = 0
        var oldLookup = entries.makePathLookup()
        if let verified {
            for row in changes.indices.prefix(unchangedPrefix) {
                guard let stable = bindingStable(atLocal: UInt64(verified.before(at: row))) else {
                    throw invalidIndex("missing unchanged identity binding")
                }
                assigned[row] = stable
            }
            for row in changes.indices.dropFirst(unchangedPrefix) {
                let local = verified.before(at: row)
                let old = local == 0 ? nil : node(atLocal: UInt64(local))
                let entry = changes.entry(at: row)
                if let old, let entry, sameObject(old, entry) { assigned[row] = old.id; continue }
                if old?.observation?.canCorrelateMove == true { removedCount += 1 }
                if entry?.observation?.canCorrelateMove == true { addedCount += 1 }
            }
        } else {
            for (row, (path, entry)) in updates.enumerated() {
                let local = oldLookup.localNode(at: path)
                if let local { oldLocals[row] = UInt32(local) }
                let old = local.flatMap { node(atLocal: $0) }
                if let old, let entry, sameObject(old, entry) { assigned[row] = old.id; continue }
                if old?.observation?.canCorrelateMove == true { removedCount += 1 }
                if entry?.observation?.canCorrelateMove == true { addedCount += 1 }
            }
        }
        func forEachRemoved(_ body: (ObjectObservation, UInt64, UInt32) throws -> Void) rethrows {
            for row in changes.indices where assigned[row] == 0 && oldLocal(at: row) != 0 {
                guard let old = node(atLocal: UInt64(oldLocal(at: row))),
                      let observation = old.observation, observation.canCorrelateMove else { continue }
                try body(observation.object, old.id, oldLocal(at: row))
            }
        }
        func forEachAdded(_ body: (ObjectObservation, UInt32) throws -> Void) rethrows {
            for row in changes.indices where assigned[row] == 0 {
                guard let observation = changes.entry(at: row)?.observation, observation.canCorrelateMove else { continue }
                try body(observation.object, verified?.after(at: row) ?? 0)
            }
        }
        // Store only the smaller side, then count its intersection with the
        // other side. Saturation still rejects ambiguous removals/additions.
        var packed: PackedMoveCorrelations?
        if let replacement {
            packed = try PackedMoveCorrelations.make(changes: changes, root: root,
                before: entries, after: replacement, verified: verified,
                removedCount: removedCount, addedCount: addedCount)
        }
        result.usedPackedMoveCorrelations = packed != nil
        var correlations: [ObjectObservation: MoveCandidates] = [:]
        if let packed {
            if packed.storesRemoved {
                try forEachRemoved { object, _, local in try packed.recordRemoval(object, local: local) }
                try forEachAdded { object, local in try packed.recordAddition(object, local: local) }
            } else {
                try forEachAdded { object, local in try packed.recordAddition(object, local: local) }
                try forEachRemoved { object, _, local in try packed.recordRemoval(object, local: local) }
            }
        } else if removedCount > 0, addedCount > 0, removedCount <= addedCount {
            forEachRemoved { object, stable, _ in
                var value = correlations[object, default: MoveCandidates()]
                value.removedID = stable; value.removed = min(2, value.removed + 1)
                correlations[object] = value
            }
            forEachAdded { object, _ in
                guard var value = correlations[object] else { return }
                value.added = min(2, value.added + 1); correlations[object] = value
            }
        } else if removedCount > 0, addedCount > 0 {
            forEachAdded { object, _ in
                var value = correlations[object, default: MoveCandidates()]
                value.added = min(2, value.added + 1); correlations[object] = value
            }
            forEachRemoved { object, stable, _ in
                guard var value = correlations[object] else { return }
                value.removedID = stable; value.removed = min(2, value.removed + 1)
                correlations[object] = value
            }
        }
        // Determine IDs against the original generation before rebinding local slots.
        // A deleted local slot may already have been reused for an unrelated file.
        for row in changes.indices where assigned[row] == 0 {
            guard let entry = changes.entry(at: row) else { continue }
            let id: UInt64
            if let packed, let observation = entry.observation, observation.canCorrelateMove {
                if let local = packed.uniqueRemovedLocal(for: observation.object) {
                    guard let stable = bindingStable(atLocal: UInt64(local)) else {
                        throw invalidIndex("missing correlated identity binding")
                    }
                    id = stable
                } else { id = try result.allocate() }
            } else if let observation = entry.observation, observation.canCorrelateMove,
                    let candidate = correlations[observation.object], candidate.added == 1, candidate.removed == 1 {
                id = candidate.removedID
            } else { id = try result.allocate() }
            assigned[row] = id
        }
        packed = nil
        correlations.removeAll(keepingCapacity: false)
        if let replacement { result.entries = replacement }
        else {
            // Used by isolated/reference callers. The resident passes its COW tree.
            for (path, entry) in updates { result.entries[path] = entry }
        }
        // The replacement is now immutable for the remainder of this operation.
        // Separate cursors never reuse coordinates across generations or lineages.
        var newLookup = result.entries.makePathLookup()
        if let verified {
            // Both immutable table views and the exact root matched before the
            // operation. Preserve the same clear-before-bind order as the path
            // reference, including replacements and recycled local slots.
            for row in changes.indices {
                let local = UInt64(verified.before(at: row))
                if local != 0, let stable = bindingStable(atLocal: local) {
                    if UInt64(verified.after(at: row)) == local, assigned[row] == stable { continue }
                    try result.unbind(local: local, stable: stable)
                }
            }
            for row in changes.indices where assigned[row] != 0 {
                let stable = assigned[row], local = UInt64(verified.after(at: row))
                guard local != 0 else { throw invalidIndex("missing updated identity path") }
                if result.bindings.matches(local: UInt32(local), stable: stable) { continue }
                try result.bind(local: local, stable: stable)
            }
        } else if result.entries.lineage == entries.lineage {
            // Clear all changed coordinates before assigning any new ones. This
            // handles rename cycles, replacements and recycled local slots.
            for (row, (path, _)) in updates.enumerated() {
                let local = UInt64(oldLocals[row])
                if local != 0, let stable = bindingStable(atLocal: local) {
                    if newLookup.localNode(at: path) == local, assigned[row] == stable { continue }
                    try result.unbind(local: local, stable: stable)
                }
            }
            oldLocals.removeAll(keepingCapacity: false)
            for (row, (path, _)) in updates.enumerated() where assigned[row] != 0 {
                let stable = assigned[row]
                guard let local = newLookup.localNode(at: path) else { throw invalidIndex("missing updated identity path") }
                if result.bindings.matches(local: UInt32(local), stable: stable) { continue }
                try result.bind(local: local, stable: stable)
            }
        } else {
            // A full scan has a fresh local coordinate space. Rebind unchanged
            // durable IDs too; local row numbers are never durable identities.
            oldLocals.removeAll(keepingCapacity: false)
            var assignments = PagedIdentityMap()
            for (row, (path, _)) in updates.enumerated() where assigned[row] != 0 {
                guard let local = newLookup.localNode(at: path) else { throw invalidIndex("missing updated identity path") }
                assignments[local] = assigned[row]
            }
            var locals = PagedIdentityMap(), stableIDs = PagedIdentityMap()
            try result.entries.forEachNode { local, path, _, _ in
                guard let stable = assignments[local] ?? oldLookup.localNode(at: path).flatMap({ bindingStable(atLocal: $0) }) else {
                    throw invalidIndex("reconciliation omitted identity changes")
                }
                guard locals[local] == nil, stableIDs[stable] == nil else { throw invalidIndex("duplicate reconciled identity") }
                locals[local] = stable; stableIDs[stable] = local
            }
            result.bindings = try IdentityBindings(validatedLocal: locals, validatedStable: stableIDs, lineage: result.entries.lineage)
        }
        guard result.bindings.count == result.entries.count else {
            throw invalidIndex("updated identity count mismatch")
        }
        return result
    }

    /// Replay operates on an unpublished COW candidate only. The codec validates
    /// the entire input before invoking these helpers and commits both values
    /// together. Local coordinates are never persisted in the delta.
    mutating func setToken(_ token: SnapshotToken) { self.token = token }
    func validateReplay(parent: SnapshotToken, session: UUID, priorNextID: UInt64,
                        nextID: UInt64, entries: EntryTable) throws {
        guard self.session == session, self.nextID == priorNextID,
              nextID >= priorNextID, nextID > 0, token == parent,
              bindings.lineage == entries.lineage, bindings.count == entries.count else {
            throw invalidIndex("identity delta checkpoint mismatch")
        }
    }
    func replayStable(at local: UInt64) -> UInt64? { bindingStable(atLocal: local) }
    func replayContains(stable: UInt64) -> Bool { bindingLocal(forStable: stable) != nil }
    mutating func replayUnbind(local: UInt64, expectedStable: UInt64) throws {
        try unbind(local: local, stable: expectedStable)
    }
    mutating func replayBind(local: UInt64, stable: UInt64) throws { try bind(local: local, stable: stable) }
    func replayParent(of local: UInt64, in table: EntryTable) throws -> UInt64 {
        guard let edge = table.edge(atNode: local) else { throw invalidIndex("identity replay missing edge") }
        if edge.parent == 0 { return 0 }
        guard let parent = bindingStable(atLocal: edge.parent) else { throw invalidIndex("identity replay unbound parent") }
        return parent
    }
    mutating func finishReplay(entries: EntryTable, token: SnapshotToken, nextID: UInt64) throws {
        guard entries.lineage == bindings.lineage, entries.count == bindings.count else {
            throw invalidIndex("identity replay final binding count")
        }
        self.entries = entries; self.token = token; self.nextID = nextID
    }

}
