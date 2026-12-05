import SearchCore
import Darwin

/// Exact path bytes, including distinct Unicode normalization forms. Borrowed
/// buffers avoid walking String.UTF8View one code unit at a time during recovery.
func recoveryPathEqual(_ lhs: String, _ rhs: String) -> Bool {
    var left = lhs, right = rhs
    return left.withUTF8 { a in
        right.withUTF8 { b in
            a.count == b.count && (a.isEmpty || memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0)
        }
    }
}

/// Same UTF-8 byte order as the reference comparator, without per-byte String indexing.
/// Copies String values, borrowing their contiguous storage only inside the closures.
func recoveryPathPrecedes(_ lhs: String, _ rhs: String) -> Bool {
    var left = lhs, right = rhs
    return left.withUTF8 { a in
        right.withUTF8 { b in
            let count = min(a.count, b.count)
            if count > 0 {
                let order = memcmp(a.baseAddress!, b.baseAddress!, count)
                if order != 0 { return order < 0 }
            }
            return a.count < b.count
        }
    }
}

/// Temporary provenance for one replayed tree. Published contiguous ranges may
/// share the source arenas, but do not retain this node-to-row lookup.
struct RecoverySearchColumns {
    let source: IndexSnapshot
    let rows: [UInt32]
    var implicitBaseRows = false
    func row(for node: UInt64, name: String) -> Int? {
        if implicitBaseRows {
            guard node > 0, node <= UInt64(source.count) else { return nil }
            let row = Int(node - 1)
            return source.hasName(name, at: row) ? row : nil
        }
        guard node > 0, node < UInt64(rows.count), rows[Int(node)] != UInt32.max else { return nil }
        let row = Int(rows[Int(node)])
        return source.hasName(name, at: row) ? row : nil
    }
}

public struct SearchColumnReuseReport: Codable {
    public var copiedRows = 0
    public var normalizedRows = 0
}
