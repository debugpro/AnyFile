import XCTest
@testable import FileIndex

final class CompactTreeTests: XCTestCase {
    private func entry(_ value: UInt64 = 1, directory: Bool = false) -> TreeEntry {
        TreeEntry(kind: directory ? 1 : 0, metadata: EntryMetadata(device: 9, inode: value, size: value,
            modificationSeconds: -5, modificationNanoseconds: 999_999_999, mode: directory ? 0o40755 : 0o100644))
    }
    func testCollisionChainsTombstonesGrowthShrinkAndSnapshots() {
        var index = TreeNameIndex()
        // Deliberately identical hashes: equality must never be inferred from a
        // fingerprint. This also drives wraparound, tombstones and shard growth.
        let hash: UInt32 = .max
        for id in UInt32(1)...1000 { index.insert(id: id, hash: hash) }
        let held = index
        for id in UInt32(1)...1000 where id % 2 == 0 { index.remove(id: id, hash: hash) }
        for id in UInt32(1001)...1500 { index.insert(id: id, hash: hash) }
        for id in UInt32(1)...1500 {
            XCTAssertEqual(index.find(hash: hash, matches: { $0 == id }), id > 1000 || id % 2 == 1 ? id : nil)
            XCTAssertEqual(held.find(hash: hash, matches: { $0 == id }), id <= 1000 ? id : nil)
        }
        XCTAssertNil(index.find(hash: hash - 256, matches: { _ in true }))
        for id in UInt32(1)...1500 where id > 1000 || id % 2 == 1 { index.remove(id: id, hash: hash) }
        XCTAssertEqual(index.allocatedBytes, 0)
        index.insert(id: 9, hash: 0)
        XCTAssertEqual(index.find(hash: 0, matches: { $0 == 9 }), 9)
    }
    func testPackedNamesRenameReclamationAndOldPageIsolation() throws {
        XCTAssertLessThanOrEqual(MemoryLayout<CompactTreeStorage.Node>.stride, 32)
        var storage = CompactTreeStorage(), ids: [UInt32] = []
        for i in 0..<2000 {
            ids.append(storage.insert(name: "a-long-name-with-UTF8-中文-\(i)", entry: entry(UInt64(i)), parent: 0))
        }
        let held = storage, original = storage.name(ids[999])
        var current = original
        for i in 0..<10000 {
            let name = "a-renamed-file-with-UTF8-中文-\(i)"
            storage.move(ids[999], name: name, parent: 0)
            XCTAssertNil(storage.find(name: current, parent: 0))
            XCTAssertEqual(storage.find(name: name, parent: 0), ids[999])
            current = name
        }
        XCTAssertLessThan(storage.nameBytes, held.nameBytes * 2 + 4096)
        XCTAssertEqual(held.name(ids[999]), original)
        XCTAssertEqual(held.find(name: original, parent: 0), ids[999])
        XCTAssertNil(held.find(name: current, parent: 0))
        // Remove middle, first, last and whole pages; doubly linked adjacency
        // must contain each survivor exactly once and release every empty page.
        for (i, id) in ids.enumerated() where i % 2 == 0 {
            storage.setEntry(nil, at: id); storage.removeLeaf(id)
        }
        XCTAssertEqual(Set(storage.children(0)), Set(ids.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)))
        for (i, id) in ids.enumerated() where i % 2 == 1 {
            storage.setEntry(nil, at: id); storage.removeLeaf(id)
        }
        XCTAssertEqual(storage.count, 0); XCTAssertEqual(storage.allocatedPages, 0)
        XCTAssertEqual(storage.children(0), [])
        let reused = storage.insert(name: "reused", entry: entry(8), parent: 0)
        XCTAssertTrue(ids.contains(reused)); XCTAssertEqual(storage.count, 1)
        XCTAssertEqual(held.count, 2000); XCTAssertEqual(Set(held.children(0)), Set(ids))
    }
    func testCanonicalLookupRetainsOriginalBytesAndRejectsForgedBindings() throws {
        var table = EntryTable()
        let names = ["é", "\u{301}leading", "文件😀", "a", "A"]
        for (i, name) in names.enumerated() { table["/" + name] = entry(UInt64(i)) }
        XCTAssertEqual(table.count, names.count)
        for (i, name) in names.enumerated() {
            let id = try XCTUnwrap(table.localNode(at: "/" + name))
            XCTAssertEqual(table.entry(atNode: id)?.metadata.inode, UInt64(i))
            XCTAssertEqual(Array(try XCTUnwrap(table.path(atNode: id)).utf8), Array(("/" + name).utf8))
        }
        XCTAssertEqual(table.localNode(at: "/e\u{301}"), table.localNode(at: "/é"))
        XCTAssertThrowsError(try table.restoreIdentity(nil, name: "e\u{301}", parent: 0))
        XCTAssertNoThrow(try table.restoreIdentity(nil, name: "é", parent: 0))
        XCTAssertNil(table.path(atNode: UInt64.max)); XCTAssertNil(table.entry(atNode: UInt64.max))
        XCTAssertNil(table.edge(atNode: UInt64.max))
        XCTAssertThrowsError(try table.restoreIdentity(nil, name: "a", parent: UInt64.max))
        try table.validateHierarchy()
    }
    func testPathLookupMatchesUncachedResolutionAcrossPrefixesAndPinnedGenerations() throws {
        var table = EntryTable(root: "/scope")
        let names = ["a", "a/b", "a/b/c", "a/b/d", "a/bb", "aa", "é", "é/中文", "é/\u{301}leading", "A"]
        for (index, name) in names.enumerated() { table["/scope/" + name] = entry(UInt64(index + 1), directory: true) }
        // Placeholders are traversable but are not indexed entries themselves.
        table["/scope/placeholder/deep/file"] = entry(90)
        let pinned = table
        var lookup = table.makePathLookup()
        let queries = ["a/b/c", "a/b/missing/deep", "a/b/d", "a", "a/b", "aa", "a/bb", "A", "a",
                       "e\u{301}/中文", "é/\u{301}leading", "é/missing", "e\u{301}", "placeholder",
                       "placeholder/deep/file", "placeholder/deep/missing", "placeholder/deep/file"]
            .map { "/scope/" + $0 } + ["/scope", "/scope/", "/scope//a", "/scope/a/../b", "/scope/a/./b", "/scope-other/a", "relative"]
        for path in queries + queries.reversed() { XCTAssertEqual(lookup.localNode(at: path), pinned.localNode(at: path), path) }
        var fork = lookup
        table["/scope/a/b/c"] = nil
        table["/scope/a/b/new"] = entry(100)
        try table.moveSubtree(from: "/scope/é", to: "/scope/renamed")
        var current = table.makePathLookup()
        let updated = queries + ["/scope/a/b/new", "/scope/renamed/中文", "/scope/renamed/\u{301}leading"]
        for path in updated {
            XCTAssertEqual(lookup.localNode(at: path), pinned.localNode(at: path), path)
            XCTAssertEqual(current.localNode(at: path), table.localNode(at: path), path)
        }
        for path in updated.reversed() { XCTAssertEqual(fork.localNode(at: path), pinned.localNode(at: path), path) }
    }
    func testTreeMutationsAgainstReferenceAcrossRetainedSnapshots() throws {
        var table = EntryTable(root: "/scope"), reference: [String: TreeEntry] = [:]
        var held: [(EntryTable, [String: TreeEntry])] = []
        for d in 0..<12 { table["/scope/dir\(d)"] = entry(UInt64(d), directory: true) }
        reference = Dictionary(uniqueKeysWithValues: table.map { ($0.key, $0.value) })
        var seed: UInt64 = 117
        for step in 0..<12000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let d = Int(seed >> 48) % 12, f = Int(seed >> 16) % 400
            let path = "/scope/dir\(d)/file-\(f)-long-name.txt"
            let value = seed & 7 == 0 ? nil : entry(UInt64(step))
            table[path] = value; reference[path] = value
            if step % 2000 == 0 { held.append((table, reference)) }
        }
        held.append((table, reference))
        for (snapshot, expected) in held {
            XCTAssertEqual(snapshot.count, expected.count)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: snapshot.map { ($0.key, $0.value) }), expected)
            for (path, value) in expected { XCTAssertEqual(snapshot[path], value) }
            try snapshot.validateHierarchy()
        }
        let old = table, child = try XCTUnwrap(table.subtree(at: "/scope/dir3").first { $0 != "/scope/dir3" })
        let id = try XCTUnwrap(table.localNode(at: child))
        try table.moveSubtree(from: "/scope/dir3", to: "/scope/dir4/moved")
        XCTAssertEqual(table.path(atNode: id), "/scope/dir4/moved" + child.dropFirst("/scope/dir3".count))
        XCTAssertEqual(old.path(atNode: id), child)
        try table.validateHierarchy()
        XCTAssertThrowsError(try table.moveSubtree(from: "/scope/dir4", to: "/scope/dir4/moved/cycle"))
        // Placeholder parents survive replay deletion until the last child leaves.
        table["/scope/dir4/moved"] = nil
        XCTAssertThrowsError(try table.validateHierarchy())
        for path in table.subtree(at: "/scope/dir4/moved") { table[path] = nil }
        XCTAssertTrue(table.subtree(at: "/scope/dir4/moved").isEmpty)
        try table.validateHierarchy()
    }
}
