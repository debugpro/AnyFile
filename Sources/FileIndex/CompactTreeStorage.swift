import Foundation
import Darwin

/// One name arena per 256 local nodes, compact integer adjacency, and a name
/// lookup containing only integer slots. Copies share pages and hash shards;
/// edits copy touched pages, not a complete hierarchy or per-file String objects.
/// Local coordinates are UInt32 (0 = root, max = reserved), never durable IDs.
struct CompactTreeStorage {
    // A witness retains its source table, hence retains this marker. Any later
    // mutation detaches the marker before touching shared semantic storage.
    private final class ViewIdentity {}
    private var viewIdentity = ViewIdentity()
    private mutating func prepareMutation() {
        if !isKnownUniquelyReferenced(&viewIdentity) { viewIdentity = ViewIdentity() }
    }
    func sameStorageView(as other: CompactTreeStorage) -> Bool { viewIdentity === other.viewIdentity }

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
    /// Existing mapped pages usually change only a parent or adjacent sibling.
    /// Keep their overrides in rank order behind a 256-bit presence bitmap.
    /// New pages and pages with more than 64 overrides use direct dense slots.
    /// Both representations use Array COW, so retained tree views stay immutable.
    private struct NodePage {
        private let base: MappedTreeBase?
        private let number: UInt32
        private var dense: Bool
        private var values: [Node]
        private var masks: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        init(number: UInt32, base: MappedTreeBase?) {
            self.number = number
            if let base, Int(number << 8) <= base.count {
                self.base = base; dense = false; values = []
            } else {
                self.base = nil; dense = true; values = [Node](repeating: Node(), count: 256)
            }
        }
        var indices: Range<Int> { 0..<256 }
        var storageBytes: Int { values.count * MemoryLayout<Node>.stride + (dense ? 0 : 32) }
        private func word(_ index: Int) -> UInt64 {
            switch index { case 0: return masks.0; case 1: return masks.1; case 2: return masks.2; default: return masks.3 }
        }
        private func position(_ row: Int, inserting: Bool = false) -> (offset: Int, present: Bool) {
            let group = row >> 6, bit = UInt64(1) << (row & 63)
            let mask = word(group), present = mask & bit != 0
            // Unchanged mapped rows need no rank calculation at all.
            guard present || inserting else { return (0, false) }
            var offset = (mask & (bit - 1)).nonzeroBitCount
            if group > 0 { offset += masks.0.nonzeroBitCount }
            if group > 1 { offset += masks.1.nonzeroBitCount }
            if group > 2 { offset += masks.2.nonzeroBitCount }
            return (offset, present)
        }
        private mutating func mark(_ row: Int) {
            let bit = UInt64(1) << (row & 63)
            switch row >> 6 { case 0: masks.0 |= bit; case 1: masks.1 |= bit; case 2: masks.2 |= bit; default: masks.3 |= bit }
        }
        private func hasBaseNode(_ row: Int) -> Bool {
            let id = number << 8 | UInt32(row)
            guard id != 0, let base else { return false }
            return Int(id) <= base.count
        }
        /// Reading one field must not reconstruct all mapped adjacency columns.
        /// In particular, filename comparisons need no parent/child links.
        func isPresent(_ row: Int) -> Bool {
            if dense { return values[row].present }
            let position = position(row)
            return position.present ? values[position.offset].present : hasBaseNode(row)
        }
        /// Read only the parent coordinate without touching child/sibling columns.
        /// Returns nil when the node has been deleted (nameLength == 0 && !present).
        func parent(_ row: Int) -> UInt32? {
            if dense {
                let node = values[row]
                return node.nameLength > 0 || node.present ? node.parent : nil
            }
            let position = position(row)
            if position.present {
                let node = values[position.offset]
                return node.nameLength > 0 || node.present ? node.parent : nil
            }
            return base?.parent(number << 8 | UInt32(row))
        }
        func borrowsPresentName(_ row: Int) -> Bool {
            let node: Node
            if dense { node = values[row] }
            else {
                let position = position(row)
                guard position.present else { return hasBaseNode(row) }
                node = values[position.offset]
            }
            return node.present && node.nameOffset == .max
        }
        func ownedName(_ row: Int) -> (offset: Int, length: Int)? {
            let node: Node
            if dense { node = values[row] }
            else {
                let position = position(row)
                guard position.present else { return nil }
                node = values[position.offset]
            }
            guard node.nameOffset != .max else { return nil }
            return (Int(node.nameOffset), Int(node.nameLength))
        }
        subscript(row: Int) -> Node {
            get {
                precondition((0..<256).contains(row))
                if dense { return values[row] }
                let position = position(row)
                if position.present { return values[position.offset] }
                guard var node = base?.node(number << 8 | UInt32(row)) else { return Node() }
                node.nameOffset = .max
                return node
            }
            set {
                precondition((0..<256).contains(row))
                if dense { values[row] = newValue; return }
                let position = position(row, inserting: true)
                if position.present { values[position.offset] = newValue; return }
                if values.count == 64 {
                    var expanded = indices.map { self[$0] }
                    expanded[row] = newValue
                    values = expanded; dense = true; masks = (0, 0, 0, 0)
                } else {
                    values.insert(newValue, at: position.offset); mark(row)
                }
            }
        }
    }
    private struct Page {
        var nodes: NodePage
        var names = HierarchyNameArena()
        var used = 0
        var liveBytes = 0
        init(number: UInt32, base: MappedTreeBase?) {
            nodes = NodePage(number: number, base: base)
            if let base {
                let first = max(1, Int(number << 8)), last = min(base.count + 1, Int(number << 8) + 256)
                used = max(0, last - first)
            }
        }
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
            var compact = HierarchyNameArena(); compact.reserveCapacity(liveBytes)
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
    /// Register an edge page without eagerly copying all its mapped nodes.
    private mutating func editPage(_ number: UInt32) {
        guard pages[number] == nil else { return }
        pages[number] = Page(number: number, base: base)
    }
    var allocatedPages: Int { pages.count }
    var coordinateLimit: Int { Int(nextID) }
    /// Enumerate coordinates without constructing paths or retaining a String frontier.
    func forEachPresentNode(_ body: (UInt32) throws -> Void) rethrows {
        if let base, base.count > 0 {
            for id in UInt32(1)...UInt32(base.count) where pages[id >> 8] == nil { try body(id) }
        }
        for (number, page) in pages {
            for row in page.nodes.indices where page.nodes.isPresent(row) {
                try body((number << 8) | UInt32(row))
            }
        }
    }
    /// Logical backing bytes, excluding allocator capacity and dictionary headers.
    var storageBytes: Int {
        pages.values.reduce(records.storageBytes + index.allocatedBytes + freeIDs.count * 4 + (base?.storageBytes ?? 0)) {
            $0 + $1.nodes.storageBytes + $1.names.count
        }
    }
    var ownedNodeBytes: Int { pages.values.reduce(0) { $0 + $1.nodes.storageBytes } }
    var nameBytes: Int { pages.values.reduce(0) { $0 + $1.names.count } }
    // Observation clone only: reserved element bytes, not physical footprint.
    var nameCapacityBytes: Int { pages.values.reduce(0) { $0 + $1.names.capacity } }
    var mappedRecordRows: Int { records.mappedRowCount }
    mutating func remapDevices(_ devices: DeviceNumberTranslation) { prepareMutation(); records.remapDevices(devices) }
    subscript(_ id: UInt32) -> Node? {
        guard id != 0 else { return nil }
        guard let page = pages[id >> 8] else { return base?.node(id) }
        let node = page.nodes[Int(id & 255)]
        guard node.nameLength != 0 else { return nil }
        return node
    }
    func entry(at id: UInt32) -> TreeEntry? {
        guard id != 0 else { return nil }
        if let page = pages[id >> 8] {
            return page.nodes.isPresent(Int(id & 255)) ? records.entry(id) : nil
        }
        guard let base, Int(id) <= base.count else { return nil }
        return records.entry(id)
    }
    func containsNode(_ id: UInt32) -> Bool {
        guard id != 0 else { return false }
        if let page = pages[id >> 8] { return page.nodes.isPresent(Int(id & 255)) }
        return base.map { Int(id) <= $0.count } ?? false
    }
    /// Read only the parent coordinate of a live/placeholder node without faulting
    /// the mapped child/sibling/position columns.
    func parent(_ id: UInt32) -> UInt32? {
        guard id != 0 else { return nil }
        if let page = pages[id >> 8] { return page.nodes.parent(Int(id & 255)) }
        return base?.parent(id)
    }
    func recordPage(_ number: UInt32) -> EntryRecordPage? { records.page(number) }
    func name(_ id: UInt32) -> String {
        guard let page = pages[id >> 8] else { return base!.name(id) }
        guard let name = page.nodes.ownedName(Int(id & 255)) else { return base!.name(id) }
        return page.names.withUnsafeBufferPointer {
            String(decoding: UnsafeBufferPointer(rebasing: $0[name.offset..<name.offset + name.length]), as: UTF8.self)
        }
    }
    /// Unchanged base names retain their original normalized key bytes too.
    /// Reused or renamed slots have owned names and must be normalized anew.
    func borrowedNameSource(_ id: UInt32) -> (base: MappedTreeBase, row: Int)? {
        guard id > 0, let base, Int(id) <= base.count else { return nil }
        if let page = pages[id >> 8], !page.nodes.borrowsPresentName(Int(id & 255)) { return nil }
        return (base, Int(id) - 1)
    }
    func nameBytesEqual(_ name: String, at id: UInt32) -> Bool {
        guard id != 0, self[id] != nil else { return false }
        var name = name
        return name.withUTF8 { bytes in withNameBytes(id) { $0.elementsEqual(bytes) } }
    }
    // Borrow only during the callback; callers first validate the node ID.
    func withNameUTF8<R>(_ id: UInt32, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        withNameBytes(id, body)
    }
    private func withNameBytes<R>(_ id: UInt32, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        guard let page = pages[id >> 8] else { return base!.search.withOriginalNameBytes(at: Int(id) - 1, body) }
        guard let name = page.nodes.ownedName(Int(id & 255)) else {
            return base!.search.withOriginalNameBytes(at: Int(id) - 1, body)
        }
        return page.names.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[name.offset..<name.offset + name.length])) }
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
    /// Enumerate direct children using contiguous CSR columns on untouched mapped
    /// base pages instead of reconstructing full `Node` structs.
    func forEachChild(of parent: UInt32, _ body: (UInt32) -> Void) {
        if parent != 0, pages[parent >> 8] == nil, let base, Int(parent) <= base.count {
            base.forEachChild(of: parent) { child in
                if pages[child >> 8] == nil || self.parent(child) == parent {
                    body(child)
                }
            }
            return
        }
        var current = parent == 0 ? rootChild : self[parent]?.firstChild ?? 0
        while current != 0 {
            body(current)
            current = self[current]!.next
        }
    }
    /// Traverse every present node in the subtree rooted at `root` (including
    /// `root` itself if present), touching only integer hierarchy columns on
    /// untouched base pages.
    func forEachSubtreePresentNode(at root: UInt32, _ body: (UInt32) -> Void) {
        guard root != 0 else { return }
        var stack: [UInt32] = [root]
        while let id = stack.popLast() {
            if containsNode(id) { body(id) }
            forEachChild(of: id) { stack.append($0) }
        }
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
        prepareMutation()
        let before = self[id]!.present
        records.set(entry, at: id)
        if before != (entry != nil) {
            editPage(id >> 8)
            pages[id >> 8]!.nodes[Int(id & 255)].present = entry != nil
            count += entry == nil ? -1 : 1
        }
    }
    mutating func setObservation(_ observation: EntryObservation?, at id: UInt32) {
        prepareMutation()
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
        prepareMutation()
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
        if pages[page]!.used == 256 { pages[page]!.names.trimCapacity() }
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
        prepareMutation()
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
        prepareMutation()
        if self[id]!.indexed { index.remove(id: id, hash: hash(id)) }
        detach(id); editPage(id >> 8)
        pages[id >> 8]!.nodes[Int(id & 255)].parent = parent
        pages[id >> 8]!.setName(name, row: Int(id & 255))
        attach(id, to: parent); index.insert(id: id, hash: Self.hash(parent: parent, name: name))
        pages[id >> 8]!.nodes[Int(id & 255)].indexed = true
    }
}
