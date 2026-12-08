// Original0.2.57 reference scan implementation; independent array oracle.
import Foundation
@testable import FileIndex

struct ArrayReferencedScan {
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

struct ArrayReferencedScanBuilder {
    let reference: EntryTable
    private let rootNode: UInt32
    private var parents: [UInt32] = []
    private var references: [UInt32] = []
    private var changes: [ArrayReferencedScan.ChangedRow] = []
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

    func finish(summary: ScanSummary) -> ArrayReferencedScan {
        ArrayReferencedScan(summary: summary, reference: reference, parents: parents, references: references,
                       changes: changes, devices: devices)
    }
}
