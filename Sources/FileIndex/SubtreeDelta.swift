import Foundation
import CryptoKit
import SearchCore

struct SubtreeMove { let source: String; let destination: String }
struct EncodedDelta { let data: Data; let operations: Int; let moves: Int }

/// EMDEL002 adds explicit, checked directory moves before ordinary path changes.
/// This remains independently replayable from the base; it never reads today's identity table.
enum SubtreeDelta {
    static let magic = Data("EMDEL002".utf8)
    static func encode(_ changes: some DeltaBatch, previous: PagedFileIndexSnapshot,
                       identities: EntryIdentities?, token: SnapshotToken) throws -> EncodedDelta {
        let root = previous.manifest.root, prefix = root == "/" ? "/" : root + "/"
        func relative(_ path: String) -> String { String(path.dropFirst(prefix.count)) }
        var edits = Dictionary(uniqueKeysWithValues: changes.map { ($0.relativePath, $0) })
        var candidates: [(String, String)] = []
        if let identities {
            for change in changes where change.entry?.metadata.isDirectory == true {
                let destination = prefix + change.relativePath
                guard let id = identities.identity(at: destination), let source = previous.path(for: id), source != destination,
                      let deletion = edits[relative(source)], deletion.entry == nil,
                      previous.entry(atPath: destination) == nil,
                      !inside(source, destination), !inside(destination, source) else { continue }
                let parent = (destination as NSString).deletingLastPathComponent
                guard parent == root || previous.entry(atPath: parent)?.metadata.isDirectory == true else { continue }
                candidates.append((source, destination))
            }
        }
        var moves: [SubtreeMove] = [], selected: [(String, String)] = []
        for (source, destination) in candidates.sorted(by: { $0.0.utf8.count < $1.0.utf8.count }) {
            let conflict = selected.contains { pair in
                [source, destination].contains { a in [pair.0, pair.1].contains { b in inside(a, b) || inside(b, a) } }
            }
            guard !conflict else { continue }
            let rows = previous.subtreeEntries(at: source)
            guard !rows.isEmpty, rows.allSatisfy({ row in
                if let change = edits[relative(row.0)] { return change.entry == nil }
                return false
            }) else { continue }
            selected.append((source, destination))
            moves.append(SubtreeMove(source: relative(source), destination: relative(destination)))
            for (path, old) in rows {
                edits.removeValue(forKey: relative(path))
                let target = relative(destination + path.dropFirst(source.count))
                if let change = edits[target] {
                    // Observations live in the identity transaction; search metadata may be equal.
                    if change.entry == old { edits.removeValue(forKey: target) }
                } else { edits[target] = DeltaChange(relativePath: target, entry: nil) }
            }
        }
        if !moves.isEmpty {
            let remaining = edits.values.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
            let header = try JSONEncoder().encode(DeltaHeader(parent: previous.manifest.token, token: token))
            var payload = BinaryWriter(); payload.bytes(header)
            payload.integer(UInt64(moves.count + remaining.count))
            for move in moves {
                payload.bytes(Data(move.source.utf8)); payload.integer(UInt8(2)); payload.bytes(Data(move.destination.utf8))
            }
            for change in remaining { DeltaSegment.append(change, to: &payload) }
            let bytes = magic + Data(SHA256.hash(data: payload.data)) + payload.data
            let originalBytes = 40 + 8 + header.count + 8 + changes.reduce(0) { $0 + 9 + $1.relativePath.utf8.count + ($1.entry == nil ? 0 : 41) }
            if bytes.count < originalBytes { return EncodedDelta(data: bytes, operations: moves.count + remaining.count, moves: moves.count) }
        }
        return EncodedDelta(data: try DeltaSegment.encode(changes, parent: previous.manifest.token, token: token), operations: changes.count, moves: 0)
    }
}

extension PagedFileIndexSnapshot {
    func address(atPath path: String) -> UInt64? {
        // Borrow the probe once. Each binary-search comparison consumes virtual
        // parent/name fragments, rather than constructing another full path.
        var target = path
        return target.withUTF8 { bytes -> UInt64? in
            var scratch = BasePathComparisonScratch()
            var lo = 0, hi = pages.count
            while lo < hi {
                let mid = (lo + hi) / 2, paths = pages[mid].paths
                if paths.compare(at: paths.count - 1, utf8: bytes, scratch: &scratch) < 0 { lo = mid + 1 } else { hi = mid }
            }
            guard lo < pages.count else { return nil }
            let pageIndex = lo, paths = pages[lo].paths; lo = 0; hi = paths.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if paths.compare(at: mid, utf8: bytes, scratch: &scratch) < 0 { lo = mid + 1 } else { hi = mid }
            }
            return lo < paths.count && paths.compare(at: lo, utf8: bytes, scratch: &scratch) == 0 ? UInt64(pageIndex) << 32 | UInt64(lo) : nil
        }
    }
    func entry(atPath path: String) -> TreeEntry? {
        guard let address = address(atPath: path) else { return nil }
        return pages[Int(address >> 32)].entries[Int(address & 0xffffffff)]
    }
    func subtreeEntries(at path: String) -> [(String, TreeEntry)] {
        var result: [(String, TreeEntry)] = []
        if let entry = entry(atPath: path) { result.append((path, entry)) }
        let prefix = path + "/", upper = path + "0"
        for page in pages {
            if page.paths.last!.utf8.lexicographicallyPrecedes(prefix.utf8) || !page.paths.first!.utf8.lexicographicallyPrecedes(upper.utf8) { continue }
            for row in page.paths.indices where page.paths[row].hasPrefix(prefix) { result.append((page.paths[row], page.entries[row])) }
        }
        return result
    }
}
