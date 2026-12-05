import Foundation
import Darwin
import SearchCore

/// A bounded batch of names and metadata. Only the active directory ancestry is
/// retained; regular files never need an intermediate full-path String or stat.
/// The packed format is described by the SDK's getattrlistbulk(2) manual.
final class BulkDirectoryReader {
    struct Item {
        let name: String
        let info: stat?
        let error: Int32
    }

    private static let common: UInt32 = [UInt32(ATTR_CMN_RETURNED_ATTRS), UInt32(ATTR_CMN_ERROR),
        UInt32(ATTR_CMN_NAME), UInt32(ATTR_CMN_DEVID), UInt32(ATTR_CMN_OBJTYPE), UInt32(ATTR_CMN_CRTIME),
        UInt32(ATTR_CMN_MODTIME), UInt32(ATTR_CMN_ACCESSMASK), UInt32(ATTR_CMN_FILEID)].reduce(0, |)
    private static let file = UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH)
    private static let capacity = 32 * 1024
    private let buffer: UnsafeMutableRawPointer
    private let fd: Int32
    private let privileged = geteuid() == 0
    private var fallback: UnsafeMutablePointer<DIR>?
    private var offset = 0
    private var remaining = 0
    private var beganBulk = false
    private(set) var bulkEntries = 0
    private(set) var statEntries = 0

    init(path: String, expected: stat? = nil, bulkEnabled: Bool = true) throws {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError("Open directory") }
        if let expected {
            var opened = stat()
            if fstat(fd, &opened) != 0 {
                let failure = posixError("Read opened directory")
                close(fd); throw failure
            }
            guard opened.st_dev == expected.st_dev, opened.st_ino == expected.st_ino else {
                close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE),
                    userInfo: [NSLocalizedDescriptionKey: "Directory changed during scan"])
            }
        }
        if !bulkEnabled {
            guard let directory = fdopendir(fd) else {
                let failure = posixError("Open fallback directory traversal")
                close(fd); throw failure
            }
            fallback = directory
        }
        buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.capacity, alignment: 8)
    }

    deinit {
        if let fallback { closedir(fallback) } else { close(fd) }
        buffer.deallocate()
    }

    func next() throws -> Item? {
        if let fallback { return try nextFallback(fallback) }
        if remaining == 0 {
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = Self.common
            attributes.fileattr = Self.file
            let count = getattrlistbulk(fd, &attributes, buffer, Self.capacity, 0)
            if count < 0 {
                let code = errno
                // A failed initial bulk call has not emitted rows. Rewind before
                // switching APIs; mixing their offsets is otherwise undefined.
                if !beganBulk && [ENOTSUP, EINVAL, ENOSYS].contains(code) {
                    guard lseek(fd, 0, SEEK_SET) >= 0, let directory = fdopendir(fd) else {
                        throw posixError("Open fallback directory traversal")
                    }
                    fallback = directory
                    return try nextFallback(directory)
                }
                throw posixError("Read directory batch")
            }
            if count == 0 { return nil }
            beganBulk = true; remaining = Int(count); offset = 0
        }
        guard offset <= Self.capacity - 4 else { throw invalidIndex("truncated directory batch") }
        let start = buffer.advanced(by: offset)
        let length = Int(start.loadUnaligned(as: UInt32.self))
        guard length >= 24, length <= Self.capacity - offset else { throw invalidIndex("invalid directory batch length") }
        defer { offset += length; remaining -= 1 }
        var cursor = 4
        func read<T>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard cursor <= length - size else { throw invalidIndex("truncated directory attribute") }
            defer { cursor += (size + 3) & ~3 }
            return start.loadUnaligned(fromByteOffset: cursor, as: type)
        }
        let returned = try read(attribute_set_t.self)
        func common(_ flag: Int32) -> Bool { returned.commonattr & UInt32(flag) != 0 }
        let error = common(ATTR_CMN_ERROR) ? try read(Int32.self) : 0
        guard common(ATTR_CMN_NAME) else { throw invalidIndex("directory entry has no name") }
        let referenceOffset = cursor
        let reference = try read(attrreference_t.self)
        let nameStart = referenceOffset + Int(reference.attr_dataoffset), nameLength = Int(reference.attr_length)
        guard nameStart >= 0, nameLength > 1, nameStart <= length - nameLength,
              start.load(fromByteOffset: nameStart + nameLength - 1, as: UInt8.self) == 0 else {
            throw invalidIndex("invalid directory entry name")
        }
        let nameBytes = UnsafeRawBufferPointer(start: start.advanced(by: nameStart), count: nameLength - 1)
        guard !nameBytes.contains(0), !nameBytes.contains(47) else { throw invalidIndex("invalid directory entry component") }
        let name = String(decoding: nameBytes, as: UTF8.self)
        guard name != ".", name != ".." else { throw invalidIndex("unexpected directory dot entry") }
        if error != 0 { return Item(name: name, info: nil, error: error) }
        let device = common(ATTR_CMN_DEVID) ? try read(dev_t.self) : 0
        let type = common(ATTR_CMN_OBJTYPE) ? try read(UInt32.self) : 0
        let birth = common(ATTR_CMN_CRTIME) ? try read(timespec.self) : timespec()
        let modified = common(ATTR_CMN_MODTIME) ? try read(timespec.self) : timespec()
        let access = common(ATTR_CMN_ACCESSMASK) ? try read(UInt32.self) : 0
        let inode = common(ATTR_CMN_FILEID) ? try read(UInt64.self) : 0
        let links = returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT) != 0 ? try read(UInt32.self) : 0
        let size = returned.fileattr & UInt32(ATTR_FILE_DATALENGTH) != 0 ? try read(Int64.self) : 0
        let required = Self.common & ~UInt32(ATTR_CMN_ERROR)
        // VDIR metadata describes the underlying mount/firmlink, not its target,
        // and ATTR_DIR_LINKCOUNT differs from st_nlink. Always stat directories.
        // ATTR_CMN_GEN_COUNT is a content revision, not st_gen. XNU hides st_gen
        // from non-root stat callers; privileged scans use stat for parity.
        // https://github.com/apple-oss-distributions/xnu/blob/main/bsd/vfs/vfs_vnops.c
        if !privileged && (type == 1 || type == 5) &&
            returned.commonattr & required == required && returned.fileattr & Self.file == Self.file {
            var info = stat()
            info.st_dev = device; info.st_ino = inode
            info.st_mode = mode_t(access & ~UInt32(S_IFMT)) | (type == 1 ? S_IFREG : S_IFLNK)
            info.st_nlink = UInt16(clamping: links); info.st_size = size
            info.st_birthtimespec = birth; info.st_mtimespec = modified
            bulkEntries += 1
            return Item(name: name, info: info, error: 0)
        }
        return statItem(name)
    }

    private func statItem(_ name: String) -> Item {
        var info = stat()
        statEntries += 1
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 { return Item(name: name, info: nil, error: errno) }
        return Item(name: name, info: info, error: 0)
    }

    private func nextFallback(_ directory: UnsafeMutablePointer<DIR>) throws -> Item? {
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw posixError("Read fallback directory") }
                return nil
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            return statItem(name)
        }
    }
}

enum BulkDirectoryScanner {
    /// Internal cooperative stop: return accumulated permission coverage rather
    /// than discarding it when another worker reaches the shared capacity.
    struct Stop: Error {}
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    typealias Split = (String, stat, UInt32, () -> [Identity]) throws -> Bool
    private struct Frame {
        let path: String
        let parent: UInt32
        let device: dev_t
        let inode: ino_t
        let exclusions: Set<String>
        let reader: DirectoryReadAhead
    }

    static func walk(root path: String, excluding storage: String, limit: Int, strict: Bool,
                     additionalExclusions: [String], allowUnreadableRoot: Bool,
                     progress: ((Int) -> Void)?, readAhead: Bool = true,
                     expectedRoot: stat? = nil, ancestors: [Identity] = [], split: Split? = nil,
                     depthLimit: Int = 32,
                     liveDirectoryLimit: Int? = nil,
                     append: (String, UInt32, TreeEntry) throws -> Void) throws -> ScanSummary {
        guard limit > 0, depthLimit > 0, liveDirectoryLimit.map({ $0 > 0 }) ?? true else {
            throw SearchError.invalidRequest("Scan limits must be positive")
        }
        if let expectedRoot {
            var current = stat()
            guard lstat(path, &current) == 0 else { throw posixError("Read subtree root") }
            guard current.st_dev == expectedRoot.st_dev, current.st_ino == expectedRoot.st_ino,
                  current.st_mode & S_IFMT == S_IFDIR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE),
                    userInfo: [NSLocalizedDescriptionKey: "Directory changed during scan"])
            }
        }
        guard let resolved = realpath(path, nil) else { throw posixError("Resolve root") }
        let root = String(cString: resolved); free(resolved)
        guard !inside(root, storage) else { throw SearchError.invalidRequest("The index root cannot be inside its own storage directory") }
        var rootInfo = stat()
        guard lstat(root, &rootInfo) == 0 else { throw posixError("Read root metadata") }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else { throw SearchError.invalidRequest("Root must be a directory") }
        if let expectedRoot {
            guard rootInfo.st_dev == expectedRoot.st_dev, rootInfo.st_ino == expectedRoot.st_ino else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE),
                    userInfo: [NSLocalizedDescriptionKey: "Directory changed during scan"])
            }
        }
        let startedAt = Date()
        var coverage = ScanCoverage(), unreadablePaths: [String] = [], count = 0
        func record(_ path: String, _ error: Error) { coverage.record(path, error); unreadablePaths.append(path) }
        func error(_ code: Int32) -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Read directory entry: \(String(cString: strerror(code)))"])
        }
        let exclusions = Set([storage] + additionalExclusions + (root == "/" ? WholeDiskLayout.exclusions : []))
        coverage.excludedPaths = exclusions.filter { inside($0, root) }.sorted()
        let readers: OperationQueue? = readAhead ? OperationQueue() : nil
        readers?.maxConcurrentOperationCount = 2
        readers?.qualityOfService = .utility
        // Outstanding reads must finish before the scan returns, including
        // strict errors and early limits. No background task outlives this scan.
        defer {
            readers?.cancelAllOperations()
            readers?.waitUntilAllOperationsAreFinished()
        }
        var stack: [Frame] = [], liveDescriptors = 0
        do {
            let reader = try DirectoryReadAhead(path: root, expected: rootInfo, queue: readers)
            stack.append(Frame(path: root, parent: .max, device: rootInfo.st_dev, inode: rootInfo.st_ino,
                exclusions: Set(coverage.excludedPaths), reader: reader))
            liveDescriptors += reader.holdsDescriptor ? 1 : 0
        } catch {
            if strict || !allowUnreadableRoot { throw error }
            record(root, error)
        }
        scanLoop: while let frame = stack.last {
            let item: BulkDirectoryReader.Item
            let heldDescriptor = frame.reader.holdsDescriptor
            do {
                let next = try frame.reader.next()
                if heldDescriptor && !frame.reader.holdsDescriptor { liveDescriptors -= 1 }
                guard let next else {
                    if frame.reader.holdsDescriptor { liveDescriptors -= 1 }
                    stack.removeLast(); continue
                }
                item = next
            } catch {
                if strict || (frame.parent == .max && !allowUnreadableRoot) { throw error }
                if heldDescriptor { liveDescriptors -= 1 }
                record(frame.path, error); stack.removeLast(); continue
            }
            let prefix = frame.path == "/" ? "" : frame.path
            // Ancestors are pruned when visited, so exact roots suffice. Most
            // directories have no relevant exclusions: files need no path here.
            if !frame.exclusions.isEmpty && frame.exclusions.contains(prefix + "/" + item.name) { continue }
            guard let info = item.info else {
                let failure = error(item.error == 0 ? EIO : item.error)
                if strict { throw failure }
                record(prefix + "/" + item.name, failure); continue
            }
            if count >= limit {
                if strict { throw SearchError.invalidRequest("Directory exceeds --limit") }
                coverage.reachedLimit = true; break
            }
            let mode = info.st_mode & S_IFMT
            let kind = FileEntryKind.classify(mode: UInt32(info.st_mode), name: item.name)
            let metadata = EntryMetadata(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino),
                size: UInt64(max(0, info.st_size)), modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: UInt32(info.st_mtimespec.tv_nsec), mode: UInt32(info.st_mode))
            let row = UInt32(count)
            do { try append(item.name, frame.parent, TreeEntry(kind: kind, metadata: metadata, observation: EntryObservation(info))) }
            catch is Stop { break scanLoop }
            count += 1
            if count % 100_000 == 0 { progress?(count) }
            if mode == S_IFDIR {
                let childPath = prefix + "/" + item.name
                if ancestors.contains(Identity(device: info.st_dev, inode: info.st_ino)) ||
                    stack.contains(where: { $0.device == info.st_dev && $0.inode == info.st_ino }) {
                    if strict { throw error(ELOOP) }
                    record(childPath, error(ELOOP)); continue
                }
                do {
                    if let split, try split(childPath, info, row, {
                        ancestors + stack.map { Identity(device: $0.device, inode: $0.inode) }
                    }) { continue }
                } catch is Stop { break scanLoop }
                // Bound retained batch buffers and descriptors independently of
                // directory depth. FTS handles very deep subtrees without one
                // permanently open descriptor per ancestor.
                let descriptorLimitReached = liveDirectoryLimit.map { liveDescriptors >= $0 } ?? false
                if stack.count >= depthLimit || descriptorLimitReached {
                    let base = count
                    let summary = try DirectoryIndexer.walkFTS(root: childPath, excluding: storage,
                        limit: limit - count, strict: strict, additionalExclusions: Array(frame.exclusions),
                        allowUnreadableRoot: true) { name, parent, entry in
                        try append(name, parent == .max ? row : UInt32(base) + parent, entry)
                        count += 1
                        if count % 100_000 == 0 { progress?(count) }
                    }
                    coverage.errors += summary.coverage.errors
                    coverage.samples.append(contentsOf: summary.coverage.samples.prefix(max(0, 20 - coverage.samples.count)))
                    unreadablePaths.append(contentsOf: summary.unreadablePaths ?? [])
                    if summary.coverage.reachedLimit { coverage.reachedLimit = true; break scanLoop }
                    continue
                }
                do {
                    let child = try DirectoryReadAhead(path: childPath, expected: info, queue: readers)
                    let childExclusions = Set(frame.exclusions.filter { inside($0, childPath) })
                    stack.append(Frame(path: childPath, parent: row, device: info.st_dev, inode: info.st_ino,
                        exclusions: childExclusions, reader: child))
                    liveDescriptors += child.holdsDescriptor ? 1 : 0
                } catch {
                    if strict { throw error }
                    record(childPath, error)
                }
            }
        }
        return ScanSummary(root: root, startedAt: startedAt, completedAt: Date(), coverage: coverage,
            count: count, unreadablePaths: unreadablePaths)
    }
}
