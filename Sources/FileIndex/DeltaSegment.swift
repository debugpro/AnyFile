import Foundation
import CryptoKit
import SearchCore

struct DeltaHeader: Codable { let parent: SnapshotToken; let token: SnapshotToken }
struct DeltaChange { let relativePath: String; let entry: TreeEntry? }

/// Exact path upserts/tombstones. Descendant deletions are explicit, not prefix operations.
enum DeltaSegment {
    static let magic = Data("EMDEL001".utf8)
    static func changes(from old: IncrementalTree, to new: IncrementalTree) -> [DeltaChange] {
        let prefix = old.root == "/" ? "/" : old.root + "/"
        var result: [DeltaChange] = []
        for (path, entry) in new.entries where !observedEqual(old.entries[path], entry) {
            result.append(DeltaChange(relativePath: String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self), entry: entry))
        }
        for path in old.entries.keys where new.entries[path] == nil {
            result.append(DeltaChange(relativePath: String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self), entry: nil))
        }
        return result.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
    }
    static func changes(in tree: IncrementalTree, paths: Set<String>) -> [DeltaChange] {
        let prefix = tree.root == "/" ? "/" : tree.root + "/"
        return paths.map { DeltaChange(relativePath: String(decoding: $0.utf8.dropFirst(prefix.utf8.count), as: UTF8.self), entry: tree.entries[$0]) }
            .sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
    }
    static func reconciliationChanges(from old: IncrementalTree, to new: IncrementalTree,
                                      touching paths: Set<String>) -> [DeltaChange] {
        changes(in: new, paths: Set(paths.filter {
            // Event replay can undo a stale sweep removal with identical metadata
            // at a different recycled slot. Identity maps and record references
            // must follow that move even though the durable file did not change.
            !observedEqual(old.entries[$0], new.entries[$0]) ||
                old.entries.localNode(at: $0) != new.entries.localNode(at: $0)
        }))
    }
    static func encode(_ changes: some DeltaBatch, parent: SnapshotToken, token: SnapshotToken) throws -> Data {
        var payload = BinaryWriter()
        payload.bytes(try JSONEncoder().encode(DeltaHeader(parent: parent, token: token)))
        payload.integer(UInt64(changes.count))
        for change in changes { append(change, to: &payload) }
        var output = magic; output.append(contentsOf: SHA256.hash(data: payload.data)); output.append(payload.data)
        return output
    }
    static func append(_ change: DeltaChange, to payload: inout BinaryWriter) {
        payload.bytes(Data(change.relativePath.utf8))
        payload.integer(UInt8(change.entry == nil ? 0 : 1))
        if let entry = change.entry {
            payload.integer(entry.kind)
            let item = entry.metadata
            payload.integer(item.device); payload.integer(item.inode); payload.integer(item.size)
            payload.integer(item.modificationSeconds); payload.integer(item.modificationNanoseconds); payload.integer(item.mode)
        }
    }
    static func apply(_ data: Data, reference: DeltaReference, to tree: inout IncrementalTree) throws {
        guard data.count >= 40, data.count == reference.bytes, (data.prefix(8) == magic || data.prefix(8) == SubtreeDelta.magic) else { throw invalidIndex("invalid delta header or size") }
        let payload = data.subdata(in: 40..<data.count)
        guard Data(SHA256.hash(data: payload)) == data.subdata(in: 8..<40) else { throw invalidIndex("delta checksum mismatch") }
        var input = BinaryReader(payload)
        let header = try JSONDecoder().decode(DeltaHeader.self, from: input.bytes())
        guard header.parent == reference.parent, header.token == reference.token else { throw invalidIndex("delta identity mismatch") }
        let count = try input.integer(UInt64.self)
        guard count == UInt64(reference.changeCount), count <= UInt64(input.remaining / 10) else { throw invalidIndex("invalid delta count") }
        var seen = Set<String>(), moveRoots: [String] = []
        var ordinary = false
        for _ in 0..<count {
            guard let path = String(data: try input.bytes(), encoding: .utf8), validPath(path), seen.insert(path).inserted else {
                throw invalidIndex("invalid or duplicate delta path")
            }
            let fullPath = (tree.root == "/" ? "" : tree.root) + "/" + path
            switch try input.integer(UInt8.self) {
            case 0:
                ordinary = true
                guard tree.entries.removeValue(forKey: fullPath) != nil else { throw invalidIndex("delta deletes missing entry") }
            case 1:
                ordinary = true
                let kind = try input.integer(UInt8.self)
                let item = try EntryMetadata(device: input.integer(UInt64.self), inode: input.integer(UInt64.self),
                    size: input.integer(UInt64.self), modificationSeconds: input.integer(Int64.self),
                    modificationNanoseconds: input.integer(UInt32.self), mode: input.integer(UInt32.self))
                let mode = item.mode & 0o170000
                let expected: UInt8 = mode == 0o040000 ? 1 : mode == 0o120000 ? 2 : mode == 0o100000 ?
                    (["png", "jpg", "jpeg", "heic"].contains((path as NSString).pathExtension.lowercased()) ? 4 : 3) : 0
                guard kind == expected, item.modificationNanoseconds < 1_000_000_000 else { throw invalidIndex("invalid delta metadata") }
                tree.entries[fullPath] = TreeEntry(kind: kind, metadata: item)
            case 2:
                guard data.prefix(8) == SubtreeDelta.magic, !ordinary,
                      let destination = String(data: try input.bytes(), encoding: .utf8), validPath(destination),
                      !inside(path, destination), !inside(destination, path),
                      !moveRoots.contains(where: { inside(path, $0) || inside($0, path) || inside(destination, $0) || inside($0, destination) }) else {
                    throw invalidIndex("invalid or overlapping subtree move")
                }
                try tree.entries.moveSubtree(from: fullPath, to: (tree.root == "/" ? "" : tree.root) + "/" + destination)
                moveRoots.append(path); moveRoots.append(destination)
            default: throw invalidIndex("invalid delta operation")
            }
        }
        guard input.remaining == 0, tree.entries.count == reference.entryCount else { throw invalidIndex("delta entry count or trailing data mismatch") }
    }
    static func validPath(_ path: String) -> Bool {
        validPathBytes(path.utf8)
    }
    static func validPathBytes(_ bytes: some Collection<UInt8>) -> Bool {
        var length = 0, dots = 0
        for byte in bytes {
            if byte == 0 { return false }
            if byte == 47 {
                guard length > 0, length > 2 || dots != length else { return false }
                length = 0; dots = 0
            } else {
                length += 1
                if byte == 46 { dots += 1 }
            }
        }
        return length > 0 && (length > 2 || dots != length)
    }
}
