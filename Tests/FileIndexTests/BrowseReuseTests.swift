import XCTest
import SearchCore
@testable import FileIndex

final class BrowseReuseTests: XCTestCase {
    func testVerifiedRepackingTranslatesEverySortAndDoesNotTrustTokenAlone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (tree, initial) = try fixture(8300, directories: 13)
        let mapped = try XCTUnwrap(writer.commitMapped(pages: initial.pages, identities: XCTUnwrap(initial.identities),
            root: tree.root, coverage: tree.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil).mappedSnapshot)
        // Change every page boundary without changing any canonical row. This
        // exercises translation even when a result's sorted rows jump between pages.
        var pages: [FilePage] = []
        for first in stride(from: 0, to: mapped.count, by: 1373) {
            let paths = (first..<min(first + 1373, mapped.count)).map { mapped.path(at: $0) }
            let entries = try paths.map { try XCTUnwrap(mapped.identities?.entryTable[$0]) }
            pages.append(try FilePage(paths: paths, entries: entries).rebinding(to: XCTUnwrap(mapped.identities).entryTable))
        }
        let unproven = PagedFileIndexSnapshot(manifest: mapped.manifest, pages: pages,
            memoryUpdate: mapped.memoryUpdate, identities: mapped.identities)
        XCTAssertFalse(unproven.sharesLogicalRows(with: mapped))
        let repacked = try unproven.repacked(preservingRowsOf: mapped)
        XCTAssertTrue(repacked.sharesLogicalRows(with: mapped))
        XCTAssertTrue(try repacked.repacked(preservingRowsOf: repacked).sharesLogicalRows(with: mapped))
        for sort in BrowseSort.allCases { for ascending in [true, false] {
            for query in ["", "*张三*1?.txt", "café", "not-present"] {
                var previous: BrowseResult? = try result(mapped, query, sort, ascending)
                let selection = try previous!.hits(offset: previous!.rows.count / 2, count: 1).first?.identity
                weak var oldResult = previous
                let actual = try result(repacked, query, sort, ascending, previous: previous, selection: selection)
                XCTAssertEqual(actual.reuse, .repacked)
                let fresh = try result(repacked, query, sort, ascending, selection: selection)
                XCTAssertEqual(actual.rows, fresh.rows); XCTAssertEqual(actual.selectedRow, fresh.selectedRow)
                XCTAssertEqual(try actual.hits(offset: max(0, actual.rows.count - 127), count: 127).map(\.path),
                    try fresh.hits(offset: max(0, fresh.rows.count - 127), count: 127).map(\.path))
                // Even identical manifest/session/count must not authorize reuse
                // without storage installation's explicit logical-row proof.
                XCTAssertEqual(try result(unproven, query, sort, ascending, previous: previous).reuse, .none)
                previous = nil; XCTAssertNil(oldResult, "translated result must not retain its predecessor")
            }
        } }
        let old = try result(mapped, "")
        XCTAssertNotEqual(try result(repacked, "张三", previous: old).reuse, .repacked)
        let cancelled = try CancellationToken(); cancelled.cancel()
        XCTAssertThrowsError(try BrowseResult(snapshot: repacked, status: ResidentStatus(), query: "", sort: .name,
            ascending: true, selection: nil, cancellation: cancelled, previous: old))
        let fewer = PagedFileIndexSnapshot(manifest: mapped.manifest, pages: Array(pages.dropLast()),
            memoryUpdate: mapped.memoryUpdate, identities: mapped.identities)
        XCTAssertThrowsError(try fewer.repacked(preservingRowsOf: mapped))
    }

    func testDirectionReversalPreservesTiesAllColumnsSelectionAndLifetime() throws {
        let (_, snapshot) = try fixture(8300, directories: 13)
        for sort in BrowseSort.allCases { for ascending in [true, false] {
            for query in ["", "file", "*张三*1?.txt", "not-present"] {
                var previous: BrowseResult? = try result(snapshot, query, sort, ascending)
                weak var retired = previous
                let priorRows = previous!.rows
                let selection = try previous!.hits(offset: previous!.rows.count / 2, count: 1).first?.identity
                let actual = try result(snapshot, query, sort, !ascending, previous: previous, selection: selection)
                XCTAssertEqual(actual.reuse, .reversed)
                let expected = try result(snapshot, query, sort, !ascending, selection: selection)
                XCTAssertEqual(actual.rows, expected.rows)
                XCTAssertEqual(actual.selectedRow, expected.selectedRow)
                XCTAssertEqual(previous!.rows, priorRows, "Held predecessor must remain pageable in its original order")
                if query.isEmpty && (sort == .size || sort == .modified) {
                    XCTAssertNotEqual(Array(actual.rows), Array(priorRows.reversed()), "Primary-key ties retain canonical ascending paths")
                }
                for offset in stride(from: 0, to: actual.rows.count, by: 511) {
                    XCTAssertEqual(try actual.hits(offset: offset, count: 511).map(\.path),
                                   try expected.hits(offset: offset, count: 511).map(\.path))
                }
                previous = nil; XCTAssertNil(retired)
                let roundTrip = try result(snapshot, query, sort, ascending, previous: actual)
                XCTAssertEqual(roundTrip.reuse, .reversed); XCTAssertEqual(roundTrip.rows, priorRows)
            }
        } }
        let all = try result(snapshot, "*")
        XCTAssertEqual(try result(snapshot, "", .name, false, previous: all).reuse, .reversed)
        let empty = try result(snapshot, "missing")
        XCTAssertTrue(try result(snapshot, "missing", .name, false, previous: empty).rows.isEmpty)
        let (_, directories) = try fixture(0, directories: 13)
        for sort in [BrowseSort.size, .modified] {
            let prior = try result(directories, "", sort)
            let reversed = try result(directories, "", sort, false, previous: prior)
            XCTAssertEqual(reversed.reuse, .reversed)
            XCTAssertEqual(reversed.rows, prior.rows, "All directory keys tie, so both directions use the same stable path order")
        }
    }

    func testDirectionReversalRequiresSameImmutableSnapshotAndPredicate() throws {
        let (tree, original) = try fixture(600, directories: 3)
        var changed = tree
        let path = original.path(at: original.count / 2), entry = try XCTUnwrap(changed.entries[path])
        changed.entries[path] = TreeEntry(kind: entry.kind, metadata: EntryMetadata(device: entry.metadata.device,
            inode: entry.metadata.inode, size: .max, modificationSeconds: .min, modificationNanoseconds: 99,
            mode: entry.metadata.mode))
        let updated = try updating(original, old: tree, next: changed)
        let unproven = PagedFileIndexSnapshot(manifest: original.manifest, pages: original.pages,
            memoryUpdate: original.memoryUpdate, identities: original.identities)
        for sort in BrowseSort.allCases {
            let prior = try result(original, "", sort)
            for snapshot in [updated, unproven] {
                let actual = try result(snapshot, "", sort, false, previous: prior)
                XCTAssertNotEqual(actual.reuse, .reversed)
                XCTAssertEqual(actual.rows, try result(snapshot, "", sort, false).rows)
            }
            let narrower = try result(original, "file", sort, false, previous: prior)
            XCTAssertNotEqual(narrower.reuse, .reversed)
            XCTAssertEqual(narrower.rows, try result(original, "file", sort, false).rows)
            let cancellation = try CancellationToken(); cancellation.cancel()
            XCTAssertThrowsError(try BrowseResult(snapshot: original, status: ResidentStatus(), query: "", sort: sort,
                ascending: false, selection: nil, cancellation: cancellation, previous: prior))
        }
    }

    func testDirectionReuseWithPackedRecordBoundariesAndHeldMappedResults() throws {
        func allHits(_ result: BrowseResult) throws -> [LiveHit] {
            var hits: [LiveHit] = []
            for offset in stride(from: 0, to: result.rows.count, by: 512) {
                hits.append(contentsOf: try result.hits(offset: offset, count: 512))
            }
            return hits
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let (seed, initial) = try fixture(8300)
        _ = try writer.commitMapped(pages: initial.pages, identities: XCTUnwrap(initial.identities),
            root: seed.root, coverage: seed.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil)
        let restored = try PersistentIndexStore(directory: directory).loadTree()
        var tree = restored.tree
        var snapshot = try XCTUnwrap(restored.mappedSnapshot)
        let original = snapshot
        let oldMetadata = (0..<original.count).map { original.metadata(at: $0) }
        let oldResult = try result(original, "", .size)
        let oldPaths = try allHits(oldResult).map(\.path)
        // Visit all four bitmap words, then insert earlier ranks in reverse order.
        // The same mapped record page crosses both the 128 and 129 boundaries.
        let boundaries = [0, 63, 64, 127, 128, 191, 192, 255]
        let order = boundaries + (0..<256).reversed().filter { !boundaries.contains($0) }
        let paths = try order.map { try XCTUnwrap(tree.entries.path(atNode: UInt64(256 + $0))) }
        var changedCount = 0
        var held: [(BrowseResult, [String], [UInt64?])] = []
        for target in [8, 128, 129] {
            let before = tree
            for index in changedCount..<target {
                let path = paths[index], entry = try XCTUnwrap(tree.entries[path]), m = entry.metadata
                tree.entries[path] = TreeEntry(kind: entry.kind,
                    metadata: EntryMetadata(device: m.device, inode: m.inode,
                        size: index % 3 == 0 ? .max : UInt64(index % 7),
                        modificationSeconds: index % 3 == 0 ? .min : Int64(index % 5),
                        modificationNanoseconds: UInt32(index % 2), mode: m.mode), observation: entry.observation)
            }
            changedCount = target
            XCTAssertEqual(tree.entries.mappedRecordRows, 8300 - (target > 128 ? 256 : target))
            let previous = snapshot
            snapshot = try writer.commitPaged(previous: previous, replacement: tree,
                changes: DeltaSegment.changes(from: before, to: tree), token: writer.nextToken())
            for sort in BrowseSort.allCases { for ascending in [true, false] {
                for query in ["", "*7*.txt"] {
                    let prior = try result(snapshot, query, sort, ascending)
                    let selection = try prior.hits(offset: prior.rows.count / 2, count: 1).first?.identity
                    let reversed = try result(snapshot, query, sort, !ascending, previous: prior, selection: selection)
                    let fresh = try result(snapshot, query, sort, !ascending, selection: selection)
                    XCTAssertEqual(reversed.reuse, .reversed)
                    XCTAssertEqual(reversed.rows, fresh.rows)
                    XCTAssertEqual(reversed.selectedRow, fresh.selectedRow)
                    if query.isEmpty && (sort == .size || sort == .modified) {
                        // Independent numeric ordering from the changed tree,
                        // without BrowseResult's fresh or reuse sorting path.
                        let expected = tree.entries.sorted { left, right in
                            let a = left.value.metadata, b = right.value.metadata
                            let equal: Bool, less: Bool
                            if sort == .size { equal = a.size == b.size; less = a.size < b.size }
                            else {
                                equal = a.modificationSeconds == b.modificationSeconds && a.modificationNanoseconds == b.modificationNanoseconds
                                less = a.modificationSeconds == b.modificationSeconds ? a.modificationNanoseconds < b.modificationNanoseconds : a.modificationSeconds < b.modificationSeconds
                            }
                            if equal { return left.key.utf8.lexicographicallyPrecedes(right.key.utf8) }
                            return ascending ? !less : less // The reversed direction.
                        }.map(\.key)
                        XCTAssertEqual(try allHits(reversed).map(\.path), expected)
                    }
                }
            } }
            let stale = try result(snapshot, "", .size, false, previous: oldResult)
            XCTAssertNotEqual(stale.reuse, .reversed, "A changed generation must read its new record values")
            XCTAssertEqual(stale.rows, try result(snapshot, "", .size, false).rows)
            let retained = try result(snapshot, "", .modified)
            let hits = try allHits(retained)
            held.append((retained, hits.map(\.path), hits.map(\.size)))
            for (result, expectedPaths, expectedSizes) in held {
                let hits = try allHits(result)
                XCTAssertEqual(hits.map(\.path), expectedPaths)
                XCTAssertEqual(hits.map(\.size), expectedSizes)
            }
            XCTAssertEqual((0..<original.count).map { original.metadata(at: $0) }, oldMetadata)
            XCTAssertEqual(try allHits(oldResult).map(\.path), oldPaths)
        }
    }

    private func fixture(_ count: Int = 8300, directories: Int = 0) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var builder = SnapshotBuilder(), metadata: [EntryMetadata] = [], parents: [UInt32] = []
        for directory in 0..<directories {
            try builder.append(name: "folder\(directory)", kind: 1); parents.append(.max)
            metadata.append(EntryMetadata(device: 1, inode: UInt64(count + directory + 1), size: 0,
                modificationSeconds: 0, modificationNanoseconds: 0, mode: 0o040755))
        }
        for index in 0..<count {
            let prefix = ["张三-", "Cafe\u{301}-", "a*b-", "a?b-", "FILE", "file00"][index % 6]
            try builder.append(name: prefix + "\(index / 2).txt", kind: 3)
            parents.append(directories == 0 ? .max : UInt32(index % directories))
            metadata.append(EntryMetadata(device: 1, inode: UInt64(index + 1), size: UInt64(index % 23),
                modificationSeconds: Int64(index % 17), modificationNanoseconds: UInt32(index % 3), mode: 0o100644))
        }
        let source = ScannedIndex(root: "/fixture", startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: builder.finish(), parents: parents, metadata: metadata)
        let scan = try CanonicalScan(source).scanned
        let tree = IncrementalTree(scan, storage: "/storage")
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: tree.root,
            startedAt: Date(), completedAt: Date(), entryCount: count + directories, coverage: scan.coverage,
            segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        return (tree, try PagedFileIndexSnapshot.initial(manifest: manifest, tree: tree))
    }

    private func result(_ snapshot: PagedFileIndexSnapshot, _ query: String, _ sort: BrowseSort = .name,
                        _ ascending: Bool = true, previous: BrowseResult? = nil,
                        selection: StableEntryID? = nil) throws -> BrowseResult {
        try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: sort,
            ascending: ascending, selection: selection, cancellation: CancellationToken(), previous: previous)
    }

    private func updating(_ original: PagedFileIndexSnapshot, old: IncrementalTree, next: IncrementalTree) throws -> PagedFileIndexSnapshot {
        let changes = DeltaSegment.changes(from: old, to: next)
        let updated = try original.applying(changes, root: next.root, entries: next.entries)
        let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: next.root,
            startedAt: Date(), completedAt: Date(), entryCount: next.entries.count, coverage: next.coverage,
            segment: "unused", segmentBytes: 0, normalization: "NFC-lowercase-NFC-v1")
        return PagedFileIndexSnapshot(manifest: manifest, pages: updated.pages, memoryUpdate: updated.report,
            identities: original.identities)
    }

    func testRefinementKeepsEverySortDirectionAndAllPagesWithUnicodeAndEscapes() throws {
        let (_, snapshot) = try fixture()
        for sort in BrowseSort.allCases {
            for ascending in [true, false] {
                let all = try result(snapshot, "", sort, ascending)
                for (plain, glob) in [("张三", "*张三*1?.txt"), ("CAFÉ", "Cafe\u{301}*2*.txt"),
                                      (#"a\*b"#, #"a\*b*3*.txt"#), (#"a\?b"#, #"a\?b*4*.txt"#)] {
                    let narrowed = try result(snapshot, plain, sort, ascending, previous: all)
                    XCTAssertTrue([BrowseResult.Reuse.filtered, .none].contains(narrowed.reuse))
                    let expected = try result(snapshot, plain, sort, ascending)
                    XCTAssertEqual(narrowed.rows, expected.rows)
                    let identity = narrowed.rows.isEmpty ? nil : try narrowed.hits(offset: narrowed.rows.count / 2, count: 1)[0].identity
                    let selected = try result(snapshot, plain, sort, ascending, previous: narrowed, selection: identity)
                    XCTAssertEqual(selected.reuse, .identical)
                    if let identity {
                        XCTAssertEqual(try selected.hits(offset: XCTUnwrap(selected.selectedRow), count: 1)[0].identity, identity)
                    }
                    let wildcard = try result(snapshot, glob, sort, ascending, previous: narrowed)
                    XCTAssertTrue([BrowseResult.Reuse.filtered, .none].contains(wildcard.reuse))
                    XCTAssertEqual(wildcard.rows, try result(snapshot, glob, sort, ascending).rows)
                    for offset in stride(from: 0, to: narrowed.rows.count, by: 127) {
                        XCTAssertEqual(try narrowed.hits(offset: offset, count: 127).map(\.path),
                                       try expected.hits(offset: offset, count: 127).map(\.path))
                    }
                    let empty = try result(snapshot, plain + "no-such-file", sort, ascending, previous: narrowed)
                    XCTAssertTrue([BrowseResult.Reuse.filtered, .none].contains(empty.reuse)); XCTAssertTrue(empty.rows.isEmpty)
                }
            }
        }
    }

    func testMetadataOnlyRefreshReusesNameAndPathOrderButReadsNewMetadata() throws {
        let (old, original) = try fixture()
        var next = old
        let path = original.path(at: original.count / 2), entry = try XCTUnwrap(next.entries[path])
        next.entries[path] = TreeEntry(kind: entry.kind, metadata: EntryMetadata(device: entry.metadata.device,
            inode: entry.metadata.inode, size: .max, modificationSeconds: .max, modificationNanoseconds: 1, mode: entry.metadata.mode))
        let snapshot = try updating(original, old: old, next: next)
        for sort in BrowseSort.allCases {
            let previous = try result(original, "*", sort)
            let refreshed = try result(snapshot, "*", sort, previous: previous)
            XCTAssertEqual(refreshed.reuse, sort == .name || sort == .path ? .identical : .none)
            XCTAssertEqual(refreshed.rows, try result(snapshot, "*", sort).rows)
            let address = try XCTUnwrap(snapshot.address(atPath: path))
            let updatedRow = try XCTUnwrap(refreshed.rows.firstIndex(of: address))
            let oldRow = try XCTUnwrap(previous.rows.firstIndex(of: address))
            XCTAssertEqual(try refreshed.hits(offset: updatedRow, count: 1)[0].size, UInt64.max)
            XCTAssertEqual(try previous.hits(offset: oldRow, count: 1)[0].size, entry.metadata.size)
        }
    }

    func testWideningDifferentGlobAndColumnChangesFallBack() throws {
        let (_, snapshot) = try fixture()
        let previous = try result(snapshot, "张三")
        for query in ["", "三", "*txt", "?三*"] {
            let actual = try result(snapshot, query, previous: previous)
            XCTAssertEqual(actual.reuse, .none)
            XCTAssertEqual(actual.rows, try result(snapshot, query).rows)
        }
        let glob = try result(snapshot, "张三*.txt")
        XCTAssertEqual(try result(snapshot, "*张三*.txt", previous: glob).reuse, .none)
        XCTAssertEqual(try result(snapshot, "张三", .path, previous: previous).reuse, .none)
        XCTAssertEqual(try result(snapshot, "张三", .name, false, previous: previous).reuse, .reversed)
        let cancellation = try CancellationToken(); cancellation.cancel()
        XCTAssertThrowsError(try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "张三", sort: .name,
            ascending: true, selection: nil, cancellation: cancellation, previous: previous))
    }

    func testChangedTopologyAndSharedNamesWithDifferentParentsNeverReuseCoordinates() throws {
        let (old, original) = try fixture()
        let previous = try result(original, "")
        var next = old
        let oldPath = original.path(at: 0)
        next.entries["/fixture/000-new-file.txt"] = next.entries[oldPath]; next.entries[oldPath] = nil
        let renamed = try updating(original, old: old, next: next)
        let afterRename = try result(renamed, "", previous: previous)
        XCTAssertEqual(afterRename.reuse, .merged)
        XCTAssertEqual(afterRename.rows, try result(renamed, "").rows)
        var dense = old
        dense.entries["/fixture/new-file.txt"] = dense.entries[oldPath]; dense.entries[oldPath] = nil
        let denseSnapshot = try updating(original, old: old, next: dense)
        let afterDense = try result(denseSnapshot, "", previous: previous)
        XCTAssertEqual(afterDense.reuse, .none, "changing over half of the search rows uses the full path")
        XCTAssertEqual(afterDense.rows, try result(denseSnapshot, "").rows)
        // Same row count and the exact same name object do not prove path identity.
        let relocated = original.pages.map { page in
            FilePage(paths: page.paths.map { "/different" + $0 }, entries: page.entries, search: page.search)
        }
        let moved = PagedFileIndexSnapshot(manifest: original.manifest, pages: relocated, memoryUpdate: original.memoryUpdate)
        for sort in [BrowseSort.name, .path] {
            let prior = try result(original, "", sort)
            let actual = try result(moved, "", sort, previous: prior)
            XCTAssertEqual(actual.reuse, .none)
            XCTAssertEqual(actual.rows, try result(moved, "", sort).rows)
        }
    }

    func testSparsePageSplitsDeletionsAndFilteringMergeInBothDirections() throws {
        let (old, original) = try fixture()
        var inserted = old
        let item = try XCTUnwrap(old.entries[original.path(at: 0)])
        inserted.entries["/fixture/000-new-张三.txt"] = item
        let split = try updating(original, old: old, next: inserted)
        XCTAssertGreaterThan(split.pages.count, original.pages.count)
        var removed = old
        for path in original.pages[0].paths { removed.entries[path] = nil }
        let collapsed = try updating(original, old: old, next: removed)
        XCTAssertLessThan(collapsed.pages.count, original.pages.count)
        for snapshot in [split, collapsed] {
            for sort in [BrowseSort.name, .path] {
                for ascending in [true, false] {
                    let previous = try result(original, "", sort, ascending)
                    for query in ["", "张三", "*张三*1*.txt"] {
                        let merged = try result(snapshot, query, sort, ascending, previous: previous)
                        XCTAssertEqual(merged.reuse, .merged)
                        let fresh = try result(snapshot, query, sort, ascending)
                        XCTAssertEqual(merged.rows, fresh.rows, "\(sort) / \(ascending) / \(query)")
                        for offset in stride(from: 0, to: merged.rows.count, by: 511) {
                            XCTAssertEqual(try merged.hits(offset: offset, count: 511).map(\.path),
                                           try fresh.hits(offset: offset, count: 511).map(\.path))
                        }
                    }
                }
            }
        }
    }

    func testMergePreservesNaturalNameTiesAcrossDistinctParentPaths() throws {
        let (old, original) = try fixture(16000, directories: 7)
        var next = old
        next.entries["/fixture/folder0/file0002.txt"] = old.entries["/fixture/folder4/FILE2.txt"]
        next.entries["/fixture/folder0/FILE000002.txt"] = old.entries["/fixture/folder4/FILE2.txt"]
        let snapshot = try updating(original, old: old, next: next)
        for sort in [BrowseSort.name, .path] {
            for ascending in [true, false] {
                let previous = try result(original, "file", sort, ascending)
                let merged = try result(snapshot, "file", sort, ascending, previous: previous)
                XCTAssertEqual(merged.reuse, .merged)
                XCTAssertEqual(merged.rows, try result(snapshot, "file", sort, ascending).rows)
            }
        }
    }

    func testRefinementDoesNotRetainPredecessorResultObject() throws {
        let (_, snapshot) = try fixture(64)
        var previous: BrowseResult? = try result(snapshot, "")
        weak var oldResult = previous
        let next = try result(snapshot, "张三", previous: previous)
        previous = nil
        XCTAssertNil(oldResult)
        XCTAssertFalse(next.rows.isEmpty)
    }

    /// Opt-in release measurement; normal correctness runs do not impose a timing
    /// threshold on shared/loaded machines. Each sample also checks full row order.
    func testReleaseReuseMeasurement() throws {
        guard let raw = ProcessInfo.processInfo.environment["EM_BROWSE_BENCH_ROWS"],
              let count = Int(raw), (10_000...1_000_000).contains(count) else { return }
        let (tree, snapshot) = try fixture(count)
        var report: [[String: Any]] = []
        for sort in [BrowseSort.name, .path, .size] {
            for (before, after) in [("", ""), ("", "张三"), ("", "*"), ("file", "file1"), ("张三", "*张三*1*.txt")] {
                let previous = try result(snapshot, before, sort)
                var freshTimes: [Double] = [], reusedTimes: [Double] = []
                for iteration in 0..<4 {
                    let fresh: BrowseResult, reused: BrowseResult
                    if iteration % 2 == 0 {
                        fresh = try result(snapshot, after, sort)
                        reused = try result(snapshot, after, sort, previous: previous)
                    } else {
                        reused = try result(snapshot, after, sort, previous: previous)
                        fresh = try result(snapshot, after, sort)
                    }
                    XCTAssertEqual(reused.rows, fresh.rows)
                    freshTimes.append(fresh.elapsedMs); reusedTimes.append(reused.elapsedMs)
                }
                report.append(["sort": sort.rawValue, "before": before, "after": after,
                    "rows": count, "previousMatches": previous.rows.count,
                    "freshMs": freshTimes, "reusedMs": reusedTimes])
            }
        }
        var metadataTree = tree
        let path = snapshot.path(at: count / 2), entry = try XCTUnwrap(tree.entries[path])
        metadataTree.entries[path] = TreeEntry(kind: entry.kind, metadata: EntryMetadata(device: entry.metadata.device,
            inode: entry.metadata.inode, size: .max, modificationSeconds: .max, modificationNanoseconds: 0, mode: entry.metadata.mode))
        let metadataSnapshot = try updating(snapshot, old: tree, next: metadataTree)
        var sparseTree = tree
        sparseTree.entries["/fixture/000-create.txt"] = tree.entries[snapshot.path(at: 0)]
        sparseTree.entries["/fixture/001-rename.txt"] = tree.entries[snapshot.path(at: 1)]
        sparseTree.entries[snapshot.path(at: 1)] = nil
        sparseTree.entries[snapshot.path(at: 2)] = nil
        let sparseSnapshot = try updating(snapshot, old: tree, next: sparseTree)
        for (kind, updated) in [("metadata", metadataSnapshot), ("create-delete-rename", sparseSnapshot)] {
            for sort in [BrowseSort.name, .path] {
                let previous = try result(snapshot, "", sort)
                var freshTimes: [Double] = [], reusedTimes: [Double] = []
                for iteration in 0..<4 {
                    let fresh: BrowseResult, reused: BrowseResult
                    if iteration % 2 == 0 {
                        fresh = try result(updated, "", sort)
                        reused = try result(updated, "", sort, previous: previous)
                    } else {
                        reused = try result(updated, "", sort, previous: previous)
                        fresh = try result(updated, "", sort)
                    }
                    XCTAssertEqual(reused.rows, fresh.rows)
                    freshTimes.append(fresh.elapsedMs); reusedTimes.append(reused.elapsedMs)
                }
                report.append(["sort": sort.rawValue, "before": "", "after": "", "update": kind,
                    "rows": count, "previousMatches": previous.rows.count,
                    "freshMs": freshTimes, "reusedMs": reusedTimes])
            }
        }
        let encoded = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("BROWSE_REUSE_BENCH=" + String(decoding: encoded, as: UTF8.self))
    }
}
