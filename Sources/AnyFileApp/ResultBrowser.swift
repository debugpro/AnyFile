import Foundation
import AnyFileProtocol

/// Main-thread table model with one displayed result and one pending replacement.
/// Independent client leases keep the old result pageable during the new sort.
final class ResultBrowser {
    private final class Buffer {
        let client = UUID()
        let directory: URL
        let query: String
        let sort: BrowseSort?
        let ascending: Bool
        let selection: StableEntryID?
        let viewportOffset: Int
        var resultID: UUID?
        var total: Int?
        var response: LiveResponse?
        var searchElapsedMs: Double?
        var pages: [Int: [LiveHit]] = [:]
        var recent: [Int] = []
        var wanted = Set<Int>()
        var fetching = false
        var expired = false
        var restarted = false
        var pollDelay: TimeInterval = 0.002 // Main-thread result polling state.
        private let requestLock = NSLock()
        private var retired = false
        // Read and written only on the serial transport queue.
        var transportStarted = false
        func retireRequests() {
            requestLock.lock(); retired = true; requestLock.unlock()
        }
        var requestsRetired: Bool {
            requestLock.lock(); defer { requestLock.unlock() }; return retired
        }
        init(directory: URL, query: String, sort: BrowseSort?, ascending: Bool, selection: StableEntryID?, viewportOffset: Int) {
            self.directory = directory; self.query = query; self.sort = sort
            self.ascending = ascending; self.selection = selection
            self.viewportOffset = viewportOffset
        }
    }

    private let idleClient = UUID()
    var client: UUID { displayed?.client ?? pending?.client ?? idleClient }
    let pageSize = 256
    var total: Int { displayed?.total ?? 0 }
    /// The last explicit search/sort's engine time, preserved across live refreshes.
    var searchElapsedMs: Double? { displayed?.searchElapsedMs }
    var hasResult: Bool { displayed != nil }
    var isBuilding: Bool { pending != nil }
    var isLoadingPage: Bool { displayed?.fetching == true }
    var needsRefresh: Bool { displayed?.expired == true }
    var query: String? { displayed?.query ?? pending?.query }
    var snapshotToken: SnapshotToken? { displayed?.response?.status?.manifest?.token }
    var identitySession: UUID? { displayed?.response?.status?.identitySession }
    func needsRefresh(for status: ResidentStatus) -> Bool {
        status.manifest?.token != snapshotToken || status.identitySession != identitySession || needsRefresh ||
            status.storageRevision != displayed?.response?.status?.storageRevision
    }
    /// Use the latest engine work, not the fixed timing shown for the user's
    /// explicit query. Continuous updates get a bounded, cost-based cooldown.
    var liveRefreshDelay: TimeInterval {
        guard !lastAttemptFailed, let displayed, let elapsed = displayed.response?.elapsedMs,
              elapsed.isFinite, elapsed >= 0 else { return 2 }
        let minimum = displayed.sort == nil ? 0.1 : 0.25
        return max(minimum, min(2, elapsed / 1000 * 2))
    }
    private var lastAttemptFailed = false
    private(set) var lastAttemptFinished = Date.distantPast
    var onReset: (() -> Void)?
    var onPage: ((Range<Int>) -> Void)?
    var onReady: ((LiveResponse) -> Void)?
    var onError: ((String) -> Void)?
    private let transport = DispatchQueue(label: "anyfile.app.result-pages", qos: .userInitiated)
    private let call: (LiveRequest, URL) throws -> LiveResponse
    private let retry: (TimeInterval, DispatchWorkItem) -> Void
    private var displayed: Buffer?
    private var pending: Buffer?
    /// One completed lease survives the coalesced input only, so the next request
    /// can refine its sorted rows. No historical result cache is accumulated.
    private var predecessor: Buffer?
    private var visible = 0..<24

    init(call: @escaping (LiveRequest, URL) throws -> LiveResponse = { try callResident($0, directory: $1) },
         retry: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.call = call; self.retry = retry
    }

    func invalidate() {
        let old = displayed, building = pending, previous = predecessor
        displayed = nil; pending = nil; predecessor = nil; visible = 0..<24
        lastAttemptFailed = false
        cancel(old); cancel(building); cancel(previous)
        onReset?()
    }

    /// Enqueue after invalidate's cancellations so a quitting GUI releases its
    /// result leases before disconnecting from a long-lived index service.
    func whenTransportDrained(_ completion: @escaping () -> Void) {
        transport.async(execute: completion)
    }

    func prepareForQuery() {
        let building = pending; pending = nil; cancel(building)
        if let displayed {
            cancel(predecessor); predecessor = displayed; self.displayed = nil
        }
        visible = 0..<24
        onReset?()
    }

    func cancelRefresh() {
        guard displayed != nil, let pending else { return }
        self.pending = nil; lastAttemptFinished = Date(); cancel(pending)
    }

    @discardableResult
    func begin(directory: URL, query: String, sort: BrowseSort?, ascending: Bool,
               selection: StableEntryID?, preservingResults: Bool = false, viewportOffset: Int = 0) -> Bool {
        let preserve = preservingResults && displayed.map {
            $0.directory == directory && $0.query == query && $0.sort == sort && $0.ascending == ascending
        } == true
        let source = displayed ?? predecessor
        let oldPending = pending; pending = nil; cancel(oldPending)
        predecessor = nil
        if !preserve {
            displayed = nil; visible = 0..<24; onReset?()
        }
        let buffer = Buffer(directory: directory, query: query, sort: sort, ascending: ascending,
                            selection: selection, viewportOffset: viewportOffset)
        if preserve { buffer.searchElapsedMs = displayed?.searchElapsedMs }
        pending = buffer
        start(buffer, previous: source?.directory == directory ? source : nil)
        // The serial transport submits browse before cancel. The service captures
        // the predecessor under its lock before the old lease can be removed.
        if !preserve { cancel(source) }
        return preserve
    }

    private func cancel(_ buffer: Buffer?) {
        guard let buffer else { return }
        buffer.retireRequests()
        var request = LiveRequest(operation: "cancel"); request.client = buffer.client
        let call = call
        transport.async {
            // No server lease exists if the queued browse was retired before
            // it ran. A submitted/failed request still needs cancellation.
            guard buffer.transportStarted else { return }
            _ = try? call(request, buffer.directory)
        }
    }

    private func active(_ buffer: Buffer) -> Bool { buffer === displayed || buffer === pending }

    private func start(_ buffer: Buffer, previous: Buffer? = nil) {
        var request = LiveRequest(operation: "browse")
        request.client = buffer.client; request.query = buffer.query; request.sort = buffer.sort?.rawValue ?? "index"
        request.ascending = buffer.ascending; request.selection = buffer.selection
        request.resultID = previous?.resultID
        let call = call
        transport.async { [weak self] in
            guard !buffer.requestsRetired else { return }
            buffer.transportStarted = true
            let response = Result { try call(request, buffer.directory) }
            DispatchQueue.main.async {
                guard let self, self.pending === buffer else { return }
                switch response {
                case .success(let response):
                    guard response.error == nil, let id = response.resultID else {
                        self.fail(buffer, response.error ?? "Reconnect the index to load all results."); return
                    }
                    buffer.resultID = id; self.request(0, from: buffer)
                case .failure(let error): self.fail(buffer, String(describing: error))
                }
            }
        }
    }

    func hit(at row: Int) -> LiveHit? {
        guard let buffer = displayed, row >= 0 && row < total else { return nil }
        let page = row / pageSize
        if let hits = buffer.pages[page], hits.indices.contains(row % pageSize) {
            buffer.recent.removeAll { $0 == page }; buffer.recent.append(page)
            return hits[row % pageSize]
        }
        request(page, from: buffer); return nil
    }

    func showRows(_ range: NSRange) {
        guard let buffer = displayed, range.location != NSNotFound, range.length > 0 else { return }
        visible = range.location..<max(range.location, min(total, range.location + range.length))
        guard !visible.isEmpty else { return }
        let needed = pageNumbers(visible)
        buffer.wanted = buffer.wanted.intersection(needed)
        for page in needed where buffer.pages[page] == nil { buffer.wanted.insert(page) }
        pump(buffer)
    }

    private func pageNumbers(_ range: Range<Int>) -> Set<Int> {
        guard !range.isEmpty else { return [] }
        return Set((range.lowerBound / pageSize)...((range.upperBound - 1) / pageSize))
    }

    private func request(_ page: Int, from buffer: Buffer) {
        guard buffer.pages[page] == nil, !buffer.expired else { return }
        buffer.wanted.insert(page)
        if buffer.wanted.count > 4 { buffer.wanted = [page] }
        pump(buffer)
    }

    /// Also preload the selected/anchor page and its visible neighbors. Publishing page
    /// zero alone would replace a scrolled table with empty placeholders.
    private func publishIfReady(_ buffer: Buffer) {
        guard pending === buffer, let response = buffer.response, let count = buffer.total else { return }
        let anchor = min(max(0, response.selectedRow.map { $0 + buffer.viewportOffset } ?? visible.lowerBound), max(0, count - 1))
        let length = min(pageSize, max(24, visible.count))
        var required = pageNumbers(max(0, anchor - length)..<min(count, anchor + length))
        if let row = response.selectedRow, (0..<count).contains(row) { required.insert(row / pageSize) }
        let missing = required.filter { buffer.pages[$0] == nil }
        guard missing.isEmpty else {
            buffer.wanted.formUnion(missing); pump(buffer); return
        }
        let old = displayed
        if buffer.searchElapsedMs == nil { buffer.searchElapsedMs = response.elapsedMs }
        displayed = buffer; pending = nil; lastAttemptFinished = Date(); lastAttemptFailed = false
        cancel(old)
        onReset?(); onReady?(response)
    }

    private func pump(_ buffer: Buffer) {
        guard active(buffer), !buffer.fetching, !buffer.expired,
              let page = buffer.wanted.min(), let resultID = buffer.resultID else { return }
        buffer.wanted.remove(page); buffer.fetching = true
        var request = LiveRequest(operation: "page")
        request.client = buffer.client; request.resultID = resultID; request.offset = page * pageSize; request.pageSize = pageSize
        let call = call
        transport.async { [weak self] in
            guard !buffer.requestsRetired else { return }
            let response = Result { try call(request, buffer.directory) }
            DispatchQueue.main.async {
                guard let self, self.active(buffer), buffer.resultID == resultID else { return }
                buffer.fetching = false
                switch response {
                case .failure(let error): self.fail(buffer, String(describing: error)); return
                case .success(let response):
                    if let error = response.error { self.fail(buffer, error); return }
                    switch response.resultState {
                    case "building":
                        let delay = buffer.pollDelay
                        buffer.pollDelay = min(0.06, delay * 2)
                        self.retry(delay, DispatchWorkItem { [weak self] in
                            guard let self, self.active(buffer), buffer.resultID == resultID else { return }
                            self.request(page, from: buffer)
                        })
                        return
                    case "expired":
                        self.expired(buffer); return
                    case "ready":
                        buffer.pollDelay = 0.002
                        guard let hits = response.hits, let total = response.total, total >= 0,
                              response.offset == page * self.pageSize,
                              hits.count == min(self.pageSize, max(0, total - page * self.pageSize)),
                              buffer.total == nil || buffer.total == total else {
                            self.fail(buffer, "The result page is incomplete. Please search again."); return
                        }
                        buffer.total = total; buffer.response = response
                        buffer.pages[page] = hits
                        buffer.recent.removeAll { $0 == page }; buffer.recent.append(page)
                        while buffer.recent.count > 8 { buffer.pages.removeValue(forKey: buffer.recent.removeFirst()) }
                        if self.pending === buffer { self.publishIfReady(buffer) }
                        if self.displayed === buffer {
                            self.onPage?((page * self.pageSize)..<(page * self.pageSize + hits.count))
                        }
                    default: self.fail(buffer, "Results could not be loaded. Please search again."); return
                    }
                }
                self.pump(buffer)
            }
        }
    }

    private func expired(_ buffer: Buffer) {
        if buffer === displayed {
            buffer.expired = true; buffer.wanted.removeAll()
            if pending == nil {
                begin(directory: buffer.directory, query: buffer.query, sort: buffer.sort,
                      ascending: buffer.ascending, selection: buffer.selection, preservingResults: true,
                      viewportOffset: buffer.viewportOffset)
            }
        } else if !buffer.restarted {
            buffer.restarted = true; buffer.resultID = nil; buffer.total = nil; buffer.response = nil
            buffer.pages.removeAll(); buffer.recent.removeAll(); buffer.wanted.removeAll()
            start(buffer)
        } else { fail(buffer, "These results have expired. Please try again.") }
    }

    private func fail(_ buffer: Buffer, _ message: String) {
        guard active(buffer) else { return }
        if buffer === pending { pending = nil; cancel(buffer) }
        else { buffer.wanted.removeAll(); buffer.expired = true }
        lastAttemptFinished = Date(); lastAttemptFailed = true
        // A failed replacement never destroys the last successfully displayed result.
        onError?(message)
    }
}
