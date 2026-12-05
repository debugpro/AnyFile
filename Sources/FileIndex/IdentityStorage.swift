import Foundation
import CryptoKit
import SearchCore

/// Disk-only identity tree. Zero denotes the search root, which is not a result entry.
struct IdentityNode: Equatable {
    let id: UInt64
    let parent: UInt64
    let name: String
    let observation: EntryObservation?

    static func key(_ id: UInt64) -> Data {
        var out = BinaryWriter(); out.integer(id); return out.data
    }
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0) && name.utf8.count <= 4096
    }
    private func checksum(_ body: UnsafeRawBufferPointer) -> SHA256.Digest {
        var hash = SHA256()
        // Explicit offsets preserve the disk encoding without relying on Swift struct layout.
        withUnsafeTemporaryAllocation(byteCount: 24, alignment: 8) { header in
            header.storeBytes(of: id.littleEndian, toByteOffset: 0, as: UInt64.self)
            header.storeBytes(of: parent.littleEndian, toByteOffset: 8, as: UInt64.self)
            header.storeBytes(of: UInt64(name.utf8.count).littleEndian, toByteOffset: 16, as: UInt64.self)
            hash.update(bufferPointer: UnsafeRawBufferPointer(header))
        }
        var utf8Name = name
        utf8Name.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        hash.update(bufferPointer: body)
        return hash.finalize()
    }
    func encoded() throws -> Data {
        guard id > 0, parent != id, Self.validName(name) else { throw invalidIndex("invalid identity node") }
        var out = BinaryWriter()
        out.integer(UInt8(1)); out.integer(UInt8(observation == nil ? 0 : 1))
        if let observation {
            let o = observation.object
            guard (0..<1_000_000_000).contains(o.birthNanoseconds) else { throw invalidIndex("invalid identity birth time") }
            out.integer(o.device); out.integer(o.inode); out.integer(o.birthSeconds); out.integer(o.birthNanoseconds)
            out.integer(o.generation); out.integer(o.type); out.integer(observation.links)
        }
        return out.data.withUnsafeBytes { Data(checksum($0)) } + out.data
    }
    static func decode(id: UInt64, parent: UInt64, name: String, payload: Data) throws -> IdentityNode {
        try payload.withUnsafeBytes { try decode(id: id, parent: parent, name: name, payload: $0) }
    }
    /// The caller owns this buffer for the entire call; no borrowed bytes escape decoding.
    static func decode(id: UInt64, parent: UInt64, name: String, payload: UnsafeRawBufferPointer) throws -> IdentityNode {
        guard payload.count == 34 || payload.count == 76, id > 0, parent != id, validName(name) else { throw invalidIndex("invalid identity node shape") }
        let body = UnsafeRawBufferPointer(rebasing: payload[32...])
        let key = IdentityNode(id: id, parent: parent, name: name, observation: nil)
        guard key.checksum(body).elementsEqual(payload.prefix(32)) else { throw invalidIndex("identity node checksum mismatch") }
        guard body[0] == 1 else { throw invalidIndex("unsupported identity node version") }
        let observation: EntryObservation?
        if body[1] == 0, body.count == 2 { observation = nil }
        else if body[1] == 1, body.count == 44 {
            // Shape is checked before any unaligned load; fields are explicit little-endian.
            let object = ObjectObservation(
                device: UInt64(littleEndian: body.loadUnaligned(fromByteOffset: 2, as: UInt64.self)),
                inode: UInt64(littleEndian: body.loadUnaligned(fromByteOffset: 10, as: UInt64.self)),
                birthSeconds: Int64(littleEndian: body.loadUnaligned(fromByteOffset: 18, as: Int64.self)),
                birthNanoseconds: Int64(littleEndian: body.loadUnaligned(fromByteOffset: 26, as: Int64.self)),
                generation: UInt32(littleEndian: body.loadUnaligned(fromByteOffset: 34, as: UInt32.self)),
                type: UInt32(littleEndian: body.loadUnaligned(fromByteOffset: 38, as: UInt32.self)))
            guard (0..<1_000_000_000).contains(object.birthNanoseconds) else { throw invalidIndex("invalid identity birth time") }
            observation = EntryObservation(object: object,
                links: UInt16(littleEndian: body.loadUnaligned(fromByteOffset: 42, as: UInt16.self)))
        } else { throw invalidIndex("invalid identity observation shape") }
        return IdentityNode(id: id, parent: parent, name: name, observation: observation)
    }
    /// Iterative resolution: handles arbitrary ID order and detects cycles without recursion.
    static func records(_ nodes: [IdentityNode], state: RecoveryState) throws -> [IdentityRecord] {
        var byID: [UInt64: Int] = [:]
        byID.reserveCapacity(nodes.count)
        for (row, node) in nodes.enumerated() {
            guard node.id > 0, node.id < state.nextID, node.parent < state.nextID, validName(node.name),
                  byID.updateValue(row, forKey: node.id) == nil else { throw invalidIndex("duplicate or invalid identity ID") }
        }
        // Index by actual row count, never by potentially sparse or corrupt durable IDs.
        var paths = [String?](repeating: nil, count: nodes.count)
        var visits = [UInt8](repeating: 0, count: nodes.count)
        var recordRows = [Int](repeating: -1, count: nodes.count)
        var chain: [Int] = []; chain.reserveCapacity(32)
        var unique = Set<String>(), records: [IdentityRecord] = []
        unique.reserveCapacity(nodes.count); records.reserveCapacity(nodes.count)
        for row in nodes.indices where visits[row] != 2 {
            chain.removeAll(keepingCapacity: true)
            var cursor = row
            while visits[cursor] != 2 {
                guard visits[cursor] == 0 else { throw invalidIndex("identity parent cycle") }
                visits[cursor] = 1; chain.append(cursor)
                let item = nodes[cursor]
                if item.parent == 0 { break }
                guard let parent = byID[item.parent] else { throw invalidIndex("identity parent orphan") }
                if let observation = nodes[parent].observation {
                    guard observation.object.type == 0o040000 else { throw invalidIndex("identity parent is not a directory") }
                }
                cursor = parent
            }
            for index in chain.reversed() {
                let item = nodes[index]
                let parent = item.parent == 0 ? state.binding.root : paths[byID[item.parent]!]!
                let path = (parent == "/" ? "" : parent) + "/" + item.name
                guard path.utf8.count <= 4096, unique.insert(path).inserted else { throw invalidIndex("duplicate or overlong identity path") }
                paths[index] = path; visits[index] = 2
                let parentRow = item.parent == 0 ? -1 : recordRows[byID[item.parent]!]
                recordRows[index] = records.count
                records.append(IdentityRecord(path: path, id: item.id, observation: item.observation,
                    binding: .init(parentRow: parentRow, name: item.name)))
            }
        }
        return records
    }
    static func migrate(_ records: [IdentityRecord], state: RecoveryState) throws -> [IdentityNode] {
        var ids: [String: UInt64] = [:]
        for record in records {
            guard ids.updateValue(record.id, forKey: record.path) == nil else { throw invalidIndex("duplicate legacy identity path") }
        }
        let nodes = try records.map { record -> IdentityNode in
            let path = record.path as NSString, parentPath = path.deletingLastPathComponent
            guard inside(record.path, state.binding.root), record.path != state.binding.root,
                  let parent = parentPath == state.binding.root ? 0 : ids[parentPath] else { throw invalidIndex("missing legacy identity parent") }
            return IdentityNode(id: record.id, parent: parent, name: path.lastPathComponent, observation: record.observation)
        }
        let restored = try Self.records(nodes, state: state)
        guard restored.count == records.count, restored.allSatisfy({ ids[$0.path] == $0.id }) else { throw invalidIndex("legacy identity path mismatch") }
        return nodes
    }
}
