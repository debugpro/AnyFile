import XCTest
@testable import FileIndex

final class IdentityCorrelationTests: XCTestCase {
    private let root = "/fixture"
    private func entry(_ inode: UInt64, size: UInt64 = 1, birth: Int64 = 10,
                       links: UInt16 = 1, observed: Bool = true) -> TreeEntry {
        let metadata = EntryMetadata(device: 1, inode: inode, size: size,
            modificationSeconds: 20, modificationNanoseconds: 0, mode: 0o100644)
        let observation = observed ? EntryObservation(object: ObjectObservation(device: 1, inode: inode,
            birthSeconds: birth, birthNanoseconds: 0, generation: 1, type: 0o100000), links: links) : nil
        return TreeEntry(kind: 3, metadata: metadata, observation: observation)
    }
    private struct Scenario {
        let name: String
        let original: [String: TreeEntry]
        let changes: [(String, TreeEntry?)]
        // Independently specified moves/retained paths; every other final entry
        // must get a fresh ID, never a recycled or ambiguous original identity.
        let preserved: [String: String]
    }
    func testCorrelationIntersectionPreservesMovesAndRejectsAmbiguityInEveryOrder() throws {
        let keep = entry(100), changedKeep = entry(100, size: 20)
        var cases: [Scenario] = [
            Scenario(name: "creates with metadata", original: ["keep": keep],
                changes: [("new1", entry(1)), ("keep", changedKeep), ("new2", entry(2))],
                preserved: ["keep": "keep"]),
            Scenario(name: "deletes with metadata", original: ["a": entry(1), "b": entry(2), "keep": keep],
                changes: [("a", nil), ("keep", changedKeep), ("b", nil)], preserved: ["keep": "keep"]),
            Scenario(name: "two additions for one removal", original: ["a": entry(1), "keep": keep],
                changes: [("a", nil), ("x", entry(1)), ("y", entry(1)), ("keep", changedKeep)],
                preserved: ["keep": "keep"]),
            Scenario(name: "two removals for one addition", original: ["a": entry(1), "b": entry(1), "keep": keep],
                changes: [("a", nil), ("b", nil), ("x", entry(1)), ("keep", changedKeep)],
                preserved: ["keep": "keep"]),
            Scenario(name: "replacement cycle", original: ["a": entry(1), "b": entry(2), "c": entry(3)],
                changes: [("a", entry(2)), ("b", entry(3)), ("c", entry(1))],
                preserved: ["a": "b", "b": "c", "c": "a"]),
            Scenario(name: "same inode with a new birth observation", original: ["a": entry(1), "keep": keep],
                changes: [("a", entry(1, birth: 11)), ("keep", changedKeep)],
                preserved: ["keep": "keep"]),
            Scenario(name: "unreliable observations", original: ["a": entry(1, birth: 0), "b": entry(2, links: 2),
                "c": entry(3, observed: false), "keep": entry(100, observed: false)],
                changes: [("a", nil), ("b", nil), ("c", nil), ("x", entry(1, birth: 0)),
                    ("y", entry(2, links: 2)), ("z", entry(3, observed: false)),
                    ("keep", entry(100, size: 20, observed: false))], preserved: ["keep": "keep"]),
            Scenario(name: "unchanged observation is not a move candidate", original: ["a": entry(1), "keep": entry(1)],
                changes: [("a", nil), ("x", entry(1)), ("keep", entry(1, size: 20))],
                preserved: ["x": "a", "keep": "keep"])
        ]
        var manyAdds: [(String, TreeEntry?)] = [("a", nil), ("moved", entry(1)), ("keep", changedKeep)]
        for n in 2...20 { manyAdds.append(("new\(n)", entry(UInt64(n)))) }
        cases.append(Scenario(name: "added side larger", original: ["a": entry(1), "keep": keep],
            changes: manyAdds, preserved: ["moved": "a", "keep": "keep"]))
        var originals = ["keep": keep], manyDeletes: [(String, TreeEntry?)] = [("moved", entry(1)), ("keep", changedKeep)]
        for n in 1...20 { originals["old\(n)"] = entry(UInt64(n)); manyDeletes.append(("old\(n)", nil)) }
        cases.append(Scenario(name: "removed side larger", original: originals, changes: manyDeletes,
            preserved: ["moved": "old1", "keep": "keep"]))
        for scenario in cases {
            var table = EntryTable(root: root)
            let names = scenario.original.keys.sorted()
            for name in names { table[root + "/" + name] = scenario.original[name] }
            let coordinates = try names.map { try XCTUnwrap(table.localNode(at: root + "/" + $0)) }
            let old = try EntryIdentities(orderedNodes: coordinates, entries: table)
            var final = scenario.original
            for (name, entry) in scenario.changes { final[name] = entry }
            let orders = [scenario.changes, Array(scenario.changes.reversed()),
                scenario.changes.sorted { $0.0 < $1.0 }]
            for (orderIndex, order) in orders.enumerated() {
                let changes = order.map { DeltaChange(relativePath: $0.0, entry: $0.1) }
                var reused = table
                // Remove first to exercise recycled local coordinates independent
                // of the input ordering used by identity assignment.
                for (name, value) in order where value == nil { reused[root + "/" + name] = nil }
                for (name, value) in order where value != nil { reused[root + "/" + name] = value }
                var rebuilt = EntryTable(root: root)
                for name in final.keys.sorted().reversed() { rebuilt[root + "/" + name] = final[name] }
                let replacements: [EntryTable?] = [nil, reused, rebuilt]
                var results = try replacements.enumerated().map { index, replacement in
                    ("path route \(index)", try old.applying(changes, root: root, entries: replacement))
                }
                let coordinate = try CoordinateDeltaBatch(from: table, to: reused)
                XCTAssertNotNil(coordinate.verifiedLocalNodes(before: old.entryTable, after: reused))
                let direct = try old.applying(coordinate, root: root, entries: reused)
                let pathReference = try old.applying(Array(coordinate), root: root, entries: reused)
                for name in final.keys {
                    XCTAssertEqual(direct.identity(at: root + "/" + name),
                                   pathReference.identity(at: root + "/" + name), scenario.name)
                }
                results.append(("verified coordinate route", direct))
                for (route, result) in results {
                    let label = "\(scenario.name), order \(orderIndex), \(route)"
                    XCTAssertEqual(result.session, old.session, label)
                    XCTAssertEqual(result.nextID, old.nextID + UInt64(final.count - scenario.preserved.count), label)
                    var values = Set<UInt64>()
                    for (name, expectedEntry) in final {
                        let path = root + "/" + name, identity = try XCTUnwrap(result.identity(at: path))
                        XCTAssertTrue(values.insert(identity.value).inserted, label)
                        XCTAssertEqual(result.path(for: identity), path, label)
                        XCTAssertTrue(observedEqual(result.entryTable[path], expectedEntry), label)
                        if let priorName = scenario.preserved[name] {
                            XCTAssertEqual(identity, old.identity(at: root + "/" + priorName), label)
                        } else { XCTAssertGreaterThanOrEqual(identity.value, old.nextID, label) }
                    }
                    for name in names {
                        let path = root + "/" + name, identity = try XCTUnwrap(old.identity(at: path))
                        XCTAssertEqual(old.path(for: identity), path, label)
                        XCTAssertTrue(observedEqual(old.entryTable[path], scenario.original[name]), label)
                        let newName = scenario.preserved.first { $0.value == name }?.key
                        XCTAssertEqual(result.path(for: identity), newName.map { root + "/" + $0 }, label)
                    }
                }
            }
        }
    }
}
