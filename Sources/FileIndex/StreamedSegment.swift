import Foundation
import Darwin
import CryptoKit
import SearchCore

/// A private, immutable, durable staging inode. The lock prevents another writer
/// reclaiming it if the original service stops while its worker is still alive.
/// Publication hard-links it before rename, so failed transactions can retry.
final class StagedSegment {
    let url: URL
    private(set) var isFilesystemCompressed = false
    private var descriptor: Int32
    private(set) var byteCount = 0
    /// APFS shares the immutable source extents; no second uncompressed payload
    /// is written before background compression. HFS/unsupported clones fall
    /// back to keeping the original publication.
    init(cloning source: URL, directory: URL, expected: stat) throws {
        url = directory.appendingPathComponent(UUID().uuidString + ".emstage")
        descriptor = -1
        var created = false
        do {
            let lease = try ReaderLease(directory: directory)
            try withExtendedLifetime(lease) {
                let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                guard input >= 0 else { throw posixError("Open immutable compression source") }
                defer { close(input) }
                var info = stat()
                guard fstat(input, &info) == 0, info.st_dev == expected.st_dev, info.st_ino == expected.st_ino,
                      info.st_size == expected.st_size, info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
                    throw invalidIndex("compression source changed")
                }
                guard fclonefileat(input, AT_FDCWD, url.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                    throw posixError("Clone immutable compression source")
                }
                created = true
                descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                    throw posixError("Lock compression source clone")
                }
                var clone = stat()
                guard fstat(descriptor, &clone) == 0, clone.st_size == info.st_size,
                      clone.st_mode & S_IFMT == S_IFREG, clone.st_uid == geteuid(),
                      clone.st_mode & 0o777 == 0o600, clone.st_size > 0,
                      clone.st_size <= Int.max else { throw invalidIndex("invalid compression clone") }
                byteCount = Int(clone.st_size)
            }
        } catch {
            if created { unlink(url.path) }
            if descriptor >= 0 { close(descriptor); descriptor = -1 }
            throw error
        }
    }
    init(directory: URL, write body: (SegmentOutput) throws -> Void) throws {
        (url, descriptor) = try Self.create(directory)
        do {
            let output = try SegmentOutput(descriptor: descriptor)
            try body(output)
            byteCount = try output.finish()
        } catch {
            unlink(url.path); close(descriptor); descriptor = -1
            throw error
        }
    }
    /// Section writers use positional output; the staging owner still enforces
    /// the same inode lease, failure cleanup and durability before publication.
    init(directory: URL, sync: Bool = true, rawWrite body: (Int32) throws -> Int) throws {
        (url, descriptor) = try Self.create(directory)
        do {
            let count = try body(descriptor)
            var info = stat()
            guard count > 0, fstat(descriptor, &info) == 0, info.st_size == count else {
                throw invalidIndex("staging section length mismatch")
            }
            if sync {
                guard fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) == 0 else {
                    throw posixError("Synchronize staging section segment")
                }
            }
            byteCount = count
        } catch {
            unlink(url.path); close(descriptor); descriptor = -1
            throw error
        }
    }
    func synchronize() throws {
        guard descriptor >= 0, fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) == 0 else {
            throw posixError("Synchronize staging section segment")
        }
    }
    private static func create(_ directory: URL) throws -> (URL, Int32) {
        // Close the create-before-flock race with reclamation. The global lease
        // is released immediately after the inode lock, before any encoding.
        let lease = try ReaderLease(directory: directory)
        return try withExtendedLifetime(lease) {
            let url = directory.appendingPathComponent(UUID().uuidString + ".emstage")
            let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError("Create staging segment") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = posixError("Lock staging segment"); unlink(url.path); close(fd); throw error
            }
            return (url, fd)
        }
    }
    /// Adopt a new private inode only after logical bytes, storage savings and
    /// durability are proven. Some restricted environments report a successful
    /// copy while omitting UF_COMPRESSED, leaving a zero-length data fork. Such
    /// candidates are rejected without changing the original staging file.
    func tryFilesystemCompression(digestRange: Range<Int>,
        copy: (URL, URL) throws -> Bool = FilesystemCompression.copy) -> Bool {
        guard digestRange.count == 32, digestRange.lowerBound >= 0, digestRange.upperBound <= byteCount else { return false }
        let target = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".emstage")
        defer { unlink(target.path) }
        var candidate: Int32 = -1
        defer { if candidate >= 0 { close(candidate) } }
        do {
            let lease = try ReaderLease(directory: url.deletingLastPathComponent())
            return try withExtendedLifetime(lease) {
                var original = stat(), path = stat()
                guard fstat(descriptor, &original) == 0, lstat(url.path, &path) == 0,
                      original.st_ino == path.st_ino, original.st_dev == path.st_dev,
                      path.st_mode & S_IFMT == S_IFREG, try copy(url, target) else { return false }
                candidate = open(target.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                guard candidate >= 0 else { return false }
                var compressed = stat()
                guard fstat(candidate, &compressed) == 0, compressed.st_mode & S_IFMT == S_IFREG,
                      compressed.st_uid == geteuid(), compressed.st_mode & 0o777 == 0o600,
                      compressed.st_size == byteCount, compressed.st_flags & UInt32(UF_COMPRESSED) != 0,
                      original.st_blocks > 0, compressed.st_blocks >= 0,
                      Double(compressed.st_blocks) <= Double(original.st_blocks) * 0.85 else { return false }
                var expected = [UInt8](repeating: 0, count: 32), embedded = expected
                try expected.withUnsafeMutableBytes { try MappedBaseIO.read(descriptor, at: digestRange.lowerBound, into: $0) }
                try embedded.withUnsafeMutableBytes { try MappedBaseIO.read(candidate, at: digestRange.lowerBound, into: $0) }
                guard embedded == expected else { return false }
                var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 65_536), offset = 0
                while offset < byteCount {
                    let amount = min(buffer.count, byteCount - offset)
                    try buffer.withUnsafeMutableBytes { bytes in
                        let part = UnsafeMutableRawBufferPointer(rebasing: bytes[..<amount])
                        try MappedBaseIO.read(candidate, at: offset, into: part)
                        let lower = max(offset, digestRange.lowerBound), upper = min(offset + amount, digestRange.upperBound)
                        if lower < upper { for byte in lower..<upper { part[byte - offset] = 0 } }
                        hash.update(bufferPointer: UnsafeRawBufferPointer(part))
                    }
                    offset += amount
                }
                guard hash.finalize().elementsEqual(expected),
                      fsync(candidate) == 0, fcntl(candidate, F_FULLFSYNC) == 0,
                      flock(candidate, LOCK_EX | LOCK_NB) == 0 else { return false }
                // Opening/synchronizing a compressed inode must not silently
                // expand it. Match the final path to the verified descriptor.
                var final = stat(), source = stat()
                guard fstat(candidate, &final) == 0, final.st_flags & UInt32(UF_COMPRESSED) != 0,
                      lstat(target.path, &path) == 0, path.st_ino == final.st_ino, path.st_dev == final.st_dev,
                      lstat(url.path, &source) == 0, source.st_ino == original.st_ino, source.st_dev == original.st_dev,
                      rename(target.path, url.path) == 0 else { return false }
                let previous = descriptor
                descriptor = candidate; candidate = -1; close(previous)
                isFilesystemCompressed = true
                return true
            }
        } catch { return false }
    }
    deinit {
        if descriptor >= 0 { unlink(url.path); close(descriptor) }
    }
}

/// A 64 KiB output buffer and incremental checksum; no complete payload Data.
final class SegmentOutput {
    private let descriptor: Int32
    private var buffer = Data()
    private var hash = SHA256()
    private var count = 40
    private var finished = false
    init(descriptor: Int32) throws {
        self.descriptor = descriptor
        buffer.reserveCapacity(65_536)
        var header = Segment.magic; header.append(Data(repeating: 0, count: 32))
        try header.withUnsafeBytes { try writeAll($0) }
    }
    func append(_ bytes: UnsafeRawBufferPointer) throws {
        precondition(!finished)
        var offset = 0
        while offset < bytes.count {
            let length = min(65_536 - buffer.count, bytes.count - offset)
            buffer.append(contentsOf: bytes[offset..<offset + length]); offset += length
            if buffer.count == 65_536 { try flush() }
        }
    }
    func integer<T: FixedWidthInteger>(_ value: T) throws {
        var little = value.littleEndian
        try withUnsafeBytes(of: &little, append)
    }
    private func writeAll(_ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw posixError("Write staging segment") }
            offset += written
        }
    }
    private func flush() throws {
        guard !buffer.isEmpty else { return }
        hash.update(data: buffer)
        try buffer.withUnsafeBytes { try writeAll($0) }
        count += buffer.count; buffer.removeAll(keepingCapacity: true)
    }
    func finish() throws -> Int {
        precondition(!finished)
        try flush()
        let digest = Array(hash.finalize())
        try digest.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = pwrite(descriptor, bytes.baseAddress! + offset, bytes.count - offset, off_t(8 + offset))
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw posixError("Write staging checksum") }
                offset += written
            }
        }
        guard fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) == 0 else { throw posixError("Synchronize staging segment") }
        finished = true
        return count
    }
}

extension Segment {
    static func stage(pages: [FilePage], root: String, directory: URL,
                      profile: (([String: Double]) -> Void)? = nil) throws -> StagedSegment {
        let began = monotonicMilliseconds()
        let columns = try ColumnArchiveStream(segments: pages.map(\.search))
        let parents = PageParentResolver(pages: pages, root: root)
        var columnsAt = began, parentsAt = began, metadataAt = began
        let file = try StagedSegment(directory: directory) { output in
            try output.integer(UInt64(columns.byteCount))
            try columns.write(to: output.append)
            columnsAt = monotonicMilliseconds()
            try output.integer(UInt64(columns.count))
            var globalRow = 0
            var previousParent: String?, previousRow: UInt32 = .max
            for page in pages {
                var chunk = BinaryWriter()
                for row in page.paths.indices {
                    let prefix = page.paths.parent(at: row)
                    if previousParent == nil || !recoveryPathEqual(previousParent!, prefix) {
                        previousRow = try parents.row(for: prefix, before: globalRow)
                        previousParent = prefix
                    }
                    chunk.integer(previousRow); globalRow += 1
                }
                try chunk.data.withUnsafeBytes(output.append)
            }
            parentsAt = monotonicMilliseconds()
            try output.integer(UInt64(columns.count))
            for page in pages {
                var chunk = BinaryWriter()
                for row in page.entries.indices {
                    let item = page.entries.metadata(at: row)
                    chunk.integer(item.device); chunk.integer(item.inode); chunk.integer(item.size)
                    chunk.integer(item.modificationSeconds); chunk.integer(item.modificationNanoseconds); chunk.integer(item.mode)
                }
                try chunk.data.withUnsafeBytes(output.append)
            }
            metadataAt = monotonicMilliseconds()
        }
        profile?(["columns": columnsAt - began, "parents": parentsAt - columnsAt,
                  "metadata": metadataAt - parentsAt, "sync": monotonicMilliseconds() - metadataAt])
        return file
    }
}

/// Resolve each changed parent prefix against the existing sorted pages. Only
/// page start coordinates survive; no global directory-to-full-path dictionary.
struct PageParentResolver {
    let pages: [FilePage]
    let root: String
    let starts: [Int]
    init(pages: [FilePage], root: String) {
        self.pages = pages; self.root = root
        var starts: [Int] = [], count = 0
        for page in pages { starts.append(count); count += page.paths.count }
        self.starts = starts
    }
    func row(for prefix: String, before row: Int) throws -> UInt32 {
        if recoveryPathEqual(prefix, root == "/" ? "" : root) { return .max }
        var prefix = prefix
        return try prefix.withUTF8 { bytes in
            var lo = 0, hi = pages.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if pages[mid].paths.compare(at: pages[mid].paths.count - 1, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
            }
            guard lo < pages.count else { throw invalidIndex("streamed page missing parent") }
            let page = pages[lo], start = starts[lo]
            lo = 0; hi = page.paths.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if page.paths.compare(at: mid, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
            }
            guard lo < page.paths.count, start + lo < row,
                  page.paths.compare(at: lo, utf8: bytes) == 0, page.entries.metadata(at: lo).isDirectory else {
                throw invalidIndex("streamed page missing or invalid parent")
            }
            return UInt32(start + lo)
        }
    }
}
