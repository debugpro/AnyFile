import Foundation

/// Transient edges only. No full paths, observations or per-entry String objects.
/// SQLite's BLOB key order is not parent-first and durable IDs may be sparse.
struct RecoveryIdentityEdges {
    struct Edge {
        let id: UInt64
        let parent: UInt64
        let offset: UInt32
        let length: UInt32
    }
    private var edges: [Edge] = []
    private var names: [UInt8] = []
    var count: Int { edges.count }
    mutating func append(id: UInt64, parent: UInt64, name: String, state: RecoveryState) throws {
        guard id > 0, id < state.nextID, parent < state.nextID, parent != id,
              IdentityNode.validName(name), names.count + name.utf8.count < Int(UInt32.max) else {
            throw invalidIndex("invalid recovery identity edge")
        }
        edges.append(Edge(id: id, parent: parent, offset: UInt32(names.count), length: UInt32(name.utf8.count)))
        names.append(contentsOf: name.utf8)
    }
    /// Resolve against the already validated tree. Exact edges, unique local
    /// coordinates and equal counts prove path uniqueness without a path Set.
    func bindings(in table: EntryTable) throws -> (local: PagedIdentityMap, stable: PagedIdentityMap) {
        guard count == table.count else { throw invalidIndex("identity edge count mismatch") }
        var byID = PagedIdentityMap()
        for (row, edge) in edges.enumerated() {
            guard byID[edge.id] == nil else { throw invalidIndex("duplicate recovery identity") }
            byID[edge.id] = UInt64(row + 1)
        }
        var locals = PagedIdentityMap(), stable = PagedIdentityMap()
        var visits = [UInt8](repeating: 0, count: count)
        var lengths = [UInt32](repeating: 0, count: count)
        var chain: [Int] = []; chain.reserveCapacity(32)
        for row in edges.indices where visits[row] != 2 {
            chain.removeAll(keepingCapacity: true)
            var cursor = row
            while visits[cursor] != 2 {
                guard visits[cursor] == 0 else { throw invalidIndex("identity parent cycle") }
                visits[cursor] = 1; chain.append(cursor)
                let edge = edges[cursor]
                if edge.parent == 0 { break }
                guard let parent = byID[edge.parent] else { throw invalidIndex("identity parent orphan") }
                cursor = Int(parent - 1)
            }
            for index in chain.reversed() {
                let edge = edges[index]
                let parent = edge.parent == 0 ? 0 : stable[edge.parent]!
                let parentLength = edge.parent == 0 ? (table.root == "/" ? 0 : table.root.utf8.count)
                    : Int(lengths[Int(byID[edge.parent]! - 1)])
                let length = parentLength + 1 + Int(edge.length)
                guard length <= 4096 else { throw invalidIndex("overlong identity path") }
                let start = Int(edge.offset)
                let name = String(decoding: names[start..<start + Int(edge.length)], as: UTF8.self)
                let local = try table.identityNode(name: name, parent: parent)
                guard locals[local] == nil else { throw invalidIndex("duplicate identity binding") }
                locals[local] = edge.id; stable[edge.id] = local
                lengths[index] = UInt32(length); visits[index] = 2
            }
        }
        return (locals, stable)
    }
}
