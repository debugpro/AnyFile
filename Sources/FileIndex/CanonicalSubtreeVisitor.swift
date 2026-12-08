import Foundation

/// Transaction-scoped UTF-8 range traversal of an already canonical snapshot.
/// Unlike a complete page walk, it never builds unrelated paths to reject them.
enum CanonicalSubtreeVisitor {
    private static func lowerBound(_ paths: PagePaths, target: UnsafeBufferPointer<UInt8>,
                                   scratch: inout BasePathComparisonScratch) -> Int {
        var lower = 0, upper = paths.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if paths.compare(at: middle, utf8: target, scratch: &scratch) < 0 {
                lower = middle + 1
            } else { upper = middle }
        }
        return lower
    }

    static func forEach(in snapshot: PagedFileIndexSnapshot, at path: String,
                        _ body: (String, TreeEntry) -> Void) {
        if let entry = snapshot.entry(atPath: path) { body(path, entry) }
        // These are exactly the old visitor's byte bounds. In particular a.b
        // precedes a/child, and a0 starts at the exclusive upper bound.
        var prefix = path + "/", upper = path + "0"
        prefix.withUTF8 { lowerBytes in
            upper.withUTF8 { upperBytes in
                var scratch = BasePathComparisonScratch()
                var lower = 0, upper = snapshot.pages.count
                while lower < upper {
                    let middle = (lower + upper) / 2, paths = snapshot.pages[middle].paths
                    // Published canonical pages are nonempty, as required by
                    // address(atPath:) and the existing snapshot search layout.
                    if paths.compare(at: paths.count - 1, utf8: lowerBytes, scratch: &scratch) < 0 {
                        lower = middle + 1
                    } else { upper = middle }
                }
                var pageIndex = lower
                while pageIndex < snapshot.pages.count {
                    let page = snapshot.pages[pageIndex], paths = page.paths
                    if paths.compare(at: 0, utf8: upperBytes, scratch: &scratch) >= 0 { break }
                    let first = lowerBound(paths, target: lowerBytes, scratch: &scratch)
                    let end = lowerBound(paths, target: upperBytes, scratch: &scratch)
                    for row in first..<end { body(paths[row], page.entries[row]) }
                    pageIndex += 1
                }
            }
        }
    }
}
