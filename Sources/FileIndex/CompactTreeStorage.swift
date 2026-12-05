import Foundation
import Darwin

/// One name arena per 256 local nodes, compact integer adjacency, and a name
/// lookup containing only integer slots. Copies share pages and hash shards;
/// edits copy touched pages, not a complete hierarchy or per-file String objects.
/// Local coordinates are UInt32 (0 = root, max = reserved), never durable IDs.
struct CompactTreeStorage {
    struct Node {
        var parent: UInt32 = 0
        var firstChild: UInt32 = 0
        var next: UInt32 = 0
        var previous: UInt32 = 0
        // In a materialized edge page, max borrows this coordinate's original
        // base name. Adjacency edits must not copy 256 unchanged names.
        var nameOffset: UInt32 = 0
        var nameLength: UInt32 = 0
        var present = false
        var indexed = false
    }
    private struct Page {
        var nodes = [Node](repeating: Node(), count: 256)
        var names: [UInt8] = []
        var used = 0
        var liveBytes = 0
        mutating func setName(_ name: String, row: Int) {
            if nodes[row].nameOffset != .max { liveBytes -= Int(nodes[row].nameLength) }
            precondition(!name.isEmpty && name.utf8.count < Int(UInt32.max))
            precondition(names.count + name.utf8.count < Int(UInt32.max))
            nodes[row].nameOffset = UInt32(names.count)
            nodes[row].nameLength = UInt32(name.utf8.count)
            names.append(contentsOf: name.utf8)
            liveBytes += name.utf8.count
            compactIfNeeded()
        }
        mutating func compactIfNeeded() {
            // Renames/deletions cannot grow a page's arena indefinitely. Old
            // snapshots keep their original arena until the last reader exits.
            guard names.count > max(4096, liveBytes * 2) else { return }
            var compact: [UInt8] = []; compact.reserveCapacity(liveBytes)
            for row in nodes.indices where nodes[row].nameLength != 0 && nodes[row].nameOffset != .max {
                let offset = Int(nodes[row].nameOffset), length = Int(nodes[row].nameLength)
                nodes[row].nameOffset = UInt32(compact.count)
                compact.append(contentsOf: names[offset..<offset + length])
            }
            names = compact
        }
    }
    private var pages: [UInt32: Page] = [:]
    private var base: MappedTreeBase?
    private var baseIdentities: MappedIdentityColumns?
    private var records = EntryRecordStore()
    private var index = TreeNameIndex()
    private var rootChild: UInt32 = 0
    private var nextID: UInt32 = 1
    private var freeIDs: [UInt32] = []
    private(set) var count = 0
    init() {}
    init(decoded: DecodedSegment) throws {
        base = try MappedTreeBase(decoded)
        records = EntryRecordStore(base: MappedEntryRecords(metadata: decoded.metadataBytes,
            kinds: try decoded.search.kindColumn.retainingMappedRange()))
        count = decoded.search.count; nextID = UInt32(count + 1)
        rootChild = base!.firstChild(0)
    }
    init(base: MappedTreeBase, records: MappedEntryRecords, identities: MappedIdentityColumns) throws {
        guard base.count == records.count, base.count == identities.count,
              base.search.token == identities.token else { throw invalidIndex("mapped tree generation mismatch") }
        self.base = base; baseIdentities = identities
        self.records = EntryRecordStore(base: records)
        count = base.count; nextID = UInt32(count + 1); rootChild = base.firstChild(0)
    }
    /// Initial stable-ID attachment is valid only for the untouched base rows.
    /// Any record/edge edits must use the already-attached mutable bindings.
    var mappedIdentityBase: MappedIdentityColumns? {
        guard pages.isEmpty, records.storageBytes == 0 else { return nil }
        return baseIdentities
    }
    /// Materialize one edge page, sharing every untouched page with the mapping.
    private mutating func editPage(_ number: UInt32) {
        guard pages[number] == nil else { return }
        var page = Page()
        if let base {
            for row in 0..<256 {
                let id = number << 8 | UInt32(row)
                guard let node = base.node(id) else { continue }
                page.nodes[row] = node
                page.nodes[row].nameOffset = .max
                page.used += 1
            }
        }
        pages[number] = page
    }
    var allocatedPages: Int { pages.count }
    var coordinateLimit: Int { Int(nextID) }
    /// Enumerate coordinates without constructing paths or retaining a String frontier.
    func forEachPresentNode(_ body: (UInt32) throws -> Void) rethrows {
        if let base, base.count > 0 {
            for id in UInt32(1)...UInt32(base.count) where pages[id >> 8] == nil { try body(id) }
        }
        for (number, page) in pages {
            for row in page.nodes.indices where page.nodes[row].present {
                try body((number << 8) | UInt32(row))
            }
        }
    }
    /// Logical backing bytes, excluding allocator capacity and dictionary headers.
    var storageBytes: Int {
        pages.values.reduce(records.storageBytes + index.allocatedBytes + freeIDs.count * 4 + (base?.storageBytes ?? 0)) {
            $0 + $1.nodes.count * MemoryLayout<Node>.stride + $1.names.count
        }
    }
    var nameBytes: Int { pages.values.reduce(0) { $0 + $1.names.count } }
    var mappedRecordRows: Int { records.mappedRowCount }
    mutating func remapDevices(_ devices: DeviceNumberTranslation) { records.remapDevices(devices) }
    subscript(_ id: UInt32) -> Node? {
        guard id != 0 else { return nil }
        guard let page = pages[id >> 8] else { return base?.node(id) }
        let node = page.nodes[Int(id & 255)]
        guard node.nameLength != 0 else { return nil }
        return node
    }
    func entry(at id: UInt32) -> TreeEntry? { self[id]?.present == true ? records.entry(id) : nil }
    func recordPage(_ number: UInt32) -> EntryRecordPage? { records.page(number) }
    func name(_ id: UInt32) -> String {
        guard let page = pages[id >> 8] else { return base!.name(id) }
        let node = page.nodes[Int(id & 255)]
        if node.nameOffset == .max { return base!.name(id) }
        let offset = Int(node.nameOffset), length = Int(node.nameLength)
        return String(decoding: page.names[offset..<offset + length], as: UTF8.self)
    }
    private func withNameBytes<R>(_ id: UInt32, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        guard let page = pages[id >> 8] else { return base!.search.withOriginalNameBytes(at: Int(id) - 1, body) }
        let node = page.nodes[Int(id & 255)]
        if node.nameOffset == .max { return base!.search.withOriginalNameBytes(at: Int(id) - 1, body) }
        let start = Int(node.nameOffset)
        return page.names.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[start..<start + Int(node.nameLength)])) }
    }
    private static func hash(parent: UInt32, name: String) -> UInt32 {
        // Keep the previous tree's canonical String lookup semantics: Foundation
        // paths and APFS directory enumeration can use different normalization.
        // Persisted identity binding separately requires original byte equality.
        var hasher = Hasher(); hasher.combine(parent); hasher.combine(name)
        return UInt32(truncatingIfNeeded: hasher.finalize())
    }
    private func hash(_ id: UInt32) -> UInt32 {
        Self.hash(parent: self[id]!.parent, name: name(id))
    }
    func find(name: String, parent: UInt32) -> UInt32? {
        let hash = index.isEmpty ? 0 : Self.hash(parent: parent, name: name)
        var name = name
        return name.withUTF8 { bytes in
            if !index.isEmpty, let found = index.find(hash: hash, matches: { id in
                guard let page = pages[id >> 8] else { return false }
                let node = page.nodes[Int(id & 255)]
                guard node.parent == parent else { return false }
                if Int(node.nameLength) == bytes.count, withNameBytes(id, {
                    memcmp($0.baseAddress!, bytes.baseAddress!, bytes.count) == 0
                }) { return true }
                return self.name(id) == String(decoding: bytes, as: UTF8.self)
            }) { return found }
            guard let id = base?.find(name: String(decoding: bytes, as: UTF8.self), parent: parent) else { return nil }
            if pages[id >> 8] == nil { return id }
            guard let node = self[id], node.parent == parent,
                  self.name(id) == String(decoding: bytes, as: UTF8.self) else { return nil }
            return id
        }
    }
    func children(_ parent: UInt32) -> [UInt32] {
        var current = parent == 0 ? rootChild : self[parent]?.firstChild ?? 0, result: [UInt32] = []
        while current != 0 { result.append(current); current = self[current]!.next }
        return result
    }
    /// Two kinds of integer tasks: emit this node (name), or visit its children
    /// (name + "/"). Sorting both together matters: "foo.txt" precedes
    /// "foo/child", although the directory row "foo" precedes both.
    /// No sibling name contains '/', so a visit's entire subtree is contiguous
    /// relative to the other tasks. The frontier retains no full leaf paths.
    func canonicalTasks(_ parent: UInt32) -> [UInt64] {
        var current = parent == 0 ? rootChild : self[parent]?.firstChild ?? 0
        var result: [UInt64] = []
        while current != 0 {
            let node = self[current]!
            if node.present { result.append(UInt64(current) << 1) }
            if node.firstChild != 0 { result.append((UInt64(current) << 1) | 1) }
            current = node.next
        }
        result.sort(by: taskPrecedes)
        return result
    }
    private func taskPrecedes(_ lhs: UInt64, _ rhs: UInt64) -> Bool {
        let a = UInt32(lhs >> 1), b = UInt32(rhs >> 1)
        return withNameBytes(a) { l in
            withNameBytes(b) { r in
                let al = l.count, bl = r.count
                let ap = l.baseAddress!, bp = r.baseAddress!
                let common = min(al, bl), order = memcmp(ap, bp, common)
                if order != 0 { return order < 0 }
                if al == bl { return (lhs & 1) < (rhs & 1) }
                // Equal common bytes: an emission ends here, while a visit
                // has a virtual trailing slash. Names cannot contain slash.
                if al < bl { return lhs & 1 == 0 || 47 < bp[al] }
                return rhs & 1 != 0 && ap[bl] < 47
            }
        }
    }
    mutating func setEntry(_ entry: TreeEntry?, at id: UInt32) {
        let before = self[id]!.present
        records.set(entry, at: id)
        if before != (entry != nil) {
            editPage(id >> 8)
            pages[id >> 8]!.nodes[Int(id & 255)].present = entry != nil
            count += entry == nil ? -1 : 1
        }
    }
    mutating func setObservation(_ observation: EntryObservation?, at id: UInt32) {
        records.setObservation(observation, at: id)
    }
    private mutating func setFirstChild(_ child: UInt32, of parent: UInt32) {
        if parent == 0 { rootChild = child }
        else { editPage(parent >> 8); pages[parent >> 8]!.nodes[Int(parent & 255)].firstChild = child }
    }
    private mutating func attach(_ id: UInt32, to parent: UInt32) {
        let first = parent == 0 ? rootChild : self[parent]!.firstChild
        editPage(id >> 8)
        pages[id >> 8]!.nodes[Int(id & 255)].next = first
        pages[id >> 8]!.nodes[Int(id & 255)].previous = 0
        if first != 0 { editPage(first >> 8); pages[first >> 8]!.nodes[Int(first & 255)].previous = id }
        setFirstChild(id, of: parent)
    }
    private mutating func detach(_ id: UInt32) {
        let node = self[id]!
        if node.previous == 0 { setFirstChild(node.next, of: node.parent) }
        else { editPage(node.previous >> 8); pages[node.previous >> 8]!.nodes[Int(node.previous & 255)].next = node.next }
        if node.next != 0 { editPage(node.next >> 8); pages[node.next >> 8]!.nodes[Int(node.next & 255)].previous = node.previous }
    }
    @discardableResult mutating func insert(name: String, entry: TreeEntry?, parent: UInt32,
                                           base: MappedEntryRecords? = nil) -> UInt32 {
        if let existing = find(name: name, parent: parent) {
            if let entry { setEntry(entry, at: existing) }
            return existing
        }
        precondition(parent == 0 || self[parent] != nil)
        let id: UInt32
        if let reused = freeIDs.popLast() { id = reused }
        else {
            // The searchable segment format is also limited to 32-bit rows.
            // Durable IDs remain 64-bit and are allocated separately.
            precondition(nextID < UInt32.max, "local tree coordinate capacity exceeded")
            id = nextID; nextID += 1
        }
        let page = id >> 8, row = Int(id & 255)
        editPage(page)
        pages[page]!.nodes[row].parent = parent
        pages[page]!.used += 1
        pages[page]!.setName(name, row: row)
        if let base {
            records.installBase(base, at: id)
            pages[page]!.nodes[row].present = true; count += 1
        } else { setEntry(entry, at: id) }
        attach(id, to: parent)
        index.insert(id: id, hash: Self.hash(parent: parent, name: name))
        pages[page]!.nodes[row].indexed = true
        return id
    }
    mutating func removeLeaf(_ id: UInt32) {
        let node = self[id]!
        precondition(!node.present && node.firstChild == 0)
        if node.indexed { index.remove(id: id, hash: hash(id)) }
        detach(id); editPage(id >> 8)
        let page = id >> 8, row = Int(id & 255)
        if pages[page]!.nodes[row].nameOffset != .max { pages[page]!.liveBytes -= Int(node.nameLength) }
        pages[page]!.nodes[row] = Node(); pages[page]!.used -= 1
        if pages[page]!.used == 0 && (base == nil || Int(page << 8) > base!.count) { pages[page] = nil; records.removePage(page) }
        else { pages[page]!.compactIfNeeded() }
        freeIDs.append(id)
    }
    /// The caller validates destination absence and the complete ancestor chain.
    mutating func move(_ id: UInt32, name: String, parent: UInt32) {
        if self[id]!.indexed { index.remove(id: id, hash: hash(id)) }
        detach(id); editPage(id >> 8)
        pages[id >> 8]!.nodes[Int(id & 255)].parent = parent
        pages[id >> 8]!.setName(name, row: Int(id & 255))
        attach(id, to: parent); index.insert(id: id, hash: Self.hash(parent: parent, name: name))
        pages[id >> 8]!.nodes[Int(id & 255)].indexed = true
    }
}
