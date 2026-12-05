import Foundation

/// A bounded net repair after the first compressed move. Only final paths and
/// move scopes survive replay; no expanded subtree or intermediate query view.
struct DeferredQueryRepair {
    private let prefix: String
    private let byteLimit: Int
    private var chargedBytes = 0
    private var scopes = 0
    private var paths: [String: Bool] = [:]

    init(root: String, byteLimit: Int) {
        prefix = root == "/" ? "/" : root + "/"
        self.byteLimit = min(1_048_576, byteLimit)
    }

    mutating func add(relative path: String, subtree: Bool) -> Bool {
        guard path.utf8.count <= byteLimit - min(byteLimit, prefix.utf8.count) else { return false }
        return add(full: prefix + path, subtree: subtree)
    }

    private mutating func add(full path: String, subtree: Bool) -> Bool {
        if let index = paths.index(forKey: path) {
            // Swift keys equate NFC/NFD. Ambiguous spellings require the full
            // canonical rebuild, rather than dropping one of the byte paths.
            guard recoveryPathEqual(paths[index].key, path) else { return false }
            if subtree && !paths[index].value {
                guard scopes < 64 else { return false }
                paths[path] = true; scopes += 1
            }
            return true
        }
        let charge = path.utf8.count + 96
        guard paths.count < 8192, charge <= byteLimit - chargedBytes,
              !subtree || scopes < 64 else { return false }
        paths[path] = subtree; chargedBytes += charge
        if subtree { scopes += 1 }
        return true
    }

    mutating func changes(from prior: PagedFileIndexSnapshot, tree: IncrementalTree) -> [DeltaChange]? {
        let roots = paths.filter { $0.value }.map(\.key).sorted(by: recoveryPathPrecedes)
        var previousRoot: String?
        for root in roots {
            if let previousRoot, root.utf8.starts(with: (previousRoot + "/").utf8) { continue }
            previousRoot = root
            let lower = root + "/", upper = root + "0"
            for page in prior.pages {
                guard let first = page.paths.first, let last = page.paths.last,
                      !recoveryPathPrecedes(last, lower), recoveryPathPrecedes(first, upper) else { continue }
                for path in page.paths where path.utf8.starts(with: lower.utf8) {
                    if !add(full: path, subtree: false) { return nil }
                }
            }
            if !tree.entries.visitSubtreePaths(at: root, { add(full: $0, subtree: false) }) { return nil }
        }
        var result: [DeltaChange] = []
        result.reserveCapacity(paths.count)
        for path in paths.keys.sorted(by: recoveryPathPrecedes) {
            let entry: TreeEntry?
            if let local = tree.entries.localNode(at: path) {
                guard let actual = tree.entries.path(atNode: local), recoveryPathEqual(actual, path) else { return nil }
                entry = tree.entries.entry(atNode: local)
            } else { entry = nil }
            // Canceled intermediate moves/creations do not delete absent rows.
            if entry == nil && prior.address(atPath: path) == nil { continue }
            result.append(DeltaChange(relativePath: String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self), entry: entry))
        }
        return result
    }
}
