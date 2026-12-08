@testable import FileIndex
import Foundation
import CryptoKit
import SearchCore

struct IdentityDeltaArrayReferenceHeader: Codable {
    let parent: SnapshotToken
    let token: SnapshotToken
    let session: UUID
    let priorNextID: UInt64
    let nextID: UInt64
}

/// Authoritative identity transactions. Replay never correlates observations or
/// allocates an ID. EMDEL001/002 remain migration formats and cannot enter this
/// reader. The immutable byte column can be mapped; repeated passes borrow the
/// same bytes instead of retaining another operation/path/record array.
enum IdentityDeltaArrayReference {
    static let magic = Data("EMDEL003".utf8)
    /// A proven lower bound only when subtree-move compression is impossible.
    /// This lets a dense writer avoid allocating an encoded delta that it would
    /// immediately discard in favor of a streamed base. Mixed delete/directory
    /// upsert batches retain the exact encoder's move decisions.
    static func uncompressedByteLowerBound(_ changes: some DeltaBatch) -> Int? {
        var removed = false, directory = false, bytes = 56
        for index in changes.indices {
            let entry = changes.entry(at: index)
            removed = removed || entry == nil
            directory = directory || entry?.metadata.isDirectory == true
            if removed && directory { return nil }
            let fixed = entry.map { 67 + ($0.observation == nil ? 0 : 22) } ?? 17
            let (size, overflow) = bytes.addingReportingOverflow(changes.relativePathByteCount(at: index))
            let (total, fixedOverflow) = size.addingReportingOverflow(fixed)
            bytes = overflow || fixedOverflow ? Int.max : total
        }
        return bytes
    }
    private enum Operation {
        case remove(path: String, expected: UInt64)
        case upsert(path: String, stable: UInt64, parent: UInt64, entry: TreeEntry)
        case move(source: String, destination: String, stable: UInt64, parent: UInt64)
        var path: String {
            switch self {
            case let .remove(path, _), let .upsert(path, _, _, _): return path
            case let .move(source, _, _, _): return source
            }
        }
    }
    private struct Move {
        let source: String
        let destination: String
        let stable: UInt64
        let parent: UInt64
    }

    static func encode(_ changes: some DeltaBatch, previous: PagedFileIndexSnapshot,
                       identities: EntryIdentities, token: SnapshotToken) throws -> EncodedDelta {
        guard let oldIDs = previous.identities, oldIDs.session == identities.session,
              oldIDs.nextID <= identities.nextID,
              oldIDs.token == nil || oldIDs.token == previous.manifest.token else {
            throw invalidIndex("identity delta encoder checkpoint mismatch")
        }
        let header = IdentityDeltaArrayReferenceHeader(parent: previous.manifest.token, token: token,
            session: identities.session, priorNextID: oldIDs.nextID, nextID: identities.nextID)
        let prefix = previous.manifest.root == "/" ? "/" : previous.manifest.root + "/"
        func relative(_ path: String) -> String {
            String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        }
        // Full keys share the dirty batch's existing path storage. Only emitted
        // operations need relative strings. Values borrow record ordinals; -1
        // denotes a deletion synthesized after a compressed directory move.
        var edits: [String: Int] = [:]
        func entry(for ordinal: Int) -> TreeEntry? { ordinal < 0 ? nil : changes.entry(at: ordinal) }
        for ordinal in changes.indices {
            guard changes.validPath(at: ordinal),
                  edits.updateValue(ordinal, forKey: changes.fullPath(at: ordinal, root: previous.manifest.root)) == nil else {
                throw invalidIndex("invalid or duplicate encoded identity delta path")
            }
        }
        var candidates: [(source: String, destination: String)] = []
        for index in changes.indices where changes.entry(at: index)?.metadata.isDirectory == true {
            let destination = changes.fullPath(at: index, root: previous.manifest.root)
            guard let id = identities.identity(at: destination), let source = previous.path(for: id),
                  !recoveryPathEqual(source, destination), let deletion = edits[source], entry(for: deletion) == nil,
                  previous.entry(atPath: destination) == nil, !inside(source, destination), !inside(destination, source) else { continue }
            let parent = parentPath(destination)
            guard recoveryPathEqual(parent, previous.manifest.root) || previous.entry(atPath: parent)?.metadata.isDirectory == true else { continue }
            candidates.append((source, destination))
        }
        var moves: [Move] = []
        for candidate in candidates.sorted(by: { $0.source.utf8.count < $1.source.utf8.count }) {
            let source = candidate.source, destination = candidate.destination
            let conflict = moves.contains { move in
                [source, destination].contains { a in
                    [move.source, move.destination].contains { b in inside(a, b) || inside(b, a) }
                }
            }
            guard !conflict else { continue }
            var complete = true, count = 0
            // A move is legal only when all previous source rows were explicitly
            // deleted. Two borrowed walks avoid a second million-row tuple array.
            forEachSubtree(previous, at: source) { path, _ in
                count += 1
                if let ordinal = edits[path], entry(for: ordinal) == nil {} else { complete = false }
            }
            guard complete, count > 0, let node = try identities.diskNode(at: destination, root: previous.manifest.root) else { continue }
            let destinationParent = parentPath(destination)
            let oldParentID = recoveryPathEqual(destinationParent, previous.manifest.root) ? 0 : oldIDs.identity(at: destinationParent)?.value
            guard oldParentID == node.parent else { continue }
            moves.append(Move(source: source, destination: destination, stable: node.id, parent: node.parent))
            forEachSubtree(previous, at: source) { path, old in
                edits.removeValue(forKey: path)
                let suffix = String(decoding: path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
                let target = destination + suffix
                if let ordinal = edits[target] {
                    // TreeEntry == intentionally ignores observations. V3 cannot:
                    // hard links or changed birth/generation can change identity
                    // even when the displayed metadata is byte-for-byte equal.
                    if observedEqual(entry(for: ordinal), old),
                       identities.identity(at: target) == oldIDs.identity(at: path) {
                        edits.removeValue(forKey: target)
                    }
                } else {
                    edits[target] = -1
                }
            }
        }
        func oldPath(_ final: String) -> String {
            for move in moves {
                let destination = move.destination
                if inside(final, destination) {
                    return move.source + String(decoding: final.utf8.dropFirst(destination.utf8.count), as: UTF8.self)
                }
            }
            return final
        }
        var payload = BinaryWriter()
        payload.bytes(try JSONEncoder().encode(header))
        payload.integer(UInt64(moves.count + edits.count))
        for move in moves {
            append(.move(source: relative(move.source), destination: relative(move.destination), stable: move.stable, parent: move.parent), to: &payload)
        }
        // Sort only the remaining path keys, leaving records in their batch.
        for path in edits.keys.sorted(by: recoveryPathPrecedes) {
            let relativePath = relative(path)
            if let entry = entry(for: edits[path]!) {
                guard let node = try identities.diskNode(at: path, root: previous.manifest.root),
                      node.observation == entry.observation else { throw invalidIndex("unbound encoded identity upsert") }
                append(.upsert(path: relativePath, stable: node.id, parent: node.parent, entry: entry), to: &payload)
            } else {
                guard let stable = oldIDs.identity(at: oldPath(path))?.value else { throw invalidIndex("unbound encoded identity deletion") }
                append(.remove(path: relativePath, expected: stable), to: &payload)
            }
        }
        return EncodedDelta(data: magic + Data(SHA256.hash(data: payload.data)) + payload.data,
                            operations: moves.count + edits.count, moves: moves.count)
    }

    static func apply(_ data: Data, reference: DeltaReference, to tree: inout IncrementalTree,
                      identities: inout EntryIdentities) throws {
        try apply(ImmutableColumn(Array(data)), reference: reference, to: &tree, identities: &identities)
    }
    static func apply(_ data: ImmutableColumn<UInt8>, reference: DeltaReference, to tree: inout IncrementalTree,
                      identities: inout EntryIdentities) throws {
        guard data.count >= 40, data.count == reference.bytes, data.prefix(8).elementsEqual(magic),
              reference.changeCount >= 0, reference.entryCount >= 0 else { throw invalidIndex("invalid identity delta size/header") }
        let payload = data.slice(40..<data.count)
        var hash = SHA256(); payload.withUnsafeBytes { hash.update(bufferPointer: $0) }
        guard hash.finalize().elementsEqual(data[8..<40]) else { throw invalidIndex("identity delta checksum mismatch") }
        var input = BinaryReader(payload)
        let header = try JSONDecoder().decode(IdentityDeltaArrayReferenceHeader.self, from: input.bytes())
        guard header.parent == reference.parent, header.token == reference.token,
              header.token != header.parent else { throw invalidIndex("identity delta token mismatch") }
        try identities.validateReplay(parent: header.parent, session: header.session,
            priorNextID: header.priorNextID, nextID: header.nextID, entries: tree.entries)
        let count = try input.integer(UInt64.self)
        guard count == UInt64(reference.changeCount), count <= UInt64(input.remaining / 18) else {
            throw invalidIndex("invalid identity delta operation count")
        }
        let operations = payload.slice(input.position..<payload.count)
        func visit(_ body: (Operation) throws -> Void) throws {
            var cursor = BinaryReader(operations)
            for _ in 0..<count { try body(read(from: &cursor)) }
            guard cursor.remaining == 0 else { throw invalidIndex("identity delta trailing bytes") }
        }
        // Validate *all* wire records before any candidate mutation. This also
        // bounds every field before constructing TreeEntry's checked observation.
        var seen = Set<String>(), moveRoots: [String] = [], ordinary = false
        try visit { operation in
            guard seen.insert(operation.path).inserted else { throw invalidIndex("duplicate identity delta path") }
            switch operation {
            case let .move(source, destination, stable, parent):
                guard !ordinary, stable > 0, stable < header.priorNextID, parent < header.nextID,
                      !inside(source, destination), !inside(destination, source),
                      !moveRoots.contains(where: { inside(source, $0) || inside($0, source) || inside(destination, $0) || inside($0, destination) }) else {
                    throw invalidIndex("invalid identity subtree move")
                }
                moveRoots.append(source); moveRoots.append(destination)
            case let .remove(_, stable):
                ordinary = true
                guard stable > 0, stable < header.priorNextID else { throw invalidIndex("invalid expected deletion identity") }
            case let .upsert(_, stable, parent, _):
                ordinary = true
                guard stable > 0, stable < header.nextID, parent < header.nextID, stable != parent,
                      stable >= header.priorNextID || identities.replayContains(stable: stable) else {
                    throw invalidIndex("invalid or resurrected upsert identity")
                }
            }
        }
        // Release validation-only path strings before allocating edited pages.
        seen.removeAll(); moveRoots.removeAll()
        var candidate = tree, candidateIDs = identities
        let prefix = tree.root == "/" ? "/" : tree.root + "/"
        try visit { operation in
            switch operation {
            case let .move(source, destination, stable, parent):
                guard let local = candidate.entries.localNode(at: prefix + source),
                      candidateIDs.replayStable(at: local) == stable else { throw invalidIndex("identity move source mismatch") }
                try candidate.entries.moveSubtree(from: prefix + source, to: prefix + destination)
                guard try candidateIDs.replayParent(of: local, in: candidate.entries) == parent else {
                    throw invalidIndex("identity move destination parent mismatch")
                }
            case let .remove(path, expected):
                guard let local = candidate.entries.localNode(at: prefix + path) else { throw invalidIndex("identity deletion missing entry") }
                // Clear before freeing its local slot: a subsequent insertion may
                // immediately reuse it, including an old empty parent coordinate.
                try candidateIDs.replayUnbind(local: local, expectedStable: expected)
                guard candidate.entries.removeValue(forKey: prefix + path) != nil else { throw invalidIndex("identity deletion missing record") }
            case let .upsert(path, _, _, entry):
                if let local = candidate.entries.localNode(at: prefix + path) {
                    guard let stable = candidateIDs.replayStable(at: local) else { throw invalidIndex("unbound replaced entry") }
                    try candidateIDs.replayUnbind(local: local, expectedStable: stable)
                }
                candidate.entries[prefix + path] = entry
            }
        }
        // All old pairs have been cleared before any new pair is inserted. This
        // permits rename cycles without accepting duplicate final stable IDs.
        try visit { operation in
            if case let .upsert(path, stable, _, _) = operation {
                guard let local = candidate.entries.localNode(at: prefix + path) else { throw invalidIndex("missing identity upsert coordinate") }
                try candidateIDs.replayBind(local: local, stable: stable)
            }
        }
        var validatedParents = Set<UInt32>()
        try visit { operation in
            switch operation {
            case let .upsert(path, stable, parent, entry):
                guard let local = candidate.entries.localNode(at: prefix + path),
                      candidateIDs.replayStable(at: local) == stable,
                      try candidateIDs.replayParent(of: local, in: candidate.entries) == parent else {
                    throw invalidIndex("identity delta final parent mismatch")
                }
                try candidate.entries.validateParents(of: prefix + path, validated: &validatedParents)
                if !entry.metadata.isDirectory, !candidate.entries.directChildNodes(of: prefix + path).isEmpty {
                    throw invalidIndex("identity delta non-directory retains children")
                }
            case let .move(_, path, stable, parent):
                guard let local = candidate.entries.localNode(at: prefix + path),
                      candidateIDs.replayStable(at: local) == stable,
                      try candidateIDs.replayParent(of: local, in: candidate.entries) == parent else {
                    throw invalidIndex("identity delta final parent mismatch")
                }
                try candidate.entries.validateParents(of: prefix + path, validated: &validatedParents)
            case let .remove(path, _):
                guard candidate.entries.directChildNodes(of: prefix + path).isEmpty else {
                    throw invalidIndex("identity delta deletion retains children")
                }
            }
        }
        // The starting hierarchy was validated. Inserted/moved paths have checked
        // ancestors; replacing/deleting a parent cannot leave a present child.
        // If a chain of deleted placeholders hides a present grandchild, its
        // lowest deleted parent is also an explicit removal and fails above.
        // This proves the resulting hierarchy without an O(N) walk per tail.
        guard candidate.entries.count == reference.entryCount else { throw invalidIndex("identity delta final entry count mismatch") }
        try candidateIDs.finishReplay(entries: candidate.entries, token: header.token, nextID: header.nextID)
        tree = candidate; identities = candidateIDs
    }

    /// Called after authoritative replay succeeded. Ordinary tails update only
    /// affected query pages. A subtree move uses bounded canonical traversal
    /// instead of expanding an arbitrarily large move into path-change arrays.
    static func queryChangesAfterValidation(_ data: ImmutableColumn<UInt8>) throws -> [DeltaChange]? {
        guard data.count >= 40, data.prefix(8).elementsEqual(magic) else { throw invalidIndex("identity query delta header") }
        var input = BinaryReader(data.slice(40..<data.count))
        _ = try input.bytes()
        let count = try input.integer(UInt64.self)
        guard count <= UInt64(input.remaining / 18) else { throw invalidIndex("identity query delta count") }
        var changes: [DeltaChange] = []; changes.reserveCapacity(Int(count))
        for _ in 0..<count {
            switch try read(from: &input) {
            case let .remove(path, _): changes.append(DeltaChange(relativePath: path, entry: nil))
            case let .upsert(path, _, _, entry): changes.append(DeltaChange(relativePath: path, entry: entry))
            case .move: return nil
            }
        }
        guard input.remaining == 0 else { throw invalidIndex("identity query delta trailing bytes") }
        return changes
    }
    /// Authoritative apply must have succeeded first. Returning false from the
    /// visitor stops this optional query optimization, never identity validation.
    static func visitQueryPathsAfterValidation(_ data: ImmutableColumn<UInt8>,
        _ visit: (String, Bool) -> Bool) throws -> Bool {
        guard data.count >= 40, data.prefix(8).elementsEqual(magic) else { throw invalidIndex("identity query paths header") }
        var input = BinaryReader(data.slice(40..<data.count))
        _ = try input.bytes()
        let count = try input.integer(UInt64.self)
        guard count <= UInt64(input.remaining / 18) else { throw invalidIndex("identity query paths count") }
        for _ in 0..<count {
            switch try read(from: &input) {
            case let .remove(path, _), let .upsert(path, _, _, _):
                if !visit(path, false) { return false }
            case let .move(source, destination, _, _):
                if !visit(source, true) || !visit(destination, true) { return false }
            }
        }
        guard input.remaining == 0 else { throw invalidIndex("identity query paths trailing bytes") }
        return true
    }
    private static func parentPath(_ path: String) -> String {
        let bytes = path.utf8, slash = bytes.lastIndex(of: 47)!
        return slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self)
    }
    private static func forEachSubtree(_ snapshot: PagedFileIndexSnapshot, at path: String,
                                       _ body: (String, TreeEntry) -> Void) {
        if let entry = snapshot.entry(atPath: path) { body(path, entry) }
        let prefix = path + "/", upper = path + "0"
        for page in snapshot.pages {
            guard let first = page.paths.first, let last = page.paths.last,
                  !recoveryPathPrecedes(last, prefix), recoveryPathPrecedes(first, upper) else { continue }
            for row in page.paths.indices {
                let current = page.paths[row]
                if current.utf8.starts(with: prefix.utf8) { body(current, page.entries[row]) }
            }
        }
    }
    private static func append(_ operation: Operation, to output: inout BinaryWriter) {
        output.bytes(Data(operation.path.utf8))
        switch operation {
        case let .remove(_, expected):
            output.integer(UInt8(0)); output.integer(expected)
        case let .upsert(_, stable, parent, entry):
            output.integer(UInt8(1)); output.integer(stable); output.integer(parent); output.integer(entry.kind)
            let m = entry.metadata
            output.integer(m.device); output.integer(m.inode); output.integer(m.size)
            output.integer(m.modificationSeconds); output.integer(m.modificationNanoseconds); output.integer(m.mode)
            output.integer(UInt8(entry.observation == nil ? 0 : 1))
            if let observation = entry.observation {
                output.integer(observation.object.birthSeconds); output.integer(observation.object.birthNanoseconds)
                output.integer(observation.object.generation); output.integer(observation.links)
            }
        case let .move(_, destination, stable, parent):
            output.integer(UInt8(2)); output.bytes(Data(destination.utf8)); output.integer(stable); output.integer(parent)
        }
    }
    private static func read(from input: inout BinaryReader) throws -> Operation {
        func path(_ input: inout BinaryReader) throws -> String {
            guard let path = String(data: try input.bytes(), encoding: .utf8), DeltaSegment.validPath(path) else {
                throw invalidIndex("invalid identity delta path")
            }
            return path
        }
        let relative = try path(&input)
        switch try input.integer(UInt8.self) {
        case 0: return .remove(path: relative, expected: try input.integer(UInt64.self))
        case 1:
            let stable = try input.integer(UInt64.self), parent = try input.integer(UInt64.self), kind = try input.integer(UInt8.self)
            let item = try EntryMetadata(device: input.integer(UInt64.self), inode: input.integer(UInt64.self), size: input.integer(UInt64.self),
                modificationSeconds: input.integer(Int64.self), modificationNanoseconds: input.integer(UInt32.self), mode: input.integer(UInt32.self))
            let mode = item.mode & 0o170000
            let expected: UInt8 = mode == 0o040000 ? 1 : mode == 0o120000 ? 2 : mode == 0o100000 ?
                (["png", "jpg", "jpeg", "heic"].contains((relative as NSString).pathExtension.lowercased()) ? 4 : 3) : 0
            let observed = try input.integer(UInt8.self)
            guard kind == expected, item.modificationNanoseconds < 1_000_000_000, observed <= 1 else {
                throw invalidIndex("invalid identity delta metadata")
            }
            var observation: EntryObservation?
            if observed == 1 {
                let birth = try input.integer(Int64.self), nanos = try input.integer(Int64.self)
                let generation = try input.integer(UInt32.self), links = try input.integer(UInt16.self)
                guard nanos >= 0, nanos < 1_000_000_000 else { throw invalidIndex("invalid identity delta birth time") }
                // Device/inode/type are encoded once in metadata. Construct the
                // observation only after validating all independent wire fields.
                observation = EntryObservation(object: ObjectObservation(device: item.device, inode: item.inode,
                    birthSeconds: birth, birthNanoseconds: nanos, generation: generation, type: mode), links: links)
            }
            return .upsert(path: relative, stable: stable, parent: parent,
                           entry: TreeEntry(kind: kind, metadata: item, observation: observation))
        case 2:
            let destination = try path(&input), stable = try input.integer(UInt64.self), parent = try input.integer(UInt64.self)
            return .move(source: relative, destination: destination, stable: stable, parent: parent)
        default: throw invalidIndex("invalid identity delta opcode")
        }
    }
}
