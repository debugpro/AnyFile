import Foundation
import Darwin

/// Split only a batch whose complete set of repair scopes is missing. Mixed
/// create/rename work stays together so move correlation keeps stable identities.
/// The caller must revalidate the watched root and retain its old durable cursor
/// until all remaining scopes have been applied.
func deletionBatch(_ paths: Set<String>, maximum: Int = 128,
                   missing: (String) -> Bool = isConfirmedMissing) -> Set<String>? {
    guard maximum > 0, paths.count > maximum else { return nil }
    for path in paths where !missing(path) { return nil }
    let ordered = paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    var scopes: [String] = []
    for path in ordered {
        if scopes.last.map({ inside(path, $0) }) != true { scopes.append(path) }
    }
    guard scopes.count > maximum else { return nil }
    return Set(scopes.prefix(maximum))
}

func isConfirmedMissing(_ path: String) -> Bool {
    var info = stat()
    guard lstat(path, &info) != 0 else { return false }
    return errno == ENOENT || errno == ENOTDIR
}
