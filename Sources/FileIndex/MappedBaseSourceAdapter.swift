import Foundation
import SearchCore

/// Pins one immutable publication. Parent resolution needs only page starts,
/// and stable IDs use the exact record-page lineage; no whole-path dictionary.
struct MappedBaseSourceAdapter: MappedBaseSource {
    let pages: [FilePage]
    let identities: EntryIdentities
    let root: String
    let token: SnapshotToken
    let count: Int
    var stableSession: UUID { identities.session }
    var nextStableID: UInt64 { identities.nextID }
    var searchColumns: [SnapshotColumnViews] { pages.map { $0.search.columns } }
    func forEachSearchColumn(_ visit: (SnapshotColumnViews) throws -> Void) throws {
        // A composite page materializes only its bounded temporary column view.
        // Do not collect every page's view into a whole-index owned arena.
        for page in pages { try visit(page.search.columns) }
    }

    init(pages: [FilePage], identities: EntryIdentities, root: String, token: SnapshotToken) throws {
        self.pages = pages; self.identities = identities; self.root = root; self.token = token
        count = pages.reduce(0) { $0 + $1.paths.count }
        let table = identities.entryTable
        guard recoveryPathEqual(root, table.root), count == table.count,
              pages.allSatisfy({ $0.entries.lineage == table.lineage }) else {
            throw invalidIndex("mapped source publication coordinate mismatch")
        }
    }
    func forEachRecord(_ visit: (MappedBaseRecord) throws -> Void) throws {
        let resolver = PageParentResolver(pages: pages, root: root)
        var previousPaths: PagePaths?, previousRow: UInt32 = .max, row = 0
        for page in pages {
            for localRow in page.paths.indices {
                // Adjacent mapped rows can prove equal parents by comparing
                // their validated coordinates. Mixed/owned pages retain exact
                // UTF-8 comparison; only a changed parent needs a full path.
                let sameParent: Bool
                if localRow > 0 {
                    sameParent = page.paths.compareParent(at: localRow, to: page.paths, row: localRow - 1) == 0
                } else if let previousPaths {
                    sameParent = page.paths.compareParent(at: localRow, to: previousPaths,
                        row: previousPaths.count - 1) == 0
                } else {
                    sameParent = false
                }
                if !sameParent {
                    previousRow = try resolver.row(for: page.paths.parent(at: localRow), before: row)
                }
                guard let local = page.entries.localNode(at: localRow),
                      let stable = identities.stableID(atLocal: UInt64(local)) else {
                    throw invalidIndex("mapped source missing row identity")
                }
                let entry = page.entries[localRow]
                try visit(MappedBaseRecord(row: row, parent: previousRow, metadata: entry.metadata,
                    observation: entry.observation, stableID: stable))
                row += 1
            }
            if !page.paths.isEmpty { previousPaths = page.paths }
        }
        guard row == count else { throw invalidIndex("mapped source record count") }
    }
}
