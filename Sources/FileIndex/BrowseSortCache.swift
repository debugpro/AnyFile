import Foundation
import SearchCore

/// One immutable order and exact coverage on the browse worker. No strings,
/// query chain or second order cache; first queries never sort additional rows.
final class BrowseSortCache {
    struct Entry {
        let snapshot: PagedFileIndexSnapshot
        let sort: BrowseSort
        let ascending: Bool
        let rows: BrowseRows
        let coverage: SegmentedResultHandle? // nil proves every snapshot row is in the order.
        var retainedBytes: Int { rows.coordinateBytes + (coverage?.indexedRetainedBytes ?? 0) }
        func covers(_ matches: SegmentedResultHandle, cancellation: CancellationToken) throws -> Bool {
            try coverage.map { try matches.isSubset(of: $0, cancellation: cancellation) } ?? true
        }
    }
    let maximumBytes: Int
    let minimumRows: Int
    private let clock: () -> Double
    private var entry: Entry?
    private var touched = 0.0
    init(maximumBytes: Int = 32 * 1024 * 1024, minimumRows: Int = 4096,
         clock: @escaping () -> Double = monotonicMilliseconds) {
        self.maximumBytes = max(0, maximumBytes); self.minimumRows = max(0, minimumRows); self.clock = clock
    }
    var retainedCoordinateBytes: Int { entry?.rows.coordinateBytes ?? 0 }
    var retainedBytes: Int { entry?.retainedBytes ?? 0 }
    func canStore(_ snapshot: PagedFileIndexSnapshot) -> Bool {
        snapshot.count >= minimumRows && snapshot.count <= maximumBytes / 4 &&
            snapshot.pages.count <= 1 << 20 && snapshot.pages.allSatisfy { $0.search.count <= 4096 }
    }
    func lookup(_ snapshot: PagedFileIndexSnapshot, sort: BrowseSort, ascending: Bool) -> Entry? {
        guard let entry else { return nil }
        guard entry.snapshot === snapshot, entry.sort == sort, entry.ascending == ascending else {
            clear(); return nil
        }
        touched = clock(); return entry
    }
    func store(_ rows: BrowseRows, snapshot: PagedFileIndexSnapshot, sort: BrowseSort, ascending: Bool,
               coverage: SegmentedResultHandle? = nil) {
        guard canStore(snapshot), rows.count >= max(minimumRows, snapshot.count / 2),
              rows.packedCoordinates != nil, rows.count == snapshot.count ||
                (coverage?.snapshot === snapshot.search && coverage?.totalCount == rows.count) else { return }
        let candidate = Entry(snapshot: snapshot, sort: sort, ascending: ascending, rows: rows,
                              coverage: rows.count == snapshot.count ? nil : coverage)
        guard candidate.retainedBytes <= maximumBytes else { return }
        entry = candidate; touched = clock()
    }
    func expire(before cutoff: Double) { if touched < cutoff { clear() } }
    func clear() { entry = nil }
}
