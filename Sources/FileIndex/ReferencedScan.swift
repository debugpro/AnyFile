import Foundation

struct ScanSummary {
    let root: String
    let startedAt: Date
    let completedAt: Date
    let coverage: ScanCoverage
    let count: Int
    let unreadablePaths: [String]?
}

/// A scan pins an immutable COW view, never the mutable writer. Unchanged rows
/// need only a parent row and a coordinate in that view (8 bytes per row).
/// Changed/new rows carry the actual observation; no search-key column is built.
struct ReferencedScan {
    struct ChangedRow {
        let row: Int
        let name: String
        let entry: TreeEntry
    }
    let summary: ScanSummary
    let reference: EntryTable
    let parents: [UInt32]
    let references: [UInt32]
    let changes: [ChangedRow]
    let devices: Set<UInt64>

    func forEachRow(_ body: (String, UInt32, TreeEntry) throws -> Void) throws {
        guard parents.count == summary.count, references.count == summary.count else {
            throw invalidIndex("reference scan shape")
        }
        var changed = 0
        for row in parents.indices {
            if changed < changes.count, changes[changed].row == row {
                let item = changes[changed]
                try body(item.name, parents[row], item.entry)
                changed += 1
            } else {
                let id = UInt64(references[row])
                guard let edge = reference.edge(atNode: id), let entry = reference.entry(atNode: id) else {
                    throw invalidIndex("missing reference scan row")
                }
                try body(edge.name, parents[row], entry)
            }
        }
        guard changed == changes.count else { throw invalidIndex("reference scan change order") }
    }
}

struct ReferencedScanBuilder {
    let reference: EntryTable
    private let rootNode: UInt32
    private var parents: [UInt32] = []
    private var references: [UInt32] = []
    private var changes: [ReferencedScan.ChangedRow] = []
    private var devices = Set<UInt64>()

    init(reference: EntryTable, rootNode: UInt32 = 0, capacityHint: Int? = nil) {
        self.reference = reference
        self.rootNode = rootNode
        let capacity = capacityHint ?? reference.count
        parents.reserveCapacity(capacity); references.reserveCapacity(capacity)
    }

    mutating func append(name: String, parent: UInt32, entry: TreeEntry) throws {
        guard parent == .max || Int(parent) < parents.count, IdentityNode.validName(name) else {
            throw invalidIndex("reference scan parent/name")
        }
        let parentNode = parent == .max ? rootNode : references[Int(parent)]
        let node = parentNode == .max ? nil : reference.childNode(name: name, parent: parentNode)
        // Canonical-equivalent names may have different raw bytes. Preserve what
        // the scan saw rather than silently borrowing the other representation.
        let unchanged = node.map {
            observedEqual(reference.entry(atNode: UInt64($0)), entry) &&
                reference.edge(atNode: UInt64($0))!.name.utf8.elementsEqual(name.utf8)
        } ?? false
        if !unchanged { changes.append(.init(row: parents.count, name: name, entry: entry)) }
        parents.append(parent); references.append(node ?? .max)
        devices.insert(entry.metadata.device)
    }

    func finish(summary: ScanSummary) -> ReferencedScan {
        ReferencedScan(summary: summary, reference: reference, parents: parents, references: references,
                       changes: changes, devices: devices)
    }
}

/// Initial builds still need complete search columns; background sweeps don't.
enum DirectoryScan {
    case full(ScannedIndex)
    case referenced(ReferencedScan)

    var summary: ScanSummary {
        switch self {
        case .full(let s): return ScanSummary(root: s.root, startedAt: s.startedAt, completedAt: s.completedAt,
            coverage: s.coverage, count: s.search.count, unreadablePaths: s.unreadablePaths)
        case .referenced(let s): return s.summary
        }
    }
    func containsDevice(otherThan device: UInt64) -> Bool {
        switch self {
        case .full(let s): return s.metadata.contains { $0.device != device }
        case .referenced(let s): return s.devices.contains { $0 != device }
        }
    }
    func forEachRow(_ body: (String, UInt32, TreeEntry) throws -> Void) throws {
        switch self {
        case .full(let s):
            guard s.parents.count == s.search.count, s.metadata.count == s.search.count,
                  s.observations == nil || s.observations!.count == s.search.count else {
                throw invalidIndex("reconciliation scan shape")
            }
            for row in 0..<s.search.count {
                try body(s.search.name(at: row), s.parents[row], TreeEntry(kind: s.search.kind(at: row),
                    metadata: s.metadata[row], observation: s.observations?[row]))
            }
        case .referenced(let s): try s.forEachRow(body)
        }
    }
}
