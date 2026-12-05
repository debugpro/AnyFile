/// Sparse, fixed-size COW pages for locally allocated integer IDs. Unlike a hash
/// table of large values, rows have no empty hash-capacity overhead, and a small
/// mutation copies at most one 256-row page. Empty pages release their storage.
struct PagedSlotMap<Value> {
    private struct Page {
        var values = [Value?](repeating: nil, count: 256)
        var count = 0
    }
    private var pages: [UInt64: Page] = [:]
    var allocatedPages: Int { pages.count }

    subscript(_ id: UInt64) -> Value? {
        get { pages[id >> 8]?.values[Int(id & 255)] }
        set {
            let page = id >> 8, row = Int(id & 255)
            let existed = pages[page]?.values[row] != nil
            if newValue == nil {
                guard existed else { return }
                if pages[page]!.count == 1 { pages.removeValue(forKey: page) }
                else {
                    pages[page]!.values[row] = nil
                    pages[page]!.count -= 1
                }
            } else {
                if pages[page] == nil { pages[page] = Page() }
                pages[page]!.values[row] = newValue
                if !existed { pages[page]!.count += 1 }
            }
        }
    }
}
