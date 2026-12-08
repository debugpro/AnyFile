import Foundation

/// Bound callback storage by widening complete recursive repair scopes. Never
/// widen to the watched root: unrelated root-level changes retain the existing
/// dropped-event/full-reconciliation fallback. No event coverage is discarded.
func compactEventPaths(_ paths: Set<String>, root: String, limit: Int = 4096) -> Set<String>? {
    guard paths.count > limit else { return paths }
    var current = paths
    while current.count > limit {
        var parents = Set<String>()
        for path in current {
            let parent = (path as NSString).deletingLastPathComponent
            parents.insert(parent != root && inside(parent, root) ? parent : path)
        }
        guard parents.count < current.count else { return nil }
        current = parents
    }
    return current
}
