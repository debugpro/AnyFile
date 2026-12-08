import Foundation
import Darwin
import SearchCore
import AnyFileProtocol

private func respond(_ request: LiveRequest, resident: ResidentIndex, browsing: BrowseSessions) throws -> LiveResponse {
    guard request.version == 1 else { throw SearchError.invalidRequest("Unsupported IPC protocol") }
    if request.operation == "status" { browsing.touch(request.client); return LiveResponse(status: resident.status()) }
    if request.operation == "browse" { return try browsing.begin(request, resident: resident) }
    if request.operation == "page" { return try browsing.page(request) }
    if request.operation == "cancel", let client = request.client { browsing.cancel(client); return LiveResponse(resultState: "cancelled") }
    if request.operation == "reconcile" { resident.requestReconciliation(); return LiveResponse(status: resident.status()) }
    guard request.operation == "search", let query = request.query,
        (1...64).contains(request.workers), (64...1_048_576).contains(request.chunkSize),
        request.kind == nil || request.kind! <= 8 else { throw SearchError.invalidRequest("Invalid IPC request") }
    let (snapshot, status) = try resident.view()
    if request.strict && (snapshot.manifest.coverage.isPartial || status.lastError != nil || status.restoringIdentities == true || status.reconciling == true || status.replayingHistory == true) {
        throw SearchError.invalidRequest("Resident index is recovering, reconciling, has partial coverage or failed updates")
    }
    let search = try SearchRequest(literal: query, kind: request.kind, topK: request.top)
    let result = try snapshot.query(search, configuration: .init(chunkSize: request.chunkSize, workers: request.workers))
    return LiveResponse(status: status, total: result.totalCount,
        hits: result.top.map {
            let row = Int($0.entryID - 1)
            let metadata = snapshot.metadata(at: row)
            return LiveHit(rank: $0.rank, path: snapshot.path(at: row), identity: snapshot.identity(at: row), parentIdentity: snapshot.parentIdentity(at: row),
                size: metadata.size, modificationSeconds: metadata.modificationSeconds,
                isDirectory: metadata.isDirectory)
        }, metrics: result.metrics)
}

/// Blocking server loop with SIGINT/SIGTERM handlers; run in a dedicated service process.
public func serveResident(_ resident: ResidentIndex, directory: URL, identity: LiveServiceIdentity? = nil) throws {
    let browsing = BrowseSessions()
    let path = try socketPath(directory)
    var info = stat()
    // Private directory plus same-UID peer checks; never expose filenames over TCP.
    let parent = (path as NSString).deletingLastPathComponent
    guard lstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
        throw SearchError.invalidRequest("Resident index storage must be owned by this user with mode 700")
    }
    if lstat(path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw SearchError.invalidRequest("Refusing to replace non-socket service.sock")
        }
        guard unlink(path) == 0 else { throw socketError("Remove stale service socket") }
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("Create resident socket") }
    defer { close(fd) }
    var target = address(path)
    let result = withUnsafePointer(to: &target) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else { throw socketError("Bind resident socket") }
    defer { unlink(path) }
    guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { throw socketError("Listen on resident socket") }
    // Darwin does not reliably wake a blocking accept by shutting down a listener.
    // Poll a self-pipe alongside a nonblocking listener; idle service has no timer wakeups.
    var wake: [Int32] = [-1, -1]
    guard pipe(&wake) == 0 else { throw socketError("Create shutdown pipe") }
    defer { close(wake[0]); close(wake[1]) }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    _ = fcntl(wake[1], F_SETFL, O_NONBLOCK)
    signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
    let shutdownQueue = DispatchQueue(label: "anyfile.shutdown")
    let signals = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: shutdownQueue)
        source.setEventHandler {
            CompressionControl.shared.cancel()
            var byte: UInt8 = 1
            _ = withUnsafePointer(to: &byte) { write(wake[1], $0, 1) }
        }
        source.resume(); return source
    }
    defer { for source in signals { source.cancel() }; shutdownQueue.sync {} }
    let group = DispatchGroup(), capacity = DispatchSemaphore(value: 4)
    defer { group.wait() }
    fputs("Resident ready: pid=\(getpid()) socket=\(path) entries=\(resident.status().manifest?.entryCount ?? 0)\n", stderr)
    while true {
        var descriptors = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0)]
        let ready = poll(&descriptors, nfds_t(descriptors.count), -1)
        if ready < 0 { if errno == EINTR { continue }; throw socketError("Poll resident socket") }
        if descriptors[1].revents != 0 { break }
        if descriptors[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { throw SearchError.invalidRequest("Resident listener closed unexpectedly") }
        let client = accept(fd, nil, nil)
        if client < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw socketError("Accept resident client") }
        _ = fcntl(client, F_SETFL, 0)
        configure(client)
        guard peerIsOwner(client), capacity.wait(timeout: .now()) == .success else { close(client); continue }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { close(client); capacity.signal(); group.leave() }
            do {
                let request = try JSONDecoder().decode(LiveRequest.self, from: readFrame(client, maximum: 65_536))
                var response = try respond(request, resident: resident, browsing: browsing)
                if request.operation == "status" { response.service = identity }
                try writeFrame(client, JSONEncoder().encode(response))
            } catch {
                if let data = try? JSONEncoder().encode(LiveResponse(error: String(describing: error))) { try? writeFrame(client, data) }
            }
        }
    }
}
