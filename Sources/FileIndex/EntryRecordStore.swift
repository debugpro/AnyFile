import Foundation

/// A published record page is immutable. Only EntryRecordStore may mutate it,
/// after proving unique ownership; search views retain individual pages only.
final class EntryRecordPage {
    fileprivate static let empty = TreeEntry(kind: 0, metadata: EntryMetadata(device: 0, inode: 0, size: 0,
        modificationSeconds: 0, modificationNanoseconds: 0, mode: 0))
    private var values: [TreeEntry]?
    private var base: MappedEntryRecords?
    private var projection: (source: EntryRecordPage, devices: DeviceNumberTranslation)?
    private let first: Int
    private var observations: [RecordObservation]?
    // A missing override inherits the mapped observation. An explicit nil must
    // clear it without clearing the other 255 rows of this page.
    private var observed0: UInt64 = 0, observed1: UInt64 = 0, observed2: UInt64 = 0, observed3: UInt64 = 0
    // The changed bitmap covers both real overrides and deletion tombstones.
    // Unchanged rows need one presence check; ranks count only real overrides.
    private var changes: [TreeEntry] = []
    private var changed0: UInt64 = 0, changed1: UInt64 = 0, changed2: UInt64 = 0, changed3: UInt64 = 0
    // Mapped/projected deletions need no record payload. Owned dense pages
    // clear their values directly so their hot readers need no deletion branch.
    // Real overrides and tombstones are disjoint; readers still see Self.empty.
    private var deleted0: UInt64 = 0, deleted1: UInt64 = 0, deleted2: UInt64 = 0, deleted3: UInt64 = 0
    fileprivate init() { values = [TreeEntry](repeating: Self.empty, count: 256); first = 0 }
    fileprivate init(base: MappedEntryRecords, page: UInt32) { self.base = base; first = Int(page) * 256 - 1 }
    fileprivate init(projecting source: EntryRecordPage, devices: DeviceNumberTranslation) {
        projection = (source, devices); first = 0
    }
    private init(copying source: EntryRecordPage) {
        values = source.values; base = source.base; first = source.first
        projection = source.projection
        observations = source.observations; changes = source.changes
        observed0 = source.observed0; observed1 = source.observed1
        observed2 = source.observed2; observed3 = source.observed3
        changed0 = source.changed0; changed1 = source.changed1; changed2 = source.changed2; changed3 = source.changed3
        deleted0 = source.deleted0; deleted1 = source.deleted1; deleted2 = source.deleted2; deleted3 = source.deleted3
    }
    fileprivate func copy() -> EntryRecordPage { EntryRecordPage(copying: self) }
    @inline(__always) private func hasChange(_ row: Int) -> Bool {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: return changed0 & bit != 0
        case 1: return changed1 & bit != 0
        case 2: return changed2 & bit != 0
        default: return changed3 & bit != 0
        }
    }
    @inline(__always) private func hasDeletion(_ row: Int) -> Bool {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: return deleted0 & bit != 0
        case 1: return deleted1 & bit != 0
        case 2: return deleted2 & bit != 0
        default: return deleted3 & bit != 0
        }
    }
    private func markDeletion(_ row: Int, present: Bool) {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: deleted0 = present ? deleted0 | bit : deleted0 & ~bit
        case 1: deleted1 = present ? deleted1 | bit : deleted1 & ~bit
        case 2: deleted2 = present ? deleted2 | bit : deleted2 & ~bit
        default: deleted3 = present ? deleted3 | bit : deleted3 & ~bit
        }
    }
    private func markChange(_ row: Int) {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: changed0 |= bit
        case 1: changed1 |= bit
        case 2: changed2 |= bit
        default: changed3 |= bit
        }
    }
    private func deletionRank(_ row: Int) -> Int {
        let mask = (UInt64(1) << (row & 63)) - 1
        switch row >> 6 {
        case 0: return (deleted0 & mask).nonzeroBitCount
        case 1: return deleted0.nonzeroBitCount + (deleted1 & mask).nonzeroBitCount
        case 2: return deleted0.nonzeroBitCount + deleted1.nonzeroBitCount + (deleted2 & mask).nonzeroBitCount
        case 3: return deleted0.nonzeroBitCount + deleted1.nonzeroBitCount + deleted2.nonzeroBitCount + (deleted3 & mask).nonzeroBitCount
        default: return deleted0.nonzeroBitCount + deleted1.nonzeroBitCount + deleted2.nonzeroBitCount + deleted3.nonzeroBitCount
        }
    }
    /// Number of real overrides strictly before row, including sentinel 256.
    @inline(__always) private func changeRank(_ row: Int) -> Int {
        let mask = (UInt64(1) << (row & 63)) - 1
        switch row >> 6 {
        case 0: return (changed0 & ~deleted0 & mask).nonzeroBitCount
        case 1: return (changed0 & ~deleted0).nonzeroBitCount + (changed1 & ~deleted1 & mask).nonzeroBitCount
        case 2: return (changed0 & ~deleted0).nonzeroBitCount + (changed1 & ~deleted1).nonzeroBitCount + (changed2 & ~deleted2 & mask).nonzeroBitCount
        case 3: return (changed0 & ~deleted0).nonzeroBitCount + (changed1 & ~deleted1).nonzeroBitCount + (changed2 & ~deleted2).nonzeroBitCount + (changed3 & ~deleted3 & mask).nonzeroBitCount
        default: return (changed0 & ~deleted0).nonzeroBitCount + (changed1 & ~deleted1).nonzeroBitCount + (changed2 & ~deleted2).nonzeroBitCount + (changed3 & ~deleted3).nonzeroBitCount
        }
    }
    @inline(__always) private func hasObservationOverride(_ row: Int) -> Bool {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: return observed0 & bit != 0
        case 1: return observed1 & bit != 0
        case 2: return observed2 & bit != 0
        default: return observed3 & bit != 0
        }
    }
    private func markObservationOverride(_ row: Int, present: Bool) {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: observed0 = present ? observed0 | bit : observed0 & ~bit
        case 1: observed1 = present ? observed1 | bit : observed1 & ~bit
        case 2: observed2 = present ? observed2 | bit : observed2 & ~bit
        default: observed3 = present ? observed3 | bit : observed3 & ~bit
        }
    }
    var mappedRowCount: Int {
        if projection != nil { return (0..<256).reduce(0) { $0 + (isMapped($1) ? 1 : 0) } }
        guard let base, base.isMapped else { return 0 }
        let lower = max(0, -first), upper = min(256, base.count - first)
        guard upper > lower else { return 0 }
        return upper - lower - (changeRank(upper) - changeRank(lower)) - (deletionRank(upper) - deletionRank(lower))
    }
    private func isMapped(_ row: Int) -> Bool {
        guard values == nil, !hasChange(row) else { return false }
        if let projection { return projection.source.isMapped(row) }
        return base.map { $0.isMapped && first + row >= 0 && first + row < $0.count } ?? false
    }
    var storageBytes: Int {
        let inherited = projection?.source.storageBytes ?? 0
        let records = ((values?.count ?? 0) + changes.count) * MemoryLayout<TreeEntry>.stride
        let observed = (observations?.count ?? 0) * MemoryLayout<RecordObservation>.stride
        return inherited + records + observed
    }
    fileprivate func set(_ entry: TreeEntry?, at row: Int) {
        if values != nil { values![row] = entry ?? Self.empty; return }
        guard let entry else {
            if hasChange(row), !hasDeletion(row) {
                changes.remove(at: changeRank(row))
                if changes.isEmpty { changes = [] }
            }
            markDeletion(row, present: true); markChange(row)
            markObservationOverride(row, present: false)
            if observed0 | observed1 | observed2 | observed3 == 0 { observations = nil }
            return
        }
        let replacesRealValue = hasChange(row) && !hasDeletion(row)
        markDeletion(row, present: false)
        let rank = changeRank(row)
        if replacesRealValue { changes[rank] = entry }
        else {
            // The sparse page becomes dense above 128 real overrides. Do not
            // let Array's geometric growth reserve beyond that useful limit.
            if changes.count == changes.capacity, changes.count < 128 {
                changes.reserveCapacity(min(128, max(1, changes.count * 2)))
            }
            changes.insert(entry, at: rank)
        }
        markChange(row)
        // Bound the sparse overlay. Dense changes fall back to one ordinary
        // record page, never a whole-base materialization or overlay chain.
        if changes.count > 128 {
            values = (0..<256).map { self[$0] }
            base = nil; projection = nil; observations = nil; changes = []
            changed0 = 0; changed1 = 0; changed2 = 0; changed3 = 0
            deleted0 = 0; deleted1 = 0; deleted2 = 0; deleted3 = 0
            observed0 = 0; observed1 = 0; observed2 = 0; observed3 = 0
        }
    }
    fileprivate func setObservation(_ observation: EntryObservation?, at row: Int) {
        if values != nil { values![row].observation = observation; return }
        if hasDeletion(row) {
            // Direct record-store callers may explicitly observe an empty slot.
            // Preserve that old API result rather than revive inherited metadata.
            guard let observation else { return }
            var entry = Self.empty; entry.observation = observation
            set(entry, at: row)
            return
        }
        if hasChange(row) { changes[changeRank(row)].observation = observation; return }
        let inherited: EntryObservation?
        if let projection { inherited = projection.devices.entry(projection.source[row]).observation }
        else if let base, first + row >= 0, first + row < base.count { inherited = base.entry(at: first + row).observation }
        else { inherited = nil }
        if observation == inherited {
            markObservationOverride(row, present: false)
            if observed0 | observed1 | observed2 | observed3 == 0 { observations = nil }
            return
        }
        if observations == nil { observations = [RecordObservation](repeating: RecordObservation(), count: 256) }
        observations![row] = RecordObservation(observation)
        markObservationOverride(row, present: true)
    }
    @inline(__always) subscript(_ row: Int) -> TreeEntry {
        if let values { return values[row] }
        if hasChange(row) { return hasDeletion(row) ? Self.empty : changes[changeRank(row)] }
        if let projection {
            let entry = projection.devices.entry(projection.source[row])
            return hasObservationOverride(row) ? observations![row].applying(to: entry) : entry
        }
        guard let base, first + row >= 0, first + row < base.count else { return Self.empty }
        let entry = base.entry(at: first + row)
        return hasObservationOverride(row) ? observations![row].applying(to: entry) : entry
    }
    /// Sorting/display do not need kind or birth/link observations. The presence
    /// bitmap bypasses rank calculation for every unchanged mapped row.
    @inline(__always) func metadata(at row: Int) -> EntryMetadata {
        if let values { return values[row].metadata }
        if hasChange(row) { return hasDeletion(row) ? Self.empty.metadata : changes[changeRank(row)].metadata }
        if let projection { return projection.devices.metadata(projection.source.metadata(at: row)) }
        guard let base, first + row >= 0, first + row < base.count else { return Self.empty.metadata }
        return base.metadata(at: first + row)
    }
    func sortKey<Key: RecordSortKey>(at row: Int, as type: Key.Type) -> Key {
        if let values { return Key(metadata: values[row].metadata) }
        if hasChange(row) { return Key(metadata: hasDeletion(row) ? Self.empty.metadata : changes[changeRank(row)].metadata) }
        // Device-number projection changes neither size nor modification time.
        if let projection { return projection.source.sortKey(at: row, as: type) }
        guard let base, first + row >= 0, first + row < base.count else { return Key(metadata: Self.empty.metadata) }
        return base.sortKey(at: first + row, as: type)
    }
    func withSortKeys<Key: RecordSortKey, T>(_ type: Key.Type,
        _ body: (_ at: (Int) -> Key) throws -> T) rethrows -> T {
        if let values { return try body { Key(metadata: values[$0].metadata) } }
        if let projection {
            return try projection.source.withSortKeys(type) { at in
                try withoutActuallyEscaping(at) { read in
                    try body { row in
                        if self.hasChange(row) {
                            return Key(metadata: self.hasDeletion(row) ? Self.empty.metadata : self.changes[self.changeRank(row)].metadata)
                        }
                        return read(row)
                    }
                }
            }
        }
        let base = base!
        return try base.withSortKeys(type) { at in
            try withoutActuallyEscaping(at) { read in
                try body { row in
                    if self.hasChange(row) {
                        return Key(metadata: self.hasDeletion(row) ? Self.empty.metadata : self.changes[self.changeRank(row)].metadata)
                    }
                    guard self.first + row >= 0, self.first + row < base.count else { return Key(metadata: Self.empty.metadata) }
                    return read(self.first + row)
                }
            }
        }
    }
    /// Borrow the mapping once per run of rows. The accessor is used only inside
    /// the synchronous body and cannot be retained by any production caller.
    func withMetadata<T>(_ body: (_ at: (Int) -> EntryMetadata) throws -> T) rethrows -> T {
        if let values { return try body { values[$0].metadata } }
        if let projection {
            return try body { row in
                if self.hasChange(row) { return self.hasDeletion(row) ? Self.empty.metadata : self.changes[self.changeRank(row)].metadata }
                return projection.devices.metadata(projection.source.metadata(at: row))
            }
        }
        let base = base!
        return try base.withMetadata { at in
            // Neither accessor escapes the synchronous caller; preserve the
            // mapping borrow while composing page overrides with the base.
            try withoutActuallyEscaping(at) { read in
                try body { row in
                    if self.hasChange(row) { return self.hasDeletion(row) ? Self.empty.metadata : self.changes[self.changeRank(row)].metadata }
                    guard self.first + row >= 0, self.first + row < base.count else { return Self.empty.metadata }
                    return read(self.first + row)
                }
            }
        }
    }
}

struct EntryRecordStore {
    private var pages: [UInt32: EntryRecordPage] = [:]
    init() {}
    init(base: MappedEntryRecords) {
        guard base.count > 0 else { return }
        for number in UInt32(0)...UInt32(base.count >> 8) {
            pages[number] = EntryRecordPage(base: base, page: number)
        }
    }
    var storageBytes: Int { pages.values.reduce(0) { $0 + $1.storageBytes } }
    var mappedRowCount: Int { pages.values.reduce(0) { $0 + $1.mappedRowCount } }
    mutating func remapDevices(_ devices: DeviceNumberTranslation) {
        guard devices.changesNumbers else { return }
        pages = pages.mapValues { EntryRecordPage(projecting: $0, devices: devices) }
    }
    func page(_ number: UInt32) -> EntryRecordPage? { pages[number] }
    func entry(_ id: UInt32) -> TreeEntry? { pages[id >> 8]?[Int(id & 255)] }
    mutating func set(_ entry: TreeEntry?, at id: UInt32) {
        let page = id >> 8
        if pages[page] == nil {
            guard entry != nil else { return }
            pages[page] = EntryRecordPage()
        } else if !isKnownUniquelyReferenced(&pages[page]!) {
            pages[page] = pages[page]!.copy()
        }
        pages[page]!.set(entry, at: Int(id & 255))
    }
    mutating func removePage(_ number: UInt32) { pages[number] = nil }
    /// Base rows are inserted densely (node = row + 1), before any delta replay.
    /// Reject duplicate/reordered local coordinates at the tree boundary.
    mutating func installBase(_ base: MappedEntryRecords, at id: UInt32) {
        let number = id >> 8
        if pages[number] == nil { pages[number] = EntryRecordPage(base: base, page: number) }
    }
    mutating func setObservation(_ observation: EntryObservation?, at id: UInt32) {
        let number = id >> 8
        precondition(pages[number] != nil)
        if !isKnownUniquelyReferenced(&pages[number]!) { pages[number] = pages[number]!.copy() }
        pages[number]!.setObservation(observation, at: Int(id & 255))
    }
}

/// Explicit rows use four-byte addresses; a contiguous base range computes them
/// arithmetically and pins only its intersecting record pages. This view must
/// never retain an EntryTable or its complete page directory: an unchanged
/// search page would otherwise keep unrelated historical generations alive.
final class PageEntries: RandomAccessCollection {
    typealias Index = Int
    typealias Element = TreeEntry
    private let owned: [TreeEntry]?
    let lineage: UUID?
    let pageNumbers: [UInt32]
    let recordPages: [EntryRecordPage]
    private let addresses: [UInt32] // high bits: page-reference slot; low 8: row
    private let contiguous: (first: UInt32, count: Int)?
    var startIndex: Int { 0 }
    var endIndex: Int { owned?.count ?? contiguous?.count ?? addresses.count }
    var ownedRecordCount: Int { owned?.count ?? 0 }
    var storedAddressCount: Int { addresses.count }
    /// Construction work only; reused objects do not perform these lookups again.
    private(set) var pathLookupRows = 0
    init(_ entries: [TreeEntry]) {
        owned = entries; lineage = nil; pageNumbers = []; recordPages = []; addresses = []; contiguous = nil
    }
    /// The recovery caller must construct this from its validated base before
    /// replay can delete/reuse local slots: localNode == baseRow + 1. The closure
    /// is nonescaping; retaining the complete EntryTable here is forbidden.
    init(contiguousBaseRows rows: Range<Int>, lineage: UUID,
         recordPage: (UInt32) -> EntryRecordPage?) throws {
        guard rows.lowerBound >= 0, rows.upperBound < Int(UInt32.max) else { throw invalidIndex("base record page range") }
        let first = UInt32(rows.lowerBound + 1)
        var numbers: [UInt32] = [], pages: [EntryRecordPage] = []
        if !rows.isEmpty {
            let lower = first >> 8, upper = UInt32(rows.upperBound) >> 8
            for number in lower...upper {
                guard let page = recordPage(number) else { throw invalidIndex("missing contiguous base record page") }
                numbers.append(number); pages.append(page)
            }
        }
        owned = nil; self.lineage = lineage; pageNumbers = numbers; recordPages = pages
        addresses = []; contiguous = (first, rows.count)
    }
    init(nodes: [UInt32], table: EntryTable, pathLookupRows: Int = 0) throws {
        self.pathLookupRows = pathLookupRows
        var numbers: [UInt32] = [], pages: [EntryRecordPage] = [], rows: [UInt32] = []
        var slots: [UInt32: UInt32] = [:]
        rows.reserveCapacity(nodes.count)
        for id in nodes {
            guard table.containsNode(UInt64(id)) else { throw invalidIndex("missing shared record coordinate") }
            let number = id >> 8, slot: UInt32
            if let existing = slots[number] { slot = existing }
            else {
                guard let page = table.recordPage(number), pages.count < 1 << 24 else { throw invalidIndex("shared record page capacity") }
                slot = UInt32(pages.count); slots[number] = slot
                numbers.append(number); pages.append(page)
            }
            rows.append(slot << 8 | id & 255)
        }
        owned = nil; lineage = table.lineage; pageNumbers = numbers; recordPages = pages; addresses = rows; contiguous = nil
    }
    convenience init(paths: PagePaths, table: EntryTable) throws {
        var lookup = table.makePathLookup()
        var priorParent: PagePaths.ParentLookupKey?, parent: UInt32 = 0
        let nodes = try paths.indices.map { row -> UInt32 in
            let key = paths.parentLookupKey(at: row)
            if key != priorParent {
                let prefix = paths.parent(at: row)
                if recoveryPathEqual(prefix, table.root) || table.root == "/" && prefix.isEmpty { parent = 0 }
                else {
                    guard let id = lookup.localNode(at: prefix), let local = UInt32(exactly: id) else {
                        throw invalidIndex("missing shared record parent")
                    }
                    parent = local
                }
                priorParent = key
            }
            let name = paths.name(at: row)
            guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(47),
                  let local = table.childNode(name: name, parent: parent) else {
                throw invalidIndex("missing shared record path")
            }
            return local
        }
        try self.init(nodes: nodes, table: table, pathLookupRows: paths.count)
    }
    private init(rebinding prior: PageEntries, pages: [EntryRecordPage]) {
        owned = nil; lineage = prior.lineage; pageNumbers = prior.pageNumbers
        recordPages = pages; addresses = prior.addresses; contiguous = prior.contiguous
    }
    @inline(__always) private func recordAddress(at row: Int) -> UInt32 {
        precondition(row >= 0 && row < count)
        if let contiguous {
            let node = contiguous.first + UInt32(row)
            return ((node >> 8) - (contiguous.first >> 8)) << 8 | node & 255
        }
        return addresses[row]
    }
    @inline(__always) subscript(_ row: Int) -> TreeEntry {
        if let owned { return owned[row] }
        let address = recordAddress(at: row)
        return recordPages[Int(address >> 8)][Int(address & 255)]
    }
    func localNode(at row: Int) -> UInt32? {
        guard owned == nil else { return nil }
        let address = recordAddress(at: row)
        return pageNumbers[Int(address >> 8)] << 8 | address & 255
    }
    @inline(__always) func metadata(at row: Int) -> EntryMetadata {
        if let owned { return owned[row].metadata }
        let address = recordAddress(at: row)
        return recordPages[Int(address >> 8)].metadata(at: Int(address & 255))
    }
    /// Result addresses are page-local in their low 32 bits. Preserve arbitrary
    /// row order, grouping only adjacent references to the same record page.
    func forEachMetadata(_ resultAddresses: ArraySlice<UInt64>,
                         _ body: (UInt64, EntryMetadata) throws -> Void) rethrows {
        if let owned {
            for address in resultAddresses { try body(address, owned[Int(address & 0xffffffff)].metadata) }
            return
        }
        var start = resultAddresses.startIndex
        while start < resultAddresses.endIndex {
            let slot = recordAddress(at: Int(resultAddresses[start] & 0xffffffff)) >> 8
            var end = start + 1
            while end < resultAddresses.endIndex,
                  recordAddress(at: Int(resultAddresses[end] & 0xffffffff)) >> 8 == slot { end += 1 }
            try recordPages[Int(slot)].withMetadata { at in
                for index in start..<end {
                    let address = resultAddresses[index]
                    try body(address, at(Int(recordAddress(at: Int(address & 0xffffffff)) & 255)))
                }
            }
            start = end
        }
    }
    func sortKey<Key: RecordSortKey>(at row: Int, as type: Key.Type) -> Key {
        if let owned { return Key(metadata: owned[row].metadata) }
        let address = recordAddress(at: row)
        return recordPages[Int(address >> 8)].sortKey(at: Int(address & 255), as: type)
    }
    func forEachSortKey<Key: RecordSortKey>(_ resultAddresses: ArraySlice<UInt64>, as type: Key.Type,
        _ body: (UInt64, Key) throws -> Void) rethrows {
        if let owned {
            for address in resultAddresses { try body(address, Key(metadata: owned[Int(address & 0xffffffff)].metadata)) }
            return
        }
        var start = resultAddresses.startIndex
        while start < resultAddresses.endIndex {
            let slot = recordAddress(at: Int(resultAddresses[start] & 0xffffffff)) >> 8
            var end = start + 1
            while end < resultAddresses.endIndex,
                  recordAddress(at: Int(resultAddresses[end] & 0xffffffff)) >> 8 == slot { end += 1 }
            try recordPages[Int(slot)].withSortKeys(type) { at in
                for index in start..<end {
                    let address = resultAddresses[index]
                    try body(address, at(Int(recordAddress(at: Int(address & 0xffffffff)) & 255)))
                }
            }
            start = end
        }
    }
    func rebinding(to table: EntryTable, paths: PagePaths) throws -> PageEntries {
        guard lineage == table.lineage else { return try PageEntries(paths: paths, table: table) }
        var pages: [EntryRecordPage] = []; pages.reserveCapacity(recordPages.count)
        var changed = false
        for (slot, number) in pageNumbers.enumerated() {
            guard let page = table.recordPage(number) else { throw invalidIndex("missing rebound record page") }
            changed = changed || page !== recordPages[slot]; pages.append(page)
        }
        return changed ? PageEntries(rebinding: self, pages: pages) : self
    }
}
