import XCTest
import Foundation
import SearchCore
@testable import FileIndex
@testable import AnyFileApp

private final class BrowserService {
    struct Plan {
        var count = 800
        var ready = true
        var selected: Int? = nil
        var blockedOffset: Int? = nil
        var error: String? = nil
        var token: SnapshotToken? = nil
        var storageRevision: UUID? = nil
        var elapsedMs: Double = 100
    }
    private struct Job { let id = UUID(); let revision: Int; let client: UUID; let query: String }
    private let lock = NSLock()
    private var plans: [Plan]
    private var jobs: [UUID: Job] = [:]
    private var revisions: [UUID: Int] = [:]
    private var offsets: [Int: Set<Int>] = [:]
    private var started = 0
    private var requests: [Int: LiveRequest] = [:]
    private var predecessorAccepted: [Int: Bool] = [:]
    let identitySession = UUID()
    init(_ plans: [Plan]) { self.plans = plans }
    func change(_ revision: Int, _ body: (inout Plan) -> Void) { lock.lock(); defer { lock.unlock() }; body(&plans[revision - 1]) }
    func requested(_ revision: Int, offset: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return offsets[revision]?.contains(offset) == true }
    func contains(_ client: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return jobs[client] != nil }
    func startedRequest(_ revision: Int) -> LiveRequest? { lock.lock(); defer { lock.unlock() }; return requests[revision] }
    func reused(_ revision: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return predecessorAccepted[revision] == true }
    func call(_ request: LiveRequest, _ directory: URL) throws -> LiveResponse {
        lock.lock(); defer { lock.unlock() }
        let client = try XCTUnwrap(request.client)
        if request.operation == "cancel" { jobs[client] = nil; return LiveResponse(resultState: "cancelled") }
        if request.operation == "browse" {
            started += 1
            requests[started] = request
            guard started <= plans.count else { return LiveResponse(error: "unexpected browse restart") }
            predecessorAccepted[started] = request.resultID.map { id in jobs.values.contains { $0.id == id } } ?? false
            let job = Job(revision: started, client: client, query: request.query ?? "")
            jobs[client] = job; revisions[client] = started
            return LiveResponse(resultID: job.id, resultState: "building")
        }
        guard let job = jobs[client], job.id == request.resultID else { return LiveResponse(resultState: "expired") }
        let offset = request.offset ?? 0, plan = plans[job.revision - 1]
        offsets[job.revision, default: []].insert(offset)
        if let error = plan.error { return LiveResponse(error: error) }
        if !plan.ready || plan.blockedOffset == offset { return LiveResponse(resultID: job.id, resultState: "building") }
        let end = min(plan.count, offset + (request.pageSize ?? 256))
        let hits = (min(offset, end)..<end).map { row in
            LiveHit(rank: 0, path: "/fixture/\(job.query)-v\(job.revision)-\(row)",
                identity: StableEntryID(session: identitySession, value: UInt64(row + 1)), parentIdentity: nil,
                size: UInt64(row), modificationSeconds: 1, isDirectory: false)
        }
        var status = ResidentStatus()
        status.identitySession = identitySession
        status.storageRevision = plan.storageRevision
        status.manifest = IndexManifest(formatVersion: 1, token: plan.token ?? SnapshotToken(generation: UInt64(job.revision)),
            root: "/fixture", startedAt: Date(), completedAt: Date(), entryCount: plan.count, coverage: ScanCoverage(),
            segment: "fixture", segmentBytes: 40, normalization: "fixture")
        return LiveResponse(status: status, total: plan.count, hits: hits, resultID: job.id,
            resultState: "ready", offset: offset, elapsedMs: plan.elapsedMs, selectedRow: plan.selected)
    }
}

final class ResultBrowserTests: XCTestCase {
    func testLiveRefreshCooldownTracksActualRefreshCostWhileUserTimingStaysFixed() throws {
        let service = BrowserService([.init(count: 4, elapsedMs: 12),
            .init(count: 5, elapsedMs: 500), .init(count: 6, elapsedMs: 8)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        browser.begin(directory: directory, query: "file", sort: nil, ascending: true, selection: nil)
        try waitFor { browser.hasResult }
        XCTAssertEqual(browser.liveRefreshDelay, 0.1)
        XCTAssertEqual(browser.searchElapsedMs, 12)
        browser.begin(directory: directory, query: "file", sort: nil, ascending: true, selection: nil, preservingResults: true)
        try waitFor { browser.total == 5 && !browser.isBuilding }
        XCTAssertEqual(browser.liveRefreshDelay, 1)
        XCTAssertEqual(browser.searchElapsedMs, 12)
        browser.begin(directory: directory, query: "file", sort: nil, ascending: true, selection: nil, preservingResults: true)
        try waitFor { browser.total == 6 && !browser.isBuilding }
        XCTAssertEqual(browser.liveRefreshDelay, 0.1)
        XCTAssertEqual(browser.searchElapsedMs, 12)
    }

    func testLiveRefreshCooldownForSlowAndFastExplicitSorts() throws {
        let service = BrowserService([.init(count: 4, elapsedMs: 3000), .init(count: 5, elapsedMs: 5)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        browser.begin(directory: directory, query: "file", sort: .name, ascending: true, selection: nil)
        try waitFor { browser.hasResult }
        XCTAssertEqual(browser.liveRefreshDelay, 2)
        browser.begin(directory: directory, query: "file", sort: .name, ascending: true,
            selection: nil, preservingResults: true)
        try waitFor { browser.total == 5 && !browser.isBuilding }
        XCTAssertEqual(browser.liveRefreshDelay, 0.25)
        XCTAssertEqual(browser.searchElapsedMs, 3000)
    }

    func testQuittingClientDrainsCancellationBeforeDisconnectingFromAgent() throws {
        let service = BrowserService([.init(count: 800)])
        let browser = ResultBrowser(call: service.call)
        start(browser); try waitFor { browser.hasResult }
        let client = browser.client
        XCTAssertTrue(service.contains(client))
        browser.invalidate()
        let done = expectation(description: "transport drained")
        browser.whenTransportDrained {
            XCTAssertFalse(service.contains(client), "a closed UI must not pin results in the background indexer")
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }
    func testSearchTimingStaysFixedAcrossLiveRefreshesUntilUserSearchesOrSorts() throws {
        let service = BrowserService([.init(count: 800, elapsedMs: 12.5),
            .init(count: 801, ready: false, elapsedMs: 80), .init(error: "temporary", elapsedMs: 90),
            .init(count: 802, elapsedMs: 50), .init(elapsedMs: 9),
            .init(elapsedMs: 17), .init(elapsedMs: 4)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        var actualTimes: [Double?] = []
        browser.onReady = { actualTimes.append($0.elapsedMs) }
        start(browser); try waitFor { browser.hasResult }
        XCTAssertEqual(browser.searchElapsedMs, 12.5)
        start(browser, preserve: true)
        try waitFor { service.requested(2, offset: 0) }
        XCTAssertEqual(browser.searchElapsedMs, 12.5)
        service.change(2) { $0.ready = true }
        try waitFor { !browser.isBuilding }
        XCTAssertEqual(browser.total, 801, "live results must still update")
        XCTAssertEqual(browser.searchElapsedMs, 12.5)
        XCTAssertNil(browser.hit(at: 700))
        try waitFor { browser.hit(at: 700) != nil }
        XCTAssertEqual(browser.searchElapsedMs, 12.5, "paging must not change the timing")
        var failed = false
        browser.onError = { _ in failed = true }
        start(browser, preserve: true); try waitFor { failed }
        XCTAssertEqual(browser.searchElapsedMs, 12.5)
        start(browser, preserve: true); try waitFor { !browser.isBuilding }
        XCTAssertEqual(browser.total, 802)
        XCTAssertEqual(browser.searchElapsedMs, 12.5)
        start(browser) // Explicitly repeating the same query measures it anew.
        XCTAssertNil(browser.searchElapsedMs)
        try waitFor { browser.hasResult }
        XCTAssertEqual(browser.searchElapsedMs, 9)
        browser.begin(directory: directory, query: "file", sort: .size, ascending: true, selection: nil)
        try waitFor { !browser.isBuilding }
        XCTAssertEqual(browser.searchElapsedMs, 17)
        start(browser, query: "other", preserve: true)
        try waitFor { !browser.isBuilding }
        XCTAssertEqual(browser.searchElapsedMs, 4, "a different query cannot inherit the old timing")
        XCTAssertEqual(actualTimes, [12.5, 80, 50, 9, 17, 4], "keep raw backend timings intact")
        browser.invalidate()
        XCTAssertNil(browser.searchElapsedMs)
    }

    func testNoColumnSortIsSentAsIndexOrderUntilAHeaderIsSelected() throws {
        let service = BrowserService([.init(), .init()])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        browser.begin(directory: URL(fileURLWithPath: "/fixture"), query: "file", sort: nil,
            ascending: true, selection: nil)
        try waitFor { browser.hasResult }
        XCTAssertEqual(service.startedRequest(1)?.sort, "index")
        browser.begin(directory: URL(fileURLWithPath: "/fixture"), query: "file", sort: .name,
            ascending: true, selection: nil)
        try waitFor { service.startedRequest(2) != nil && browser.hasResult }
        XCTAssertEqual(service.startedRequest(2)?.sort, "name")
    }

    func testBurstRetiresQueuedQueriesBeforeTheyReachTransport() throws {
        let service = BrowserService([.init(count: 1), .init(count: 1)])
        let entered = expectation(description: "first browse entered transport")
        let release = DispatchSemaphore(value: 0), lock = NSLock()
        var submitted: [String] = []
        let browser = ResultBrowser(call: { request, directory in
            if request.operation == "browse" {
                lock.lock(); submitted.append(request.query ?? ""); let first = submitted.count == 1; lock.unlock()
                if first {
                    entered.fulfill()
                    guard release.wait(timeout: .now() + 5) == .success else {
                        throw SearchError.invalidRequest("test transport gate timeout")
                    }
                }
            }
            return try service.call(request, directory)
        })
        defer { release.signal(); browser.invalidate() }
        var published: [String] = []
        browser.onReady = { [weak browser] _ in published.append(browser?.hit(at: 0)?.path ?? "missing") }
        start(browser, query: "blocked")
        wait(for: [entered], timeout: 2)
        for index in 0..<500 { start(browser, query: "latest-\(index)") }
        release.signal()
        try waitFor { browser.hasResult }
        lock.lock(); let actual = submitted; lock.unlock()
        XCTAssertEqual(actual, ["blocked", "latest-499"])
        XCTAssertEqual(published, ["/fixture/latest-499-v2-0"])
    }

    func testBuildingPollBackoffIsBoundedAndResetsAfterReadyPage() throws {
        let service = BrowserService([.init(ready: false)])
        var delays: [TimeInterval] = [], callbacks: [DispatchWorkItem] = []
        let browser = ResultBrowser(call: service.call, retry: { delay, work in
            delays.append(delay); callbacks.append(work)
        })
        defer { browser.invalidate() }
        start(browser)
        let expected: [TimeInterval] = [0.002, 0.004, 0.008, 0.016, 0.032, 0.06, 0.06, 0.06]
        for index in expected.indices {
            try waitFor { delays.count == index + 1 }
            XCTAssertEqual(delays[index], expected[index], accuracy: 0.000001)
            XCTAssertEqual(callbacks.count, 1, "one scheduled retry per unavailable page")
            if index < expected.count - 1 { callbacks.removeFirst().perform() }
        }
        service.change(1) { $0.ready = true }
        callbacks.removeFirst().perform()
        try waitFor { browser.hasResult }
        service.change(1) { $0.blockedOffset = 512 }
        XCTAssertNil(browser.hit(at: 650))
        try waitFor { delays.count == expected.count + 1 }
        XCTAssertEqual(delays.last!, 0.002, accuracy: 0.000001)
        browser.invalidate()
        callbacks.removeFirst().perform()
        XCTAssertFalse(browser.hasResult)
        XCTAssertFalse(browser.isBuilding)
        XCTAssertTrue(callbacks.isEmpty)
    }

    func testStorageReplacementRefreshesSameTokenWithoutClearingDisplayedRows() throws {
        let token = SnapshotToken(), first = UUID(), second = UUID()
        let service = BrowserService([.init(token: token, storageRevision: first),
            .init(ready: false, token: token, storageRevision: second)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        var status: ResidentStatus?
        browser.onReady = { status = $0.status }
        start(browser); try waitFor { browser.hasResult }
        let oldClient = browser.client, oldPath = browser.hit(at: 0)?.path
        var compacted = try XCTUnwrap(status)
        XCTAssertFalse(browser.needsRefresh(for: compacted))
        compacted.storageRevision = second
        XCTAssertEqual(compacted.manifest?.token, browser.snapshotToken)
        XCTAssertTrue(browser.needsRefresh(for: compacted))
        start(browser, preserve: true)
        try waitFor { service.requested(2, offset: 0) }
        XCTAssertTrue(browser.hasResult); XCTAssertEqual(browser.hit(at: 0)?.path, oldPath)
        XCTAssertTrue(service.contains(oldClient))
        service.change(2) { $0.ready = true }
        try waitFor { !browser.isBuilding && !service.contains(oldClient) }
        XCTAssertFalse(browser.needsRefresh(for: compacted))
    }

    private let directory = URL(fileURLWithPath: "/fixture/index")
    private func waitFor(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(predicate(), "Timed out", file: file, line: line)
    }
    private func start(_ browser: ResultBrowser, query: String = "file", preserve: Bool = false,
                       selection: StableEntryID? = nil, offset: Int = 0) {
        browser.begin(directory: directory, query: query, sort: .name, ascending: true,
                      selection: selection, preservingResults: preserve, viewportOffset: offset)
    }

    func testRefreshKeepsOldRowsPageableUntilVisibleReplacementPagesAreReady() throws {
        let service = BrowserService([.init(), .init(count: 801, ready: false, selected: 701, blockedOffset: 512)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        let oldClient = browser.client
        browser.showRows(NSRange(location: 650, length: 24))
        try waitFor { browser.hit(at: 650) != nil }
        var resets: [Int] = [], committedHit: String?
        browser.onReset = { resets.append(browser.total); committedHit = browser.hit(at: 650)?.path }
        start(browser, preserve: true, selection: StableEntryID(session: service.identitySession, value: 701), offset: -50)
        try waitFor { service.requested(2, offset: 0) }
        XCTAssertTrue(resets.isEmpty); XCTAssertEqual(browser.total, 800)
        XCTAssertEqual(browser.hit(at: 650)?.path, "/fixture/file-v1-650")
        XCTAssertTrue(service.contains(oldClient))
        // The old lease is still usable, including pages that were never cached.
        XCTAssertNil(browser.hit(at: 300))
        try waitFor { browser.hit(at: 300) != nil }
        XCTAssertEqual(browser.hit(at: 300)?.path, "/fixture/file-v1-300")
        service.change(2) { $0.ready = true }
        try waitFor { service.requested(2, offset: 512) }
        XCTAssertTrue(browser.isBuilding); XCTAssertTrue(resets.isEmpty)
        XCTAssertEqual(browser.total, 800, "page zero must not replace the visible rows prematurely")
        service.change(2) { $0.blockedOffset = nil }
        try waitFor { !browser.isBuilding }
        XCTAssertEqual(resets, [801]); XCTAssertEqual(committedHit, "/fixture/file-v2-650")
        XCTAssertEqual(browser.hit(at: 701)?.path, "/fixture/file-v2-701")
        try waitFor { !service.contains(oldClient) }
    }

    func testFailedRefreshKeepsLastSuccessfulResult() throws {
        let service = BrowserService([.init(count: 2), .init(error: "temporary error"), .init(count: 3, elapsedMs: 5)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        var reset = false, error: String?
        browser.onReset = { reset = true }; browser.onError = { error = $0 }
        start(browser, preserve: true)
        try waitFor { error != nil }
        XCTAssertFalse(reset); XCTAssertFalse(browser.isBuilding); XCTAssertTrue(browser.hasResult)
        XCTAssertEqual(browser.total, 2); XCTAssertEqual(browser.hit(at: 1)?.path, "/fixture/file-v1-1")
        XCTAssertEqual(browser.liveRefreshDelay, 2, "errors must not cause a fast retry loop")
        start(browser, preserve: true); try waitFor { browser.total == 3 && !browser.isBuilding }
        XCTAssertEqual(browser.liveRefreshDelay, 0.25, "successful recovery restores fast refresh")
    }

    func testChangedQueryCancelsRefreshAndCannotPublishItsLateCompletion() throws {
        let service = BrowserService([.init(count: 2), .init(ready: false), .init(count: 3)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        start(browser, preserve: true)
        try waitFor { service.requested(2, offset: 0) }
        var readyQueries: [String] = []
        browser.onReady = { _ in readyQueries.append(browser.query ?? "") }
        start(browser, query: "other", preserve: true)
        XCTAssertFalse(browser.hasResult); XCTAssertEqual(browser.total, 0)
        service.change(2) { $0.ready = true }
        try waitFor { browser.hasResult && !browser.isBuilding }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(readyQueries, ["other"]); XCTAssertEqual(browser.total, 3)
        XCTAssertEqual(browser.hit(at: 0)?.path, "/fixture/other-v3-0")
    }

    func testInteractionCanCancelPendingRefreshWithoutDiscardingDisplayedRows() throws {
        let service = BrowserService([.init(count: 2), .init(ready: false)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        var resets = 0
        browser.onReset = { resets += 1 }
        start(browser, preserve: true)
        try waitFor { service.requested(2, offset: 0) }
        browser.cancelRefresh()
        service.change(2) { $0.ready = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(resets, 0); XCTAssertFalse(browser.isBuilding)
        XCTAssertEqual(browser.total, 2); XCTAssertEqual(browser.hit(at: 0)?.path, "/fixture/file-v1-0")
    }

    func testEmptyReplacementIsPublishedOnlyAfterItIsReady() throws {
        let service = BrowserService([.init(count: 2), .init(count: 0, ready: false)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        var totals: [Int] = []
        browser.onReset = { totals.append(browser.total) }
        start(browser, preserve: true)
        try waitFor { service.requested(2, offset: 0) }
        XCTAssertEqual(browser.total, 2); XCTAssertTrue(totals.isEmpty)
        service.change(2) { $0.ready = true }
        try waitFor { !browser.isBuilding }
        XCTAssertTrue(browser.hasResult); XCTAssertEqual(totals, [0]); XCTAssertNil(browser.hit(at: 0))
    }

    func testTypingPassesOneLivePredecessorBeforeCancellingItsLease() throws {
        let service = BrowserService([.init(count: 800), .init(count: 12, ready: false), .init(count: 1)])
        let browser = ResultBrowser(call: service.call)
        defer { browser.invalidate() }
        start(browser); try waitFor { browser.hasResult }
        let previousClient = browser.client
        browser.prepareForQuery()
        browser.prepareForQuery() // More input during debounce keeps the same lease.
        XCTAssertFalse(browser.hasResult)
        XCTAssertTrue(service.contains(previousClient))
        start(browser, query: "file1")
        try waitFor { service.requested(2, offset: 0) }
        XCTAssertTrue(service.reused(2), "predecessor cancellation must follow browse submission")
        try waitFor { !service.contains(previousClient) }
        browser.prepareForQuery() // Cancels an unfinished refinement without accumulating leases.
        service.change(2) { $0.ready = true }
        start(browser, query: "file12")
        try waitFor { browser.hasResult && !browser.isBuilding }
        XCTAssertEqual(browser.hit(at: 0)?.path, "/fixture/file12-v3-0")
    }

    func testHeaderSortSubmitsCompletedLeaseBeforeCancellationInBothDirections() throws {
        for sort in BrowseSort.allCases {
            let service = BrowserService([.init(count: 800), .init(count: 800, ready: false, selected: 701),
                                          .init(count: 800, selected: 99)])
            let browser = ResultBrowser(call: service.call)
            defer { browser.invalidate() }
            browser.begin(directory: directory, query: "file", sort: sort, ascending: true, selection: nil)
            try waitFor { browser.hasResult }
            let originalClient = browser.client
            let selected = StableEntryID(session: service.identitySession, value: 78)
            // Header changes keep the completed result until begin() captures it.
            // Calling invalidate() first would cancel the lease and lose reuse.
            browser.begin(directory: directory, query: "file", sort: sort, ascending: false, selection: selected)
            try waitFor { service.requested(2, offset: 0) }
            XCTAssertTrue(service.reused(2))
            XCTAssertEqual(service.startedRequest(2)?.sort, sort.rawValue)
            XCTAssertEqual(service.startedRequest(2)?.ascending, false)
            XCTAssertEqual(service.startedRequest(2)?.selection, selected)
            try waitFor { !service.contains(originalClient) }
            service.change(2) { $0.ready = true }
            try waitFor { browser.hasResult && !browser.isBuilding }
            XCTAssertEqual(browser.hit(at: 701)?.path, "/fixture/file-v2-701")
            let descendingClient = browser.client
            browser.begin(directory: directory, query: "file", sort: sort, ascending: true, selection: selected)
            try waitFor { browser.hasResult && !browser.isBuilding && service.reused(3) }
            XCTAssertEqual(service.startedRequest(3)?.ascending, true)
            XCTAssertEqual(service.startedRequest(3)?.selection, selected)
            try waitFor { !service.contains(descendingClient) }
            XCTAssertEqual(browser.hit(at: 99)?.path, "/fixture/file-v3-99")
        }
    }

    func testInvalidationReleasesDebouncePredecessorWithoutAnotherSearch() throws {
        let service = BrowserService([.init(count: 3)])
        let browser = ResultBrowser(call: service.call)
        start(browser); try waitFor { browser.hasResult }
        let previousClient = browser.client
        browser.prepareForQuery(); browser.invalidate()
        try waitFor { !service.contains(previousClient) }
        XCTAssertFalse(browser.hasResult); XCTAssertFalse(browser.isBuilding)
    }
}
