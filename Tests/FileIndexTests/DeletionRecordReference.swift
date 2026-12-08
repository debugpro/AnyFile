// Original pre-tombstone record implementation, retained as an independent compatibility oracle.
import Foundation
import SearchCore
@testable import FileIndex

/// A published record page is immutable. Only DeletionReferenceEntryRecordStore may mutate it,
/// after proving unique ownership; search views retain individual pages only.
final class DeletionReferenceEntryRecordPage {
    fileprivate static let empty = TreeEntry(kind: 0, metadata: EntryMetadata(device: 0, inode: 0, size: 0,
        modificationSeconds: 0, modificationNanoseconds: 0, mode: 0))
    private var values: [TreeEntry]?
    private var base: MappedEntryRecords?
    private var projection: (source: DeletionReferenceEntryRecordPage, devices: DeviceNumberTranslation)?
    private let first: Int
    private var observations: [RecordObservation]?
    // A missing override inherits the mapped observation. An explicit nil must
    // clear it without clearing the other 255 rows of this page.
    private var observed0: UInt64 = 0, observed1: UInt64 = 0, observed2: UInt64 = 0, observed3: UInt64 = 0
    // Overrides are sorted by row; the existing bitmap supplies their ranks.
    // This avoids a hash table per modified page and keeps half-full pages sparse.
    private var changes: [TreeEntry] = []
    private var changed0: UInt64 = 0, changed1: UInt64 = 0, changed2: UInt64 = 0, changed3: UInt64 = 0
    fileprivate init() { values = [TreeEntry](repeating: Self.empty, count: 256); first = 0 }
    fileprivate init(base: MappedEntryRecords, page: UInt32) { self.base = base; first = Int(page) * 256 - 1 }
    fileprivate init(projecting source: DeletionReferenceEntryRecordPage, devices: DeviceNumberTranslation) {
        projection = (source, devices); first = 0
    }
    private init(copying source: DeletionReferenceEntryRecordPage) {
        values = source.values; base = source.base; first = source.first
        projection = source.projection
        observations = source.observations; changes = source.changes
        observed0 = source.observed0; observed1 = source.observed1
        observed2 = source.observed2; observed3 = source.observed3
        changed0 = source.changed0; changed1 = source.changed1; changed2 = source.changed2; changed3 = source.changed3
    }
    fileprivate func copy() -> DeletionReferenceEntryRecordPage { DeletionReferenceEntryRecordPage(copying: self) }
    @inline(__always) private func hasChange(_ row: Int) -> Bool {
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: return changed0 & bit != 0
        case 1: return changed1 & bit != 0
        case 2: return changed2 & bit != 0
        default: return changed3 & bit != 0
        }
    }
    /// Number of overrides strictly before row, including the end sentinel 256.
    @inline(__always) private func changeRank(_ row: Int) -> Int {
        let mask = (UInt64(1) << (row & 63)) - 1
        switch row >> 6 {
        case 0: return (changed0 & mask).nonzeroBitCount
        case 1: return changed0.nonzeroBitCount + (changed1 & mask).nonzeroBitCount
        case 2: return changed0.nonzeroBitCount + changed1.nonzeroBitCount + (changed2 & mask).nonzeroBitCount
        case 3: return changed0.nonzeroBitCount + changed1.nonzeroBitCount + changed2.nonzeroBitCount + (changed3 & mask).nonzeroBitCount
        default: return changed0.nonzeroBitCount + changed1.nonzeroBitCount + changed2.nonzeroBitCount + changed3.nonzeroBitCount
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
        return upper - lower - (changeRank(upper) - changeRank(lower))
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
        let rank = changeRank(row)
        if hasChange(row) { changes[rank] = entry ?? Self.empty }
        else {
            // The sparse page becomes dense above 128 real overrides. Do not
            // let Array's geometric growth reserve beyond that useful limit.
            if changes.count == changes.capacity, changes.count < 128 {
                changes.reserveCapacity(min(128, max(1, changes.count * 2)))
            }
            changes.insert(entry ?? Self.empty, at: rank)
        }
        let bit = UInt64(1) << (row & 63)
        switch row >> 6 {
        case 0: changed0 |= bit
        case 1: changed1 |= bit
        case 2: changed2 |= bit
        default: changed3 |= bit
        }
        // Bound the sparse overlay. Dense changes fall back to one ordinary
        // record page, never a whole-base materialization or overlay chain.
        if changes.count > 128 {
            values = (0..<256).map { self[$0] }
            base = nil; projection = nil; observations = nil; changes = []
            changed0 = 0; changed1 = 0; changed2 = 0; changed3 = 0
            observed0 = 0; observed1 = 0; observed2 = 0; observed3 = 0
        }
    }
    fileprivate func setObservation(_ observation: EntryObservation?, at row: Int) {
        if values != nil { values![row].observation = observation; return }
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
        if hasChange(row) { return changes[changeRank(row)] }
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
        if hasChange(row) { return changes[changeRank(row)].metadata }
        if let projection { return projection.devices.metadata(projection.source.metadata(at: row)) }
        guard let base, first + row >= 0, first + row < base.count else { return Self.empty.metadata }
        return base.metadata(at: first + row)
    }
    func sortKey<Key: RecordSortKey>(at row: Int, as type: Key.Type) -> Key {
        if let values { return Key(metadata: values[row].metadata) }
        if hasChange(row) { return Key(metadata: changes[changeRank(row)].metadata) }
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
                        self.hasChange(row) ? Key(metadata: self.changes[self.changeRank(row)].metadata) : read(row)
                    }
                }
            }
        }
        let base = base!
        return try base.withSortKeys(type) { at in
            try withoutActuallyEscaping(at) { read in
                try body { row in
                    if self.hasChange(row) { return Key(metadata: self.changes[self.changeRank(row)].metadata) }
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
                if self.hasChange(row) { return self.changes[self.changeRank(row)].metadata }
                return projection.devices.metadata(projection.source.metadata(at: row))
            }
        }
        let base = base!
        return try base.withMetadata { at in
            // Neither accessor escapes the synchronous caller; preserve the
            // mapping borrow while composing page overrides with the base.
            try withoutActuallyEscaping(at) { read in
                try body { row in
                    if self.hasChange(row) { return self.changes[self.changeRank(row)].metadata }
                    guard self.first + row >= 0, self.first + row < base.count else { return Self.empty.metadata }
                    return read(self.first + row)
                }
            }
        }
    }
}

struct DeletionReferenceEntryRecordStore {
    private var pages: [UInt32: DeletionReferenceEntryRecordPage] = [:]
    init() {}
    init(base: MappedEntryRecords) {
        guard base.count > 0 else { return }
        for number in UInt32(0)...UInt32(base.count >> 8) {
            pages[number] = DeletionReferenceEntryRecordPage(base: base, page: number)
        }
    }
    var storageBytes: Int { pages.values.reduce(0) { $0 + $1.storageBytes } }
    var mappedRowCount: Int { pages.values.reduce(0) { $0 + $1.mappedRowCount } }
    mutating func remapDevices(_ devices: DeviceNumberTranslation) {
        guard devices.changesNumbers else { return }
        pages = pages.mapValues { DeletionReferenceEntryRecordPage(projecting: $0, devices: devices) }
    }
    func page(_ number: UInt32) -> DeletionReferenceEntryRecordPage? { pages[number] }
    func entry(_ id: UInt32) -> TreeEntry? { pages[id >> 8]?[Int(id & 255)] }
    mutating func set(_ entry: TreeEntry?, at id: UInt32) {
        let page = id >> 8
        if pages[page] == nil {
            guard entry != nil else { return }
            pages[page] = DeletionReferenceEntryRecordPage()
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
        if pages[number] == nil { pages[number] = DeletionReferenceEntryRecordPage(base: base, page: number) }
    }
    mutating func setObservation(_ observation: EntryObservation?, at id: UInt32) {
        let number = id >> 8
        precondition(pages[number] != nil)
        if !isKnownUniquelyReferenced(&pages[number]!) { pages[number] = pages[number]!.copy() }
        pages[number]!.setObservation(observation, at: Int(id & 255))
    }
}
