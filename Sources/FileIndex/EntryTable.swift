import Foundation

/// COW node tree. Full paths are resolved at the boundary, not stored as dictionary keys.
/// These local node IDs are implementation details, distinct from durable selection IDs.
struct EntryTable: Sequence, Equatable {
    typealias Element = (key: String, value: TreeEntry)
    let root: String
    /// Copies share local coordinates; a new scan creates a new coordinate space.
    let lineage = UUID()
    private var nodes = CompactTreeStorage()
    /// True only for an unchanged captured COW view, not merely equal row IDs.
    func sameStorageView(as other: EntryTable) -> Bool {
        lineage == other.lineage && recoveryPathEqual(root, other.root) && nodes.sameStorageView(as: other.nodes)
    }
    var count: Int { nodes.count }
    var storageBytes: Int { nodes.storageBytes }
    var mappedRecordRows: Int { nodes.mappedRecordRows }
    var coordinateLimit: Int { nodes.coordinateLimit }
    var mutableHierarchyPages: Int { nodes.allocatedPages }
    var ownedHierarchyNameBytes: Int { nodes.nameBytes }
    var ownedHierarchyNameCapacityBytes: Int { nodes.nameCapacityBytes }
    var mappedIdentityBase: MappedIdentityColumns? { nodes.mappedIdentityBase }
    func remappingDevices(_ devices: DeviceNumberTranslation) throws -> EntryTable {
        // Validate every present row without constructing paths or copying records.
        // Unknown devices must not accidentally enter another volume's namespace.
        try nodes.forEachPresentNode { id in
            guard let entry = nodes.entry(at: id), devices.devices[entry.metadata.device] != nil else {
                throw invalidIndex("indexed device missing from recovered volume inventory")
            }
        }
        var result = self
        result.nodes.remapDevices(devices)
        return result
    }
    func forEachPresentNode(_ body: (UInt32) throws -> Void) rethrows {
        try nodes.forEachPresentNode(body)
    }
    func forEachSubtreePresentNode(at root: UInt32, _ body: (UInt32) -> Void) {
        nodes.forEachSubtreePresentNode(at: root, body)
    }
    func subtreePresentCount(at root: UInt32) -> Int {
        var total = 0
        nodes.forEachSubtreePresentNode(at: root) { _ in total += 1 }
        return total
    }
    func directChildNodes(of parent: UInt32) -> [UInt32] {
        var result: [UInt32] = []
        nodes.forEachChild(of: parent) { if nodes.containsNode($0) { result.append($0) } }
        return result
    }
    func name(atNode id: UInt32) -> String { nodes.name(id) }
    /// Reconciliation already knows the parent coordinate; unchanged records keep
    /// their mapped backing and do not copy metadata/name/adjacency pages.
    mutating func reconcile(name: String, entry: TreeEntry, parent: UInt32) -> (id: UInt32, changed: Bool) {
        if let id = nodes.find(name: name, parent: parent) {
            let changed = !observedEqual(nodes.entry(at: id), entry)
            if changed { nodes.setEntry(entry, at: id) }
            return (id, changed)
        }
        return (nodes.insert(name: name, entry: entry, parent: parent), true)
    }
    func childNode(name: String, parent: UInt32) -> UInt32? { nodes.find(name: name, parent: parent) }
    func borrowedNameSource(_ id: UInt32) -> (base: MappedTreeBase, row: Int)? { nodes.borrowedNameSource(id) }
    func nameBytesEqual(_ name: String, at id: UInt32) -> Bool { nodes.nameBytesEqual(name, at: id) }
    mutating func remove(atNode id: UInt32) {
        guard nodes[id]?.present == true else { return }
        nodes.setEntry(nil, at: id)
        prune(id)
    }
    init(root: String = "/") { self.root = root }
    init(decoded: DecodedSegment) throws {
        root = decoded.manifest.root; nodes = try CompactTreeStorage(decoded: decoded)
    }
    init(root: String, base: MappedTreeBase, records: MappedEntryRecords, identities: MappedIdentityColumns) throws {
        self.root = root
        nodes = try CompactTreeStorage(base: base, records: records, identities: identities)
    }
    private func components(_ path: String) -> [String]? {
        if recoveryPathEqual(path, root) { return [] }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.utf8.starts(with: prefix.utf8) else { return nil }
        // A leading combining scalar can join the slash into one Character.
        let parts = path.utf8.dropFirst(prefix.utf8.count).split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts
    }
    private func identifier(_ path: String) -> UInt32? {
        guard let parts = components(path) else { return nil }
        var parent: UInt32 = 0
        for part in parts {
            guard let child = nodes.find(name: part, parent: parent) else { return nil }
            parent = child
        }
        return parent
    }
    func localNode(at path: String) -> UInt64? {
        guard let id = identifier(path), nodes.containsNode(id) else { return nil }
        return UInt64(id)
    }
    /// A lookup cursor pins one immutable tree generation and remembers only the
    /// last successfully resolved ancestor chain. Adjacent batch paths usually
    /// share most ancestors; their lookups need not restart at the volume root.
    /// No per-file path dictionary or dense coordinate sidecar is retained.
    struct PathLookup {
        private let table: EntryTable
        private var prefix: [String] = []
        private var coordinates: [UInt32] = [0]
        init(_ table: EntryTable) { self.table = table }

        mutating func localNode(at path: String) -> UInt64? {
            guard let parts = table.components(path) else { return nil }
            var shared = 0
            while shared < Swift.min(parts.count, prefix.count), parts[shared] == prefix[shared] { shared += 1 }
            prefix.removeSubrange(shared..<prefix.count)
            coordinates.removeSubrange((shared + 1)..<coordinates.count)
            var parent = coordinates[shared]
            for part in parts.dropFirst(shared) {
                guard let child = table.nodes.find(name: part, parent: parent) else { return nil }
                prefix.append(part); coordinates.append(child); parent = child
            }
            guard table.nodes.containsNode(parent) else { return nil }
            return UInt64(parent)
        }
    }
    /// A table-free lookup cursor for mutating loops: avoids retaining a copy of
    /// `EntryTable` so in-place `setEntry`/`subscript` mutations stay COW-free.
    struct PathCursor {
        private var prefix: [String] = []
        private var coordinates: [UInt32] = [0]

        mutating func invalidate() {
            prefix.removeAll(keepingCapacity: true)
            coordinates.removeAll(keepingCapacity: true)
            coordinates.append(0)
        }

        mutating func localNode(at path: String, in table: EntryTable) -> UInt64? {
            guard let parts = table.components(path) else { return nil }
            var shared = 0
            while shared < Swift.min(parts.count, prefix.count), parts[shared] == prefix[shared] { shared += 1 }
            prefix.removeSubrange(shared..<prefix.count)
            coordinates.removeSubrange((shared + 1)..<coordinates.count)
            var parent = coordinates[shared]
            for part in parts.dropFirst(shared) {
                guard let child = table.nodes.find(name: part, parent: parent) else { return nil }
                prefix.append(part); coordinates.append(child); parent = child
            }
            guard table.nodes.containsNode(parent) else { return nil }
            return UInt64(parent)
        }
    }
    func makePathLookup() -> PathLookup { PathLookup(self) }
    func containsNode(_ id: UInt64) -> Bool {
        guard let local = UInt32(exactly: id) else { return false }
        return nodes.containsNode(local)
    }
    func recordPage(_ number: UInt32) -> EntryRecordPage? { nodes.recordPage(number) }
    func entry(atNode id: UInt64) -> TreeEntry? {
        guard let local = UInt32(exactly: id) else { return nil }
        return nodes.entry(at: local)
    }
    /// Update an already-resolved existing node in O(1) without repeating a
    /// root-to-leaf path traversal via `ensure(_:)`.
    mutating func setEntry(_ entry: TreeEntry, atNode id: UInt32) {
        precondition(id != 0, "search root is not a result entry")
        nodes.setEntry(entry, at: id)
    }
    func edge(atNode id: UInt64) -> (parent: UInt64, name: String)? {
        guard let local = UInt32(exactly: id), let parent = nodes.parent(local) else { return nil }
        return (UInt64(parent), nodes.name(local))
    }
    func parentNode(at id: UInt32) -> UInt32? { nodes.parent(id) }
    /// Full paths are temporary values at API boundaries, including selection resolution.
    func path(atNode id: UInt64) -> String? {
        if id == 0 { return root }
        guard var current = UInt32(exactly: id) else { return nil }
        var names: [String] = []
        while current != 0 {
            guard let parent = nodes.parent(current) else { return nil }
            names.append(nodes.name(current)); current = parent
        }
        return (root == "/" ? "" : root) + "/" + names.reversed().joined(separator: "/")
    }
    /// Direct UTF-8 construction avoids intermediate component Strings and
    /// joining buffers. Existing path(atNode:) remains the independent oracle.
    func pathUTF8(atNode id: UInt64) -> String? {
        if id == 0 { return root }
        guard var current = UInt32(exactly: id) else { return nil }
        var chain: [UInt32] = []
        let rootCount = root == "/" ? 0 : root.utf8.count
        var capacity = rootCount
        while current != 0 {
            guard chain.count < coordinateLimit, let parent = nodes.parent(current) else { return nil }
            let length = nodes.withNameUTF8(current) { $0.count }
            let (withName, nameOverflow) = capacity.addingReportingOverflow(length)
            let (withSlash, slashOverflow) = withName.addingReportingOverflow(1)
            guard !nameOverflow, !slashOverflow else { return nil }
            capacity = withSlash; chain.append(current); current = parent
        }
        var prefix = root
        return String(unsafeUninitializedCapacity: capacity) { output in
            var offset = 0
            if rootCount > 0 {
                prefix.withUTF8 { bytes in
                    output.baseAddress!.initialize(from: bytes.baseAddress!, count: bytes.count)
                    offset += bytes.count
                }
            }
            for node in chain.reversed() {
                output.baseAddress!.advanced(by: offset).initialize(to: 47)
                offset += 1
                nodes.withNameUTF8(node) { bytes in
                    if !bytes.isEmpty {
                        output.baseAddress!.advanced(by: offset).initialize(from: bytes.baseAddress!, count: bytes.count)
                        offset += bytes.count
                    }
                }
            }
            assert(offset == capacity)
            return offset
        }
    }
    private mutating func ensure(_ path: String) -> UInt32 {
        guard let parts = components(path) else { preconditionFailure("entry outside tree root") }
        var parent: UInt32 = 0
        for part in parts { parent = nodes.insert(name: part, entry: nil, parent: parent) }
        return parent
    }
    /// Scanner parent row IDs avoid repeatedly parsing complete paths during construction.
    @discardableResult mutating func insert(name: String, entry: TreeEntry?, parent: UInt64) -> UInt64 {
        guard let local = UInt32(exactly: parent) else { preconditionFailure("invalid local parent") }
        return UInt64(nodes.insert(name: name, entry: entry, parent: local))
    }
    mutating func insertBase(name: String, row: Int, base: MappedEntryRecords, parent: UInt64) throws -> UInt64 {
        guard let local = UInt32(exactly: parent) else { throw invalidIndex("invalid base parent coordinate") }
        let id = nodes.insert(name: name, entry: nil, parent: local, base: base)
        guard Int(id) == row + 1 else { throw invalidIndex("invalid base record coordinate") }
        return UInt64(id)
    }
    subscript(path: String) -> TreeEntry? {
        get { identifier(path).flatMap { nodes.entry(at: $0) } }
        set {
            if let entry = newValue {
                let id = ensure(path)
                precondition(id != 0, "search root is not a result entry")
                nodes.setEntry(entry, at: id)
            } else if let id = identifier(path), id != 0, let node = nodes[id], node.present {
                nodes.setEntry(nil, at: id)
                prune(id)
            }
        }
    }
    /// Replay may temporarily create placeholder parents. None may survive publication.
    /// Cycles cannot be formed by insertion and moveSubtree checks ancestor chains.
    func validateHierarchy() throws {
        var pending = nodes.children(0), visited = 0
        while let id = pending.popLast() {
            guard let entry = nodes.entry(at: id) else { throw invalidIndex("missing replay parent") }
            let descendants = nodes.children(id)
            if !descendants.isEmpty {
                guard entry.metadata.isDirectory else { throw invalidIndex("non-directory replay parent") }
                pending.append(contentsOf: descendants)
            }
            visited += 1
        }
        guard visited == count else { throw invalidIndex("unreachable replay entries") }
    }
    /// Legacy records resolve a full path; compact records reuse the already bound parent.
    mutating func restoreIdentity(_ observation: EntryObservation?, at path: String) throws -> (nodeID: UInt64, entry: TreeEntry) {
        guard let id = identifier(path), let actual = self.path(atNode: UInt64(id)), recoveryPathEqual(actual, path) else {
            throw invalidIndex("invalid persisted identity path")
        }
        return (UInt64(id), try restoreObservation(observation, nodeID: id))
    }
    mutating func restoreIdentity(_ observation: EntryObservation?, name: String, parent: UInt64) throws -> (nodeID: UInt64, entry: TreeEntry) {
        let id = try identityNode(name: name, parent: parent)
        return (id, try restoreObservation(observation, nodeID: UInt32(id)))
    }
    func identityNode(name: String, parent: UInt64) throws -> UInt64 {
        guard let parent = UInt32(exactly: parent),
              parent == 0 || nodes.entry(at: parent)?.metadata.isDirectory == true,
              let id = nodes.find(name: name, parent: parent),
              recoveryPathEqual(nodes.name(id), name) else { throw invalidIndex("invalid persisted identity edge") }
        return UInt64(id)
    }
    /// Validate each ancestor once for a batch. Resolving the changed path is
    /// O(depth); traversing its parent coordinates no longer reparses O(depth²)
    /// bytes or repeats common ancestors for every changed sibling.
    func validateParents(of path: String, validated: inout Set<UInt32>) throws {
        var lookup = makePathLookup()
        try validateParents(of: path, lookup: &lookup, validated: &validated)
    }
    func validateParents(of path: String, lookup: inout PathLookup, validated: inout Set<UInt32>) throws {
        guard let raw = lookup.localNode(at: path), let id = UInt32(exactly: raw), nodes.containsNode(id),
              var parent = nodes.parent(id) else {
            throw invalidIndex("paged change has a missing entry")
        }
        while parent != 0 && !validated.contains(parent) {
            guard nodes.containsNode(parent), nodes.entry(at: parent)?.metadata.isDirectory == true,
                  let next = nodes.parent(parent) else {
                throw invalidIndex("paged change has a missing parent")
            }
            validated.insert(parent); parent = next
        }
    }
    /// Update only after the observation validates; COW keeps existing tree views intact.
    mutating func restoreObservation(_ observation: EntryObservation?, nodeID id: UInt32) throws -> TreeEntry {
        guard var entry = nodes.entry(at: id) else {
            throw invalidIndex("invalid persisted identity")
        }
        if let observed = observation {
            guard observed.object.device == entry.metadata.device, observed.object.inode == entry.metadata.inode,
                  observed.object.type == entry.metadata.mode & 0o170000,
                  (0..<1_000_000_000).contains(observed.object.birthNanoseconds) else { throw invalidIndex("identity observation mismatch") }
        }
        entry.observation = observation; nodes.setObservation(observation, at: id)
        return entry
    }
    private mutating func prune(_ start: UInt32) {
        var id = start
        while id != 0, let node = nodes[id], !node.present, node.firstChild == 0 {
            nodes.removeLeaf(id); id = node.parent
        }
    }
    @discardableResult mutating func removeValue(forKey path: String) -> TreeEntry? {
        let old = self[path]; self[path] = nil; return old
    }
    mutating func merge(_ other: EntryTable, uniquingKeysWith combine: (TreeEntry, TreeEntry) -> TreeEntry) {
        for (path, entry) in other { self[path] = self[path].map { combine($0, entry) } ?? entry }
    }
    /// A checked edge change preserves every descendant node and old COW snapshots.
    mutating func moveSubtree(from source: String, to destination: String) throws {
        guard let id = identifier(source), id != 0, let node = nodes[id], nodes.entry(at: id)?.metadata.isDirectory == true,
              identifier(destination) == nil, let slash = destination.utf8.lastIndex(of: 47) else { throw invalidIndex("invalid subtree move") }
        let bytes = destination.utf8
        let parentPath = slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self)
        let name = String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
        guard let parent = identifier(parentPath), parent == 0 || nodes.entry(at: parent)?.metadata.isDirectory == true,
              !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), components(destination) != nil else { throw invalidIndex("invalid subtree destination") }
        var ancestor = parent
        while ancestor != 0 {
            guard ancestor != id, let item = nodes[ancestor] else { throw invalidIndex("subtree move creates a cycle") }
            ancestor = item.parent
        }
        let oldParent = node.parent
        nodes.move(id, name: name, parent: parent)
        prune(oldParent)
    }
    var keys: LazyMapSequence<EntryTable, String> { lazy.map { $0.key } }
    func directChildren(of path: String) -> Set<String> {
        guard let id = identifier(path) else { return [] }
        let ids = nodes.children(id)
        return Set(ids.compactMap { child in
            guard let node = nodes[child], node.present else { return nil }
            return (path == "/" ? "" : path) + "/" + nodes.name(child)
        })
    }
    func directChildNodes(of path: String) -> [UInt32] {
        guard let id = identifier(path) else { return [] }
        return nodes.children(id).filter { nodes[$0]?.present == true }
    }
    func subtree(at path: String) -> [String] {
        guard let id = identifier(path) else { return [] }
        var pending = [(id, path)], result: [String] = []
        while let (id, path) = pending.popLast() {
            if nodes.entry(at: id) != nil { result.append(path) }
            for child in nodes.children(id) {
                pending.append((child, (path == "/" ? "" : path) + "/" + nodes.name(child)))
            }
        }
        return result
    }
    /// Optional bounded query repair. Visit one child at a time instead of
    /// allocating a wide directory's child array or every descendant path.
    /// False requests fallback on a stopped visit or a Unicode byte alias.
    func visitSubtreePaths(at path: String, _ visit: (String) -> Bool) -> Bool {
        guard let id = identifier(path), nodes.entry(at: id) != nil else { return true }
        guard let actual = self.path(atNode: UInt64(id)), recoveryPathEqual(actual, path) else { return false }
        if !visit(path) { return false }
        struct Frame { let prefix: String; var next: UInt32 }
        var stack = [Frame(prefix: path + "/", next: nodes[id]?.firstChild ?? 0)]
        while !stack.isEmpty {
            let last = stack.count - 1, child = stack[last].next
            if child == 0 { stack.removeLast(); continue }
            guard let node = nodes[child] else { return false }
            stack[last].next = node.next
            let full = stack[last].prefix + nodes.name(child)
            if node.present && !visit(full) { return false }
            if node.firstChild != 0 { stack.append(Frame(prefix: full + "/", next: node.firstChild)) }
        }
        return true
    }
    /// Temporary coordinates for reconciliation; never expand every descendant path.
    func subtreeNodes(at path: String) -> [UInt32] {
        guard let id = identifier(path) else { return [] }
        var pending = [id], result: [UInt32] = []
        while let id = pending.popLast() {
            if nodes.entry(at: id) != nil { result.append(id) }
            pending.append(contentsOf: nodes.children(id))
        }
        return result
    }
    func makeIterator() -> AnyIterator<Element> {
        let captured = self
        var pending: [(UInt32, String)] = [(0, root)]
        return AnyIterator {
            while let (id, path) = pending.popLast() {
                for child in captured.nodes.children(id) {
                    pending.append((child, (path == "/" ? "" : path) + "/" + captured.nodes.name(child)))
                }
                if let entry = captured.nodes.entry(at: id) { return (path, entry) }
            }
            return nil
        }
    }
    /// Startup page construction needs node provenance and basename without parsing full paths.
    func forEachNode(_ body: (UInt64, String, String, TreeEntry) throws -> Void) rethrows {
        var pending: [(UInt32, String)] = [(0, root)]
        while let (id, path) = pending.popLast() {
            for child in nodes.children(id) {
                pending.append((child, (path == "/" ? "" : path) + "/" + nodes.name(child)))
            }
            if let entry = nodes.entry(at: id) { try body(UInt64(id), path, nodes.name(id), entry) }
        }
    }
    /// Same canonical task order as the path cursor, with no complete path
    /// construction. Used only while pinning this immutable coordinate view.
    func forEachCanonicalID(_ body: (UInt32) throws -> Void) rethrows {
        struct Frame { let tasks: [UInt64]; var next = 0 }
        var stack = [Frame(tasks: nodes.canonicalTasks(0))]
        while !stack.isEmpty {
            let last = stack.count - 1
            if stack[last].next == stack[last].tasks.count { stack.removeLast(); continue }
            let task = stack[last].tasks[stack[last].next]
            stack[last].next += 1
            let id = UInt32(task >> 1)
            if task & 1 == 0 { try body(id) }
            else { stack.append(Frame(tasks: nodes.canonicalTasks(id))) }
        }
    }
    /// Stream exact UTF-8 path order. Only active ancestor prefixes and integer
    /// sibling tasks survive a callback; wide directories never queue Strings.
    /// Iterative traversal also avoids call-stack growth for deep hierarchies.
    func forEachCanonicalNode(_ body: (UInt32, String, String) throws -> Void) rethrows {
        struct Frame {
            let prefix: String
            let tasks: [UInt64]
            var next = 0
        }
        var stack = [Frame(prefix: root == "/" ? "/" : root + "/", tasks: nodes.canonicalTasks(0))]
        while !stack.isEmpty {
            let last = stack.count - 1
            if stack[last].next == stack[last].tasks.count { stack.removeLast(); continue }
            let task = stack[last].tasks[stack[last].next]
            stack[last].next += 1
            let id = UInt32(task >> 1), name = nodes.name(id)
            let path = stack[last].prefix + name
            if task & 1 == 0 { try body(id, path, name) }
            else { stack.append(Frame(prefix: path + "/", tasks: nodes.canonicalTasks(id))) }
        }
    }
    /// Prototype pull cursor captures immutable COW nodes. Only ancestor paths
    /// and integer sibling tasks survive each next() call.
    struct CanonicalCursor {
        private struct Frame {
            let prefix: String
            let tasks: [UInt64]
            var next = 0
        }
        private let nodes: CompactTreeStorage
        private var stack: [Frame]
        fileprivate init(nodes: CompactTreeStorage, root: String) {
            self.nodes = nodes
            stack = [Frame(prefix: root == "/" ? "/" : root + "/", tasks: nodes.canonicalTasks(0))]
        }
        mutating func next() -> (id: UInt32, path: String)? {
            while !stack.isEmpty {
                let last = stack.count - 1
                if stack[last].next == stack[last].tasks.count { stack.removeLast(); continue }
                let task = stack[last].tasks[stack[last].next]
                stack[last].next += 1
                let id = UInt32(task >> 1), path = stack[last].prefix + nodes.name(id)
                if task & 1 == 0 { return (id, path) }
                stack.append(Frame(prefix: path + "/", tasks: nodes.canonicalTasks(id)))
            }
            return nil
        }
    }
    func makeCanonicalCursor() -> CanonicalCursor { CanonicalCursor(nodes: nodes, root: root) }
    static func == (lhs: EntryTable, rhs: EntryTable) -> Bool {
        lhs.count == rhs.count && lhs.allSatisfy { rhs[$0.key] == $0.value }
    }
}
