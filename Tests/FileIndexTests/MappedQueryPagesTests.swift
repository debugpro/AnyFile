import XCTest
@testable import SearchCore
@testable import FileIndex

final class MappedQueryPagesTests: XCTestCase {
    func testLookupScratchSurvivesAlternatingSourcesDepthsAndOwnedPages() throws {
        var relative = ["foo", "foo-", "foo.", "foo.txt", "foo/child", "foo0",
                        "e\u{301}", "e\u{301}/文", "é", "é/文", "目录", "目录/张三.txt"]
        for depth in 1...64 { relative.append(Array(repeating: "deep", count: depth).joined(separator: "/")) }
        relative.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var pages: [PagePaths] = []
        for root in ["/", "/r", "/目录"] {
            let strings = relative.map { (root == "/" ? "" : root) + "/" + $0 }
            let base = try paths(source(paths: strings, root: root))
            pages.append(try PagePaths(base: base, rows: 0..<base.count, names: base.search))
            // Distinct owner, identical row numbers and root. Reuse must not
            // infer column identity from a parent index alone.
            let second = try paths(source(paths: strings, root: root))
            pages.append(try PagePaths(base: second, rows: 1..<second.count,
                names: second.search.slicing(rows: 1..<second.count)))
            pages.append(PagePaths(strings, names: base.search))
        }
        var targets: [[UInt8]] = [[], [0], [47], [255], [47, 255]]
        for page in pages {
            for path in [page[0], page[page.count / 2], page[page.count - 1]] {
                let bytes = Array(path.utf8)
                for length in [0, 1, bytes.count / 2, bytes.count - 1, bytes.count] {
                    targets.append(Array(bytes.prefix(length)))
                }
                targets.append(bytes + [0]); targets.append(bytes + [47, 255])
            }
        }
        var scratch = BasePathComparisonScratch()
        for target in targets {
            for row in 0..<relative.count {
                // Every traversal jumps between different columns and roots,
                // sliced offsets and owned pages while sharing the scratch.
                for page in pages {
                    let local = row % page.count, expected = Array(page[local].utf8)
                    let order = expected == target ? 0 : expected.lexicographicallyPrecedes(target) ? -1 : 1
                    XCTAssertEqual(target.withUnsafeBufferPointer {
                        page.compare(at: local, utf8: $0, scratch: &scratch)
                    }.signum(), order)
                }
            }
        }
    }

    func testCarriedOriginsMatchIndependentEditsUnicodeAndBalancedSplits() throws {
        let (_, snapshot) = try fixture(6000)
        let base = snapshot.pages[0]
        let originalPaths = base.paths.map { Data($0.utf8) }
        let originalEntries = Array(base.entries)
        let file = try XCTUnwrap(base.paths.firstIndex { $0.hasPrefix("/fixture/item-") })
        let entry = base.entries[file]
        var edits = (0..<257).map { index in
            DeltaChange(relativePath: "inserted-\(index)-中文.txt", entry: entry)
        }
        let deleted = base.paths[file + 17]
        edits.insert(DeltaChange(relativePath: String(deleted.dropFirst("/fixture/".count)), entry: nil), at: 37)
        let reused = base.paths[file + 31]
        edits += [DeltaChange(relativePath: String(reused.dropFirst("/fixture/".count)), entry: nil),
                  DeltaChange(relativePath: String(reused.dropFirst("/fixture/".count)), entry: entry)]
        let unicode = try XCTUnwrap(base.paths.first { $0.contains("Café") })
        let differentKind = TreeEntry(kind: 7, metadata: entry.metadata, observation: entry.observation)
        edits.append(DeltaChange(relativePath: String(unicode.decomposedStringWithCanonicalMapping.dropFirst("/fixture/".count)), entry: differentKind))
        var reference = Dictionary(uniqueKeysWithValues: zip(base.paths, base.entries))
        for change in edits {
            let path = "/fixture/" + change.relativePath
            if let entry = change.entry { reference[path] = entry }
            else { reference.removeValue(forKey: path) }
        }
        let pages = try FilePage.rebuilding(base, changes: edits, indices: Array(edits.indices), root: "/fixture")
        let expectedPaths = reference.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        XCTAssertEqual(pages.count, 2)
        XCTAssertLessThanOrEqual(abs(pages[0].paths.count - pages[1].paths.count), 1)
        XCTAssertEqual(pages.flatMap { $0.paths.map { Data($0.utf8) } }, expectedPaths.map { Data($0.utf8) })
        var offset = 0
        for page in pages {
            let paths = Array(expectedPaths[offset..<offset + page.paths.count])
            let expected = try FilePage(paths: paths, entries: paths.map { reference[$0]! })
            XCTAssertEqual(Array(page.entries), Array(expected.entries))
            XCTAssertEqual(page.search.archiveColumns(), expected.search.archiveColumns())
            let engine = CompactSearchEngine()
            for query in ["", "inserted", "café", "中文"] {
                let request = try SearchRequest(literal: query, topK: 20)
                XCTAssertEqual(try engine.search(request, snapshot: page.search).allEntryIDs(),
                               try engine.search(request, snapshot: expected.search).allEntryIDs())
            }
            offset += page.paths.count
        }
        XCTAssertEqual(base.paths.map { Data($0.utf8) }, originalPaths)
        XCTAssertEqual(Array(base.entries), originalEntries)
        let absent = [DeltaChange(relativePath: "absent", entry: nil)]
        XCTAssertThrowsError(try FilePage.rebuilding(base, changes: absent, indices: [0], root: "/fixture"))
        let fresh = [DeltaChange(relativePath: "new", entry: entry)]
        let emptyBase = try FilePage.rebuilding(nil, changes: fresh, indices: [0], root: "/fixture")
        XCTAssertEqual(emptyBase.flatMap { Array($0.paths) }, ["/fixture/new"])
        let clear = base.paths.map { DeltaChange(relativePath: String($0.dropFirst("/fixture/".count)), entry: nil) }
        XCTAssertTrue(try FilePage.rebuilding(base, changes: clear, indices: Array(clear.indices), root: "/fixture").isEmpty)
    }

    func testOrderedMergePreservesCanonicalAliasesAndNewChineseNames() throws {
        let (_, snapshot) = try fixture(6000), base = snapshot.pages[0]
        let unicode = try XCTUnwrap(base.paths.first { $0.contains("Café") })
        let original = try XCTUnwrap(base.paths.firstIndex(of: unicode)), entry = base.entries[original]
        let composed = unicode.precomposedStringWithCanonicalMapping
        let alias = Data(unicode.utf8) == Data(composed.utf8) ? unicode.decomposedStringWithCanonicalMapping : composed
        XCTAssertNotEqual(Data(unicode.utf8), Data(alias.utf8))
        let replacement = TreeEntry(kind: 7, metadata: entry.metadata, observation: entry.observation)
        for edits in [
            [DeltaChange(relativePath: String(alias.dropFirst("/fixture/".count)), entry: replacement)],
            [DeltaChange(relativePath: String(alias.dropFirst("/fixture/".count)), entry: nil)],
            [DeltaChange(relativePath: "目录/新文件-中文.txt", entry: entry)],
            [DeltaChange(relativePath: String(unicode.dropFirst("/fixture/".count)), entry: replacement)]
        ] {
            var expected = Dictionary(uniqueKeysWithValues: zip(base.paths, base.entries))
            for edit in edits {
                let path = "/fixture/" + edit.relativePath
                if let value = edit.entry { expected[path] = value } else { expected.removeValue(forKey: path) }
            }
            let paths = expected.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let pages = try FilePage.rebuilding(base, changes: edits, indices: Array(edits.indices), root: "/fixture")
            XCTAssertEqual(pages.flatMap { $0.paths.map { Data($0.utf8) } }, paths.map { Data($0.utf8) })
            XCTAssertEqual(pages.flatMap { Array($0.entries) }, paths.map { expected[$0]! })
            var offset = 0
            for page in pages {
                let selected = Array(paths[offset..<offset + page.paths.count])
                let reference = try FilePage(paths: selected, entries: selected.map { expected[$0]! })
                XCTAssertEqual(page.search.archiveColumns(), reference.search.archiveColumns())
                offset += page.paths.count
            }
        }
    }

    func testCarriedOriginsRemainBoundedAcrossRepeatedEditsAndReleasePredecessors() throws {
        let (tree, legacy) = try fixture(6000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("carried-origin-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let identities = try EntryIdentities(pages: legacy.pages, entries: tree.entries)
        let snapshot = try XCTUnwrap(writer.commitMapped(pages: legacy.pages, identities: identities, root: tree.root,
            coverage: tree.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil).mappedSnapshot)
        let base = snapshot.pages[0], parentBase = try XCTUnwrap(snapshot.pages[0].paths.parentRankBase)
        let entry = base.entries[try XCTUnwrap(base.paths.firstIndex { $0.hasPrefix("/fixture/item-") })]
        var reference = Dictionary(uniqueKeysWithValues: zip(base.paths, base.entries))
        var current: FilePage? = base
        for generation in 0..<64 {
            let removed = try XCTUnwrap(reference.keys.filter { $0.hasPrefix("/fixture/item-") }.sorted().first)
            let inserted = "/fixture/overlay-\(generation).txt"
            reference.removeValue(forKey: removed); reference[inserted] = entry
            let changes = [DeltaChange(relativePath: String(inserted.dropFirst("/fixture/".count)), entry: entry),
                           DeltaChange(relativePath: String(removed.dropFirst("/fixture/".count)), entry: nil)]
            weak var retired = current
            weak var retiredSearch = current!.search
            let pages = try FilePage.rebuilding(current, changes: changes, indices: [0, 1], root: "/fixture")
            XCTAssertEqual(pages.count, 1)
            let next = try XCTUnwrap(pages.first)
            current = nil
            if generation > 0 { XCTAssertNil(retired); XCTAssertNil(retiredSearch) }
            current = next
            let fragments = try XCTUnwrap(next.search.fragments)
            XCTAssertLessThanOrEqual(fragments.sources.count, 16)
            XCTAssertTrue(fragments.sources.contains { $0 === base.search })
            XCTAssertTrue(next.paths.parentRankBase === parentBase)
            let ownedBytes = fragments.sources.reduce(0) { total, source in
                total + source.originalBytes.ownedStorageBytes + source.keys.ownedStorageBytes +
                    source.originalOffsets.ownedStorageBytes + source.offsets.ownedStorageBytes + source.kinds.ownedStorageBytes
            }
            XCTAssertLessThan(ownedBytes, 65_536, "Thin edits must preserve mapped names across fragment coalescing")
            XCTAssertLessThan(next.paths.storedPathBytes, 20_000)
            if generation % 16 == 0 || generation == 63 {
                let paths = reference.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
                let expected = try FilePage(paths: paths, entries: paths.map { reference[$0]! })
                XCTAssertEqual(next.paths.map { Data($0.utf8) }, paths.map { Data($0.utf8) })
                XCTAssertEqual(Array(next.entries), Array(expected.entries))
                XCTAssertEqual(next.search.archiveColumns(), expected.search.archiveColumns())
            }
        }
    }

    func testMonotoneBorrowingPreservesExactOriginsAcrossSourcesAndPermutations() throws {
        let (_, fixture) = try fixture(3)
        let entry = fixture.pages[0].entries[0]
        let oldPaths = ["/fixture/a.txt", "/fixture/b.txt", "/fixture/e\u{301}.txt",
                        "/fixture/é.txt", "/fixture/目录.txt", "/fixture/\u{301}leaf"]
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let leftPaths = oldPaths.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        let rightPaths = oldPaths.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        let left = try FilePage(paths: leftPaths, entries: Array(repeating: entry, count: leftPaths.count))
        let right = try FilePage(paths: rightPaths, entries: Array(repeating: entry, count: rightPaths.count))
        let sorted = (Array(oldPaths.dropFirst()) + ["/fixture/0-new", "/fixture/aa-new", "/fixture/🙂-new"])
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let orders = [sorted, Array(sorted.reversed()), Array(sorted.dropFirst(3)) + Array(sorted.prefix(3)),
                      [oldPaths[2], oldPaths[2], "/fixture/zz-new"]]
        for paths in orders {
            let records = Array(repeating: entry, count: paths.count)
            let actual = try FilePage(paths: paths, entries: records, borrowing: [left, right])
            let independent = try FilePage(paths: paths, entries: records)
            XCTAssertEqual(actual.paths.map { Data($0.utf8) }, paths.map { Data($0.utf8) })
            XCTAssertEqual(actual.search.archiveColumns(), independent.search.archiveColumns())
            for query in ["", "txt", "é", "new", "目录"] {
                let request = try SearchRequest(literal: query, topK: 20)
                let engine = CompactSearchEngine()
                XCTAssertEqual(try engine.search(request, snapshot: actual.search).allEntryIDs(),
                               try engine.search(request, snapshot: independent.search).allEntryIDs())
            }
        }
        XCTAssertEqual(left.paths.map { Data($0.utf8) }, leftPaths.map { Data($0.utf8) })
        XCTAssertEqual(right.paths.map { Data($0.utf8) }, rightPaths.map { Data($0.utf8) })
    }

    func testRepeatedSmallEditsCoalesceOverlaysWithoutCopyingMappedBase() throws {
        let (tree, legacy) = try fixture(6000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fragment-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let identities = try EntryIdentities(pages: legacy.pages, entries: tree.entries)
        let initial = try XCTUnwrap(writer.commitMapped(pages: legacy.pages, identities: identities, root: tree.root,
            coverage: tree.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil).mappedSnapshot)
        let base = initial.pages[0], parentBase = try XCTUnwrap(base.paths.parentRankBase)
        var current: FilePage? = base
        var paths = Array(base.paths)
        let entries = Array(base.entries)
        for generation in 0..<64 {
            paths.remove(at: try XCTUnwrap(paths.firstIndex { $0.hasPrefix("/fixture/item-") }))
            paths.append("/fixture/overlay-\(generation).txt")
            paths.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            weak var oldPage = current
            weak var oldSearch = current!.search
            let next = try FilePage(paths: paths, entries: entries, borrowing: [current!])
            current = nil
            if generation > 0 { XCTAssertNil(oldPage); XCTAssertNil(oldSearch) }
            current = next
            let fragments = try XCTUnwrap(next.search.fragments)
            XCTAssertLessThanOrEqual(fragments.sources.count, 16)
            XCTAssertTrue(fragments.sources.contains { $0 === base.search }, "Generation \(generation) must retain the mapped name source")
            XCTAssertTrue(next.paths.parentRankBase === parentBase, "Parent origins must also survive overlay coalescing")
            XCTAssertLessThan(next.paths.storedPathBytes, 20_000)
            let ownedBytes = fragments.sources.reduce(0) { total, source in
                total + source.originalBytes.ownedStorageBytes + source.keys.ownedStorageBytes +
                    source.originalOffsets.ownedStorageBytes + source.offsets.ownedStorageBytes + source.kinds.ownedStorageBytes
            }
            XCTAssertLessThan(ownedBytes, 65_536, "Thin edits must not copy thousands of unchanged names")
            if generation % 15 == 0 || generation == 63 {
                let reference = try FilePage(paths: paths, entries: entries)
                XCTAssertEqual(next.search.archiveColumns(), reference.search.archiveColumns())
                XCTAssertEqual(next.paths.map { Data($0.utf8) }, paths.map { Data($0.utf8) })
                let request = try SearchRequest(literal: "overlay", topK: 20)
                let engine = CompactSearchEngine()
                XCTAssertEqual(try engine.search(request, snapshot: next.search).allEntryIDs(),
                    try engine.search(request, snapshot: reference.search).allEntryIDs())
            }
        }
    }

    func testMixedPageFragmentsReleaseOldPagesAndKeepSearchAndFourSorts() throws {
        let (tree, legacy) = try fixture(6000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shared-pages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try IndexWriter(directory: directory)
        let identities = try EntryIdentities(pages: legacy.pages, entries: tree.entries)
        let original = try XCTUnwrap(writer.commitMapped(pages: legacy.pages, identities: identities, root: tree.root,
            coverage: tree.coverage, token: writer.nextToken(), startedAt: Date(), recovery: nil).mappedSnapshot)
        let base = original.pages[0]
        var kept = Array(base.paths.enumerated().filter { $0.offset % 10 != 0 }.map(\.element))
        let fresh = "/fixture/item-000001-new.txt"
        kept.append(fresh); kept.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let entry = base.entries[0]
        var first: FilePage? = try FilePage(paths: kept, entries: Array(repeating: entry, count: kept.count), borrowing: [base])
        let fragments = try XCTUnwrap(first!.search.fragments)
        XCTAssertTrue(fragments.sources.contains { $0 === base.search })
        XCTAssertLessThan(first!.paths.storedPathBytes, kept.count * 5)
        weak var retiredPage = first
        weak var retiredSearch = first!.search
        kept.remove(at: 17); kept.append("/fixture/item-000001-newer.txt")
        kept.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let second = try FilePage(paths: kept, entries: Array(repeating: entry, count: kept.count), borrowing: [first!])
        first = nil
        XCTAssertNil(retiredPage)
        XCTAssertNil(retiredSearch, "Neither new parent storage nor search fragments may retain the old composite owner")
        let reference = try FilePage(paths: kept, entries: Array(repeating: entry, count: kept.count))
        let oldTail = original.pages[1], tailPaths = Array(oldTail.paths.dropLast())
        let tail = try FilePage(paths: tailPaths, entries: Array(oldTail.entries.dropLast()), borrowing: [oldTail])
        let plainTail = try FilePage(paths: tailPaths, entries: Array(oldTail.entries.dropLast()))
        XCTAssertNil(second.paths.baseRange); XCTAssertNil(tail.paths.baseRange)
        XCTAssertNotNil(second.paths.parentRankBase)
        XCTAssertGreaterThan(kept.count + tailPaths.count, 4096, "Exercise mixed-base rank sorting without any contiguous base page")
        XCTAssertEqual(second.search.archiveColumns(), reference.search.archiveColumns())
        XCTAssertEqual(second.paths.map { Data($0.utf8) }, kept.map { Data($0.utf8) })
        for row in kept.indices {
            let bytes = Array(kept[row].utf8)
            XCTAssertEqual(bytes.withUnsafeBufferPointer { second.paths.compare(at: row, utf8: $0) }, 0)
            XCTAssertEqual(second.paths.compareParent(at: row, to: reference.paths, row: row), 0)
        }
        func snapshot(_ page: FilePage) -> PagedFileIndexSnapshot {
            PagedFileIndexSnapshot(manifest: original.manifest, pages: [page, page === second ? tail : plainTail], memoryUpdate: original.memoryUpdate)
        }
        for query in ["", "*new*.txt", "*file*", "*张三*", "no-match"] {
            for sort in BrowseSort.allCases {
                for ascending in [true, false] {
                    func result(_ page: FilePage) throws -> BrowseResult {
                        try BrowseResult(snapshot: snapshot(page), status: ResidentStatus(), query: query, sort: sort,
                            ascending: ascending, selection: nil, cancellation: CancellationToken())
                    }
                    let actual = try result(second), expected = try result(reference)
                    XCTAssertEqual(actual.rows, expected.rows)
                    for offset in stride(from: 0, to: actual.rows.count, by: 397) {
                        XCTAssertEqual(try actual.hits(offset: offset, count: 397).map(\.path),
                            try expected.hits(offset: offset, count: 397).map(\.path))
                    }
                }
            }
        }
    }

    private func source(paths: [String], root: String = "/fixture") throws -> ScannedIndex {
        let rows = Dictionary(uniqueKeysWithValues: paths.enumerated().map { (Data($0.element.utf8), UInt32($0.offset)) })
        let parentPaths = Set(paths.map { Data(($0 as NSString).deletingLastPathComponent.utf8) })
        var names = SnapshotBuilder(), parents: [UInt32] = [], metadata: [EntryMetadata] = []
        for (row, path) in paths.enumerated() {
            let bytes = Array(path.utf8), slash = try XCTUnwrap(bytes.lastIndex(of: 47))
            let parent = Data(bytes[..<slash]), name = String(decoding: bytes[(slash + 1)...], as: UTF8.self)
            let directory = parentPaths.contains(Data(path.utf8))
            try names.append(name: name, kind: directory ? 1 : 3)
            if parent == Data((root == "/" ? "" : root).utf8) { parents.append(.max) }
            else { parents.append(try XCTUnwrap(rows[parent])) }
            metadata.append(EntryMetadata(device: 1, inode: UInt64(row + 1), size: UInt64(row % 37),
                modificationSeconds: Int64(row % 19), modificationNanoseconds: UInt32(row % 7), mode: directory ? 0o40755 : 0o100644))
        }
        return ScannedIndex(root: root, startedAt: Date(), completedAt: Date(), coverage: ScanCoverage(),
            search: names.finish(), parents: parents, metadata: metadata)
    }

    private func paths(_ scan: ScannedIndex) throws -> BasePathColumns {
        try BasePathColumns(root: scan.root,
            validated: ValidatedCanonicalPathColumns.validate(search: scan.search, parents: ImmutableColumn(scan.parents)))
    }

    private func fixture(_ files: Int = 8300) throws -> (IncrementalTree, PagedFileIndexSnapshot) {
        var list = ["/fixture/foo", "/fixture/foo.txt", "/fixture/foo/child", "/fixture/foo/child/item2",
                    "/fixture/foo/child/item10", "/fixture/foo/child/File2.txt", "/fixture/foo/child/Café.txt",
                    "/fixture/foo0", "/fixture/folder", "/fixture/folder/File2.txt",
                    "/fixture/folder/file02.txt", "/fixture/folder/file10.txt", "/fixture/folder/Cafe\u{301}.txt",
                    "/fixture/目录", "/fixture/目录/File2.txt", "/fixture/目录/\u{301}leading.txt", "/fixture/目录/张三.txt"]
        for row in 0..<files { list.append("/fixture/item-" + String(format: "%06d", row)) }
        list.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let scan = try source(paths: list), data = Segment.encode(scan)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let manifest = IndexManifest(formatVersion: 1, token: scan.search.token, root: scan.root,
            startedAt: scan.startedAt, completedAt: scan.completedAt, entryCount: list.count,
            coverage: scan.coverage, segment: "mapped-test", segmentBytes: data.count, normalization: "NFC-lowercase-NFC-v1")
        let mapping = try ReadOnlyMapping(url: file, expectedBytes: data.count)
        let decoded = try Segment.decodeView(mapping.bytes, manifest: manifest)
        let tree = try IncrementalTree(decoded: decoded, storage: "/unused")
        let base = try BasePathColumns(root: scan.root,
            validated: ValidatedCanonicalPathColumns.validate(search: decoded.search, parents: ImmutableColumn(scan.parents)))
        let pages = try PagedFileIndexSnapshot.basePages(base, lineage: tree.entries.lineage, recordPage: tree.entries.recordPage)
        return (tree, PagedFileIndexSnapshot(manifest: manifest, pages: pages,
            memoryUpdate: MemoryUpdateReport(pages: pages.count, reusedPages: pages.count, rebuiltRows: 0, rebuiltSearchRows: 0)))
    }

    func testAddressLookupMatchesExactBytesAcrossMappedOwnedAndMixedPages() throws {
        let (_, mapped) = try fixture()
        XCTAssertGreaterThan(mapped.pages.count, 2)
        let owned = mapped.pages.map { page in
            FilePage(paths: Array(page.paths), entries: Array(page.entries), search: page.search)
        }
        var mixed = mapped.pages; mixed[1] = owned[1]
        var expected: [Data: UInt64] = [:], probes = ["", "/", "/fixture", "/fixture/", "/fixture//", "\0", "/zzz"]
        for (page, value) in mapped.pages.enumerated() {
            for row in value.paths.indices {
                let path = value.paths[row]
                expected[Data(path.utf8)] = UInt64(page) << 32 | UInt64(row)
                probes += [path, path + "/missing", String(path.dropLast()),
                    path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
            }
        }
        for pages in [mapped.pages, owned, mixed] {
            let snapshot = PagedFileIndexSnapshot(manifest: mapped.manifest, pages: pages, memoryUpdate: mapped.memoryUpdate)
            for path in probes {
                XCTAssertEqual(snapshot.address(atPath: path), expected[Data(path.utf8)], path)
            }
        }
    }

    func testCanonicalProofRejectsDFSOrderAndPreservesVirtualSlashOrdering() throws {
        let ordered = ["/foo", "/foo-", "/foo.", "/foo.txt", "/foo/child", "/foo/child.ext",
                       "/foo/child/item", "/foo0", "/é", "/é/文"]
        let scan = try source(paths: ordered, root: "/"), base = try paths(scan)
        XCTAssertEqual((0..<base.count).map { Data(base.path(at: $0).utf8) }, ordered.map { Data($0.utf8) })
        let wrong = try source(paths: ["/foo", "/foo/child", "/foo.txt"], root: "/")
        XCTAssertThrowsError(try paths(wrong), "directory DFS is not canonical full-path order")
        for row in 0..<ordered.count - 1 {
            var shuffled = ordered
            shuffled.swapAt(row, row + 1)
            XCTAssertThrowsError(try paths(source(paths: shuffled, root: "/")))
        }
        XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: scan.search, parents: ImmutableColumn(Array(scan.parents.dropLast()))))
        var cycle = scan.parents; cycle[0] = 0
        XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: scan.search, parents: ImmutableColumn(cycle)))
        var future = scan.parents; future[0] = .max - 1
        XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: scan.search, parents: ImmutableColumn(future)))
        for bad in ["", ".", "..", "a/b"] {
            var builder = SnapshotBuilder(); try builder.append(name: bad)
            XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: builder.finish(), parents: ImmutableColumn([.max])))
        }
        var duplicates = SnapshotBuilder(); try duplicates.append(name: "a"); try duplicates.append(name: "a")
        XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: duplicates.finish(), parents: ImmutableColumn([.max, .max])))
    }

    func testCanonicalBorrowUsesSlicedColumnsAndRetainsTheirOwners() throws {
        let expected = ["a", "a-", "a.", "a0", "é", "文"]
        var retained: BasePathColumns?
        do {
            var builder = SnapshotBuilder()
            try builder.append(name: "zz-outside-leading", kind: 3)
            for name in expected { try builder.append(name: name, kind: 3) }
            try builder.append(name: "a-outside-trailing", kind: 3)
            let slice = try builder.finish().slicing(rows: 1..<expected.count + 1)
            // Both rows and name arena offsets are nonzero in the owning columns.
            let paddedParents = ImmutableColumn([UInt32(0)] + Array(repeating: UInt32.max, count: expected.count) + [0])
            let parents = paddedParents.slice(1..<expected.count + 1)
            retained = try BasePathColumns(root: "/fixture", validated:
                ValidatedCanonicalPathColumns.validate(search: slice, parents: parents))
        }
        let base = try XCTUnwrap(retained)
        XCTAssertEqual((0..<base.count).map { base.path(at: $0) }, expected.map { "/fixture/" + $0 })
        XCTAssertEqual(base.search.columns.originalOffsets.first, UInt32("zz-outside-leading".utf8.count))
    }

    func testCanonicalBorrowMatchesIndependentDeepInterleavedPathOrder() throws {
        var path = "/fixture/a", list: [String] = []
        for _ in 0..<64 {
            list.append(path)
            for suffix in ["-", ".", "0", "文"] { list.append(path + suffix) }
            path += "/d"
        }
        list.append(path)
        list.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let base = try paths(source(paths: list))
        XCTAssertEqual((0..<base.count).map { Data(base.path(at: $0).utf8) }, list.map { Data($0.utf8) })
        // Perturb order across ancestor-stack transitions as well as siblings.
        for row in stride(from: 0, to: list.count - 1, by: 11) {
            var broken = list
            broken.swapAt(row, row + 1)
            XCTAssertThrowsError(try paths(source(paths: broken)))
        }
    }

    func testMalformedUTF8CannotBecomeAReplacementCharacterPath() throws {
        let malformed: [[UInt8]] = [[0xc0, 0x80], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80], [0xe2, 0x82], [0x80]]
        for bytes in malformed {
            let offsets = ImmutableColumn([UInt32(0), UInt32(bytes.count)])
            let names = try IndexSnapshot.validatedColumns(originalBytes: ImmutableColumn(bytes), originalOffsets: offsets,
                keys: ImmutableColumn(bytes), offsets: offsets, kinds: ImmutableColumn([3]), token: SnapshotToken())
            XCTAssertThrowsError(try ValidatedCanonicalPathColumns.validate(search: names, parents: ImmutableColumn([.max])))
        }
    }

    func testMappedAndMixedPathComparisonsMatchEveryBytePrefix() throws {
        let strings = ["/e\u{301}", "/e\u{301}/one", "/foo", "/foo.txt", "/foo/one", "/é", "/é/two", "/目录", "/目录/\u{301}file"]
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let base = try paths(source(paths: strings, root: "/"))
        let all = try PagePaths(base: base, rows: 0..<base.count, names: base.search)
        let middleNames = try base.search.slicing(rows: 1..<base.count - 1)
        let middle = try PagePaths(base: base, rows: 1..<base.count - 1, names: middleNames)
        let owned = PagePaths(strings, names: base.search)
        let otherBase = try paths(source(paths: strings, root: "/"))
        let other = try PagePaths(base: otherBase, rows: 0..<base.count, names: otherBase.search)
        XCTAssertEqual(all.storedPathBytes, 0)
        XCTAssertTrue(all.usesBaseColumns)
        XCTAssertEqual(Array(middle).map { Data($0.utf8) }, strings[1..<strings.count - 1].map { Data($0.utf8) })
        let targets = strings.flatMap { value -> [[UInt8]] in
            let bytes = Array(value.utf8)
            return (0...bytes.count).map { Array(bytes.prefix($0)) }
        } + [[0], [255], [47, 255]]
        for row in strings.indices {
            let expected = Array(strings[row].utf8)
            for target in targets {
                let order = expected == target ? 0 : expected.lexicographicallyPrecedes(target) ? -1 : 1
                XCTAssertEqual(target.withUnsafeBufferPointer { all.compare(at: row, utf8: $0) }.signum(), order)
            }
            for second in strings.indices {
                let a = Array(owned.parent(at: row).utf8), b = Array(owned.parent(at: second).utf8)
                let order = a == b ? 0 : a.lexicographicallyPrecedes(b) ? -1 : 1
                for pair in [(all, all), (all, owned), (owned, all), (all, other)] {
                    XCTAssertEqual(pair.0.compareParent(at: row, to: pair.1, row: second).signum(), order)
                }
            }
        }
        XCTAssertTrue(all.sharesParentLayout(with: all.reusingParents(names: base.search)))
        XCTAssertFalse(all.sharesParentLayout(with: other))
        let movedBase = try BasePathColumns(root: "/new", validated: base.validated)
        let moved = try PagePaths(base: movedBase, rows: 0..<base.count, names: base.search)
        XCTAssertFalse(all.sharesParentLayout(with: moved))
        XCTAssertEqual(moved[0], "/new" + strings[0])
    }

    func testDeepPathsUseIterativeValidationAndComparison() throws {
        let depth = 2048
        var builder = SnapshotBuilder()
        for _ in 0..<depth { try builder.append(name: "d", kind: 1) }
        let parents = [UInt32.max] + (0..<depth - 1).map(UInt32.init)
        let validated = try ValidatedCanonicalPathColumns.validate(search: builder.finish(), parents: ImmutableColumn(parents))
        let base = try BasePathColumns(root: "/r", validated: validated)
        let last = try PagePaths(base: base, rows: depth - 1..<depth, names: base.search.slicing(rows: depth - 1..<depth))
        let expected = "/r" + String(repeating: "/d", count: depth)
        XCTAssertEqual(last[0], expected)
        XCTAssertEqual(Array(expected.utf8).withUnsafeBufferPointer { last.compare(at: 0, utf8: $0) }, 0)
        XCTAssertThrowsError(try BasePathColumns(root: "relative", validated: validated))
        XCTAssertThrowsError(try BasePathColumns(root: "/a/../b", validated: validated))
    }

    func testBasePagesUseNoPerRowPathOrAddressStorageAndSortLikeOwnedPages() throws {
        let (tree, snapshot) = try fixture()
        XCTAssertNotNil(snapshot.canonicalBaseForPathSort)
        XCTAssertEqual(snapshot.pages.count, (snapshot.count + 4095) / 4096)
        for page in snapshot.pages {
            XCTAssertTrue(page.paths.usesBaseColumns)
            XCTAssertEqual(page.paths.storedPathBytes, 0)
            XCTAssertEqual(page.entries.storedAddressCount, 0)
            XCTAssertEqual(page.entries.ownedRecordCount, 0)
            XCTAssertLessThanOrEqual(page.entries.recordPages.count, 17)
            XCTAssertTrue(page.search.hasMappedNames)
        }
        try PagedSnapshotTests().assertMatches(snapshot, tree: tree)
        let owned = try PagedFileIndexSnapshot.initial(manifest: snapshot.manifest, tree: tree)
        for sort in BrowseSort.allCases {
            for ascending in [true, false] {
                for query in ["", "*file*.txt", "*张三*", "*item*7*", "missing"] {
                    let mappedResult = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: query, sort: sort,
                        ascending: ascending, selection: nil, cancellation: CancellationToken())
                    let ownedResult = try BrowseResult(snapshot: owned, status: ResidentStatus(), query: query, sort: sort,
                        ascending: ascending, selection: nil, cancellation: CancellationToken())
                    XCTAssertEqual(mappedResult.rows, ownedResult.rows)
                    for first in stride(from: 0, to: mappedResult.rows.count, by: 397) {
                        let actual = try mappedResult.hits(offset: first, count: 397), expected = try ownedResult.hits(offset: first, count: 397)
                        XCTAssertEqual(actual.map { Data($0.path.utf8) }, expected.map { Data($0.path.utf8) })
                        XCTAssertEqual(actual.map(\.size), expected.map(\.size))
                    }
                }
            }
        }
    }

    func testPathSortProofRejectsMixedBasesAndCopiedSearchColumns() throws {
        let (_, snapshot) = try fixture()
        let base = try XCTUnwrap(snapshot.canonicalBaseForPathSort)
        let foreign = try BasePathColumns(root: base.root, validated: base.validated)
        var mixed = snapshot.pages
        mixed[0] = try FilePage(base: foreign, rows: 0..<4096, entries: mixed[0].entries)
        let mixedSnapshot = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: mixed, memoryUpdate: snapshot.memoryUpdate)
        XCTAssertNil(mixedSnapshot.canonicalBaseForPathSort)
        var copied = snapshot.pages
        copied[0] = try FilePage(paths: copied[0].paths, entries: copied[0].entries, reusing: copied[0], changedKinds: true)
        let copiedSnapshot = PagedFileIndexSnapshot(manifest: snapshot.manifest, pages: copied, memoryUpdate: snapshot.memoryUpdate)
        XCTAssertNil(copiedSnapshot.canonicalBaseForPathSort)
        // The fallback must preserve all addresses and stable ties, even though
        // these equal-content pages cannot use the shared-base proof.
        for ascending in [true, false] {
            let expected = try BrowseResult(snapshot: snapshot, status: ResidentStatus(), query: "", sort: .path,
                ascending: ascending, selection: nil, cancellation: CancellationToken())
            for fallback in [mixedSnapshot, copiedSnapshot] {
                let result = try BrowseResult(snapshot: fallback, status: ResidentStatus(), query: "", sort: .path,
                    ascending: ascending, selection: nil, cancellation: CancellationToken())
                XCTAssertEqual(result.rows, expected.rows)
            }
        }
    }

    func testMixedChangeOrdinalsAcrossMappedPagesMatchIndependentFullPacking() throws {
        let (tree, snapshot) = try fixture()
        var next = tree
        for row in 0..<snapshot.count {
            let path = snapshot.path(at: row), old = try XCTUnwrap(tree.entries[path]), m = old.metadata
            guard !m.isDirectory else { continue }
            if row % 23 == 0 { next.entries[path] = nil }
            else if row % 7 == 0 {
                next.entries[path] = TreeEntry(kind: old.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
                    size: m.size + 99, modificationSeconds: 321, modificationNanoseconds: 7, mode: m.mode))
            }
            if row % 31 == 0 { next.entries[path + ".新增"] = old }
        }
        try next.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/folder.moved")
        let changes = Array(DeltaSegment.changes(from: tree, to: next).reversed())
        let manifest = IndexManifest(formatVersion: 1, token: SnapshotToken(), root: tree.root,
            startedAt: Date(), completedAt: Date(), entryCount: next.entries.count, coverage: next.coverage,
            segment: "unused", segmentBytes: 0, normalization: snapshot.manifest.normalization)
        // Both the shared resident path and independent materialized fallback
        // must consume every ordinal exactly once despite unsorted page groups.
        for shared in [Optional(next.entries), nil] {
            let candidate = try snapshot.applying(changes, root: tree.root, entries: shared)
            let updated = PagedFileIndexSnapshot(manifest: manifest, pages: candidate.pages, memoryUpdate: candidate.report)
            try PagedSnapshotTests().assertMatches(updated, tree: next)
        }
        try PagedSnapshotTests().assertMatches(snapshot, tree: tree)
        XCTAssertThrowsError(try snapshot.applying([DeltaChange(relativePath: "missing", entry: tree.entries[snapshot.path(at: 0)])],
            root: tree.root, entries: next.entries))
    }

    func testMetadataRebindAndMovedDirectoriesKeepOldQueriesAndInvalidateLayouts() throws {
        let (tree, original) = try fixture()
        var changed = tree
        let path = original.path(at: 4096), before = try XCTUnwrap(changed.entries[path]), m = before.metadata
        changed.entries[path] = TreeEntry(kind: before.kind, metadata: EntryMetadata(device: m.device, inode: m.inode,
            size: 99999, modificationSeconds: 99, modificationNanoseconds: 0, mode: m.mode))
        let updated = try PagedSnapshotTests().update(original, from: tree, to: changed)
        XCTAssertNotNil(updated.canonicalBaseForPathSort)
        for index in original.pages.indices {
            XCTAssertTrue(original.pages[index].paths.sharesParentLayout(with: updated.pages[index].paths))
            XCTAssertEqual(updated.pages[index].entries.storedAddressCount, 0)
        }
        XCTAssertEqual(original.metadata(at: 4096).size, m.size)
        XCTAssertEqual(updated.metadata(at: 4096).size, 99999)
        let oldResult = try BrowseResult(snapshot: original, status: ResidentStatus(), query: "*", sort: .path,
            ascending: true, selection: nil, cancellation: CancellationToken())
        let metadataResult = try BrowseResult(snapshot: updated, status: ResidentStatus(), query: "*", sort: .path,
            ascending: true, selection: nil, cancellation: CancellationToken(), previous: oldResult)
        XCTAssertEqual(metadataResult.reuse, .identical)
        let metadataTree = changed
        try changed.entries.moveSubtree(from: "/fixture/folder", to: "/fixture/renamed")
        let moved = try PagedSnapshotTests().update(updated, from: metadataTree, to: changed)
        XCTAssertNil(moved.canonicalBaseForPathSort)
        XCTAssertTrue(original.pages[0].paths.contains("/fixture/folder/File2.txt"))
        XCTAssertNotNil(moved.address(atPath: "/fixture/renamed/File2.txt"))
        XCTAssertNil(moved.address(atPath: "/fixture/folder/File2.txt"))
        XCTAssertTrue(moved.pages.contains { $0.paths.usesBaseColumns })
        XCTAssertTrue(moved.pages.contains { !$0.paths.usesBaseColumns })
        let expected = try PagedFileIndexSnapshot.initial(manifest: moved.manifest, tree: changed)
        for sort in BrowseSort.allCases {
            for ascending in [true, false] {
                let mixed = try BrowseResult(snapshot: moved, status: ResidentStatus(), query: "", sort: sort,
                    ascending: ascending, selection: nil, cancellation: CancellationToken(), previous: metadataResult)
                let fresh = try BrowseResult(snapshot: expected, status: ResidentStatus(), query: "", sort: sort,
                    ascending: ascending, selection: nil, cancellation: CancellationToken())
                XCTAssertEqual(mixed.rows.map { Data(moved.pages[Int($0 >> 32)].paths[Int($0 & 0xffffffff)].utf8) },
                               fresh.rows.map { Data(expected.pages[Int($0 >> 32)].paths[Int($0 & 0xffffffff)].utf8) })
            }
        }
        try PagedSnapshotTests().assertMatches(moved, tree: changed)
    }
}
