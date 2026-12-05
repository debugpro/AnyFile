/// Nonzero integer-to-integer map. Dense ID ranges use 2 KiB COW pages; sparse
/// ranges stay dictionaries so a forged or very old durable ID cannot cause an
/// allocation proportional to its value. Zero is reserved for an absent value.
struct PagedIdentityMap {
    private struct Page {
        var sparse: [UInt8: UInt64] = [:]
        var dense: [UInt64]? = nil
        var count = 0
        subscript(_ row: UInt8) -> UInt64? {
            get {
                if let dense { let value = dense[Int(row)]; return value == 0 ? nil : value }
                return sparse[row]
            }
            set {
                precondition(newValue != 0)
                let old = self[row]
                guard old != newValue else { return }
                if old == nil { count += 1 }
                if newValue == nil { count -= 1 }
                if dense != nil {
                    dense![Int(row)] = newValue ?? 0
                    if count <= 32 {
                        for (index, value) in dense!.enumerated() where value != 0 { sparse[UInt8(index)] = value }
                        dense = nil
                    }
                } else {
                    sparse[row] = newValue
                    if count >= 64 {
                        var values = [UInt64](repeating: 0, count: 256)
                        for (index, value) in sparse { values[Int(index)] = value }
                        dense = values; sparse = [:]
                    }
                }
            }
        }
    }
    private var pages: [UInt64: Page] = [:]
    private(set) var count = 0
    var allocatedPages: Int { pages.count }
    var densePages: Int { pages.values.reduce(0) { $0 + ($1.dense == nil ? 0 : 1) } }
    /// Stable numeric order, proportional to populated pages rather than max ID.
    func forEach(_ body: (UInt64, UInt64) throws -> Void) rethrows {
        for key in pages.keys.sorted() {
            let page = pages[key]!
            if let values = page.dense {
                for (row, value) in values.enumerated() where value != 0 { try body(key << 8 | UInt64(row), value) }
            } else {
                for row in page.sparse.keys.sorted() { try body(key << 8 | UInt64(row), page.sparse[row]!) }
            }
        }
    }
    subscript(_ id: UInt64) -> UInt64? {
        get { pages[id >> 8]?[UInt8(truncatingIfNeeded: id)] }
        set {
            precondition(id > 0 && newValue != 0)
            let page = id >> 8, row = UInt8(truncatingIfNeeded: id)
            let old = pages[page]?[row]
            guard old != newValue else { return }
            if newValue == nil {
                count -= 1
                if pages[page]!.count == 1 { pages[page] = nil }
                else { pages[page]![row] = nil }
            } else {
                if old == nil { count += 1 }
                if pages[page] == nil { pages[page] = Page() }
                pages[page]![row] = newValue
            }
        }
    }
}
