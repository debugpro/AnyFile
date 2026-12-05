import Foundation
import Darwin
import SearchCore

// Shared by the CLI and the native app; the existing v1 wire format accepts optional metadata.
public struct LiveRequest: Codable {
    public var version = 1
    public var operation: String
    public init(operation: String) { self.operation = operation }
    public var query: String? = nil
    public var top = 100
    public var kind: UInt8? = nil
    public var workers = ProcessInfo.processInfo.activeProcessorCount
    public var chunkSize = 65_536
    public var strict = false
    public var client: UUID?
    public var resultID: UUID?
    public var offset: Int?
    public var pageSize: Int?
    public var sort: String?
    public var ascending: Bool?
    public var selection: StableEntryID?
}
public struct LiveHit: Codable {
    public let rank: UInt32
    public let path: String
    public let identity: StableEntryID?
    public let parentIdentity: StableEntryID?
    public let size: UInt64?
    public let modificationSeconds: Int64?
    public let isDirectory: Bool?
}
public struct LiveServiceIdentity: Codable {
    public let pid: Int32
    public let mode: String
    public let root: String
    public let generation: UUID
    public let build: String
    public init(mode: String, root: String, generation: UUID, build: String) {
        pid = getpid(); self.mode = mode; self.root = root; self.generation = generation; self.build = build
    }
}
public struct LiveResponse: Codable {
    public var version = 1
    public var error: String?
    public var status: ResidentStatus?
    public var total: Int?
    public var hits: [LiveHit]?
    public var metrics: SearchMetrics?
    public var resultID: UUID?
    public var resultState: String?
    public var offset: Int?
    public var elapsedMs: Double?
    public var selectedRow: Int?
    public var service: LiveServiceIdentity?
}

private func socketPath(_ directory: URL) throws -> String {
    guard let pointer = realpath(directory.path, nil) else { throw socketError("Resolve index directory (start serve first)") }
    defer { free(pointer) }
    let path = String(cString: pointer) + "/service.sock"
    guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
        throw SearchError.invalidRequest("Index path too long for a Unix socket; use a shorter --db directory")
    }
    return path
}
private func address(_ path: String) -> sockaddr_un {
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { target in
        path.utf8CString.withUnsafeBytes { target.copyBytes(from: $0) }
    }
    return address
}
private func configure(_ fd: Int32) {
    var enabled: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
}
private func peerIsOwner(_ fd: Int32) -> Bool {
    var uid: uid_t = 0, gid: gid_t = 0
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
}
private func socketError(_ operation: String) -> Error {
    SearchError.invalidRequest("\(operation): \(String(cString: strerror(errno)))")
}
private func readExactly(_ fd: Int32, count: Int) throws -> Data {
    var result = Data(count: count)
    try result.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < count {
            let amount = read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw SearchError.invalidRequest("IPC connection ended or timed out") }
            offset += amount
        }
    }
    return result
}
private func readFrame(_ fd: Int32, maximum: Int) throws -> Data {
    let header = try readExactly(fd, count: 4)
    let size = Int(header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
    guard size > 0, size <= maximum else { throw SearchError.invalidRequest("IPC frame exceeds size limit") }
    return try readExactly(fd, count: size)
}
private func writeFrame(_ fd: Int32, _ data: Data) throws {
    guard data.count <= 16 * 1024 * 1024 else { throw SearchError.invalidRequest("IPC response too large; reduce --top") }
    var size = UInt32(data.count).bigEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }; frame.append(data)
    try frame.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let amount = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw socketError("Write IPC frame") }
            offset += amount
        }
    }
}
public func callResident(_ request: LiveRequest, directory: URL) throws -> LiveResponse {
    let path = try socketPath(directory)
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
        throw SearchError.invalidRequest("No resident socket for this user; run serve with the same --db first")
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("Create client socket") }
    defer { close(fd) }; configure(fd)
    var target = address(path)
    let result = withUnsafePointer(to: &target) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else { throw socketError("Connect to resident service (start serve first)") }
    guard peerIsOwner(fd) else { throw SearchError.invalidRequest("Resident peer belongs to a different user") }
    let requestData = try JSONEncoder().encode(request)
    guard requestData.count <= 65_536 else { throw SearchError.invalidRequest("Query is too large for IPC") }
    try writeFrame(fd, requestData)
    let response = try JSONDecoder().decode(LiveResponse.self, from: readFrame(fd, maximum: 16 * 1024 * 1024))
    guard response.version == 1 else { throw SearchError.invalidRequest("Unsupported IPC protocol") }
    return response
}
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
