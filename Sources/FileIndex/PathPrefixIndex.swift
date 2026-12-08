import Foundation

/// Transaction-local index of path boundaries. It is deliberately not an
/// authorization to reuse a node or identity. The existing `inside` predicate
/// remains authoritative, including canonical-equivalence and UTF-8 fallback.
/// No index, IPC or operation ordering changes are implied by this helper.
struct PathPrefixIndex {
    private struct Endpoint {
        let path: String
        let ordinal: Int
    }
    private struct Node {
        var children: [String: Int] = [:]
        var endpoint: Endpoint?
    }
    private var nodes: [Node] = [Node()]

    private func components(_ path: String) -> [String] {
        if path.isEmpty { return [] }
        if path == "/" { return [""] }
        // A slash followed by a combining scalar need not be a Character
        // boundary. Keep separators byte based, but String keys canonically
        // equivalent, so this coarse index cannot omit an `inside` match.
        return path.utf8.split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// Callers insert only after their conflict/duplicate guards have passed.
    /// The ordinal preserves their existing first-selected lookup semantics.
    mutating func insert(_ path: String, ordinal: Int) {
        precondition(ordinal >= 0)
        var current = 0
        for component in components(path) {
            if let child = nodes[current].children[component] {
                current = child
            } else {
                let child = nodes.count
                nodes.append(Node())
                nodes[current].children[component] = child
                current = child
            }
        }
        precondition(nodes[current].endpoint == nil, "canonical duplicate endpoint")
        nodes[current].endpoint = Endpoint(path: path, ordinal: ordinal)
    }

    func conflicts(with path: String) -> Bool {
        func related(_ endpoint: Endpoint) -> Bool {
            inside(path, endpoint.path) || inside(endpoint.path, path)
        }
        var current = 0
        if let endpoint = nodes[current].endpoint, related(endpoint) { return true }
        for component in components(path) {
            guard let child = nodes[current].children[component] else { return false }
            current = child
            if let endpoint = nodes[current].endpoint, related(endpoint) { return true }
        }
        // Most disjoint roots diverge above and never visit this scope. A
        // canonical component match is only a superset: unusual spelling plus
        // a leading combining scalar still needs the original predicate. Do
        // not replace this check with a descendant count or representative.
        var pending = Array(nodes[current].children.values)
        while let node = pending.popLast() {
            if let endpoint = nodes[node].endpoint, related(endpoint) { return true }
            pending.append(contentsOf: nodes[node].children.values)
        }
        return false
    }

    /// Minimum insertion ordinal of a containing endpoint, rather than deepest
    /// endpoint or Dictionary iteration order. This matches a forward scan of
    /// the original ordered move array even for callers that retain nesting.
    func firstAncestor(of path: String) -> Int? {
        var first: Int?
        func consider(_ endpoint: Endpoint?) {
            guard let endpoint, inside(path, endpoint.path) else { return }
            first = first.map { min($0, endpoint.ordinal) } ?? endpoint.ordinal
        }
        var current = 0
        consider(nodes[current].endpoint)
        for component in components(path) {
            guard let child = nodes[current].children[component] else { break }
            current = child
            consider(nodes[current].endpoint)
        }
        return first
    }
}
