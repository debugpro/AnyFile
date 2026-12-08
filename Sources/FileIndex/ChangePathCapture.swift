import Foundation

/// Limits only a transaction's temporary path journal. A spill requests complete
/// before/after comparison; it never limits indexed entries or returned results.
struct ChangePathBudget {
    let paths: Int
    let utf8Bytes: Int
    init(paths: Int, utf8Bytes: Int) {
        precondition(paths > 0 && utf8Bytes > 0)
        self.paths = paths; self.utf8Bytes = utf8Bytes
    }
    static let resident = ChangePathBudget(paths: 16_384, utf8Bytes: 4 * 1024 * 1024)
}

struct ChangePathCapture {
    private(set) var paths = Set<String>()
    private(set) var requiresComparison = false
    private(set) var utf8Bytes = 0
    let budget: ChangePathBudget?

    init(budget: ChangePathBudget? = nil) { self.budget = budget }

    mutating func insert(_ path: String) {
        guard !requiresComparison else { return }
        guard paths.insert(path).inserted, let budget else { return }
        let bytes = path.utf8.count
        guard paths.count <= budget.paths, bytes <= budget.utf8Bytes - utf8Bytes else {
            spill(); return
        }
        utf8Bytes += bytes
    }

    mutating func spill() {
        precondition(budget != nil)
        paths = []; utf8Bytes = 0; requiresComparison = true
    }

    mutating func formUnion<S: Sequence>(_ additions: S) where S.Element == String {
        guard !requiresComparison else { return }
        guard budget != nil else { paths.formUnion(additions); return }
        for path in additions {
            insert(path)
            if requiresComparison { break }
        }
    }

    mutating func merge(_ other: ChangePathCapture) {
        if other.requiresComparison { spill() }
        else { formUnion(other.paths) }
    }

    mutating func retain(where predicate: (String) -> Bool) {
        guard !requiresComparison else { return }
        paths = Set(paths.filter(predicate))
        if budget != nil { utf8Bytes = paths.reduce(0) { $0 + $1.utf8.count } }
    }
}
