import Foundation
import Darwin

/// Plain text is a substring. An unescaped * or ? switches to a whole-name glob.
/// Matching uses the index's NFC/lowercase keys; ? consumes one Unicode scalar.
public struct FilenamePattern: Equatable {
    private static let star: UInt16 = 256, any: UInt16 = 257
    private let tokens: [UInt16]
    public let isGlob: Bool
    /// Every match must contain this literal, so the existing SIMD engine can prefilter.
    public let candidate: String
    private let candidateBytes: [UInt8]
    public var matchesEveryName: Bool { !isGlob ? candidateBytes.isEmpty : tokens.count == 1 && tokens[0] == Self.star }

    public init(_ text: String) {
        let bytes = Array(normalizedSearchKey(text).utf8)
        var parsed: [UInt16] = [], run: [UInt8] = [], longest: [UInt8] = []
        var i = 0, glob = false
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 92, i + 1 < bytes.count, [42, 63, 92].contains(bytes[i + 1]) {
                i += 1; parsed.append(UInt16(bytes[i])); run.append(bytes[i])
            } else if byte == 42 || byte == 63 {
                glob = true
                if run.count > longest.count { longest = run }; run.removeAll(keepingCapacity: true)
                let token = byte == 42 ? Self.star : Self.any
                if token != Self.star || parsed.last != Self.star { parsed.append(token) }
            } else { parsed.append(UInt16(byte)); run.append(byte) }
            i += 1
        }
        if run.count > longest.count { longest = run }
        tokens = parsed; isGlob = glob
        candidateBytes = glob ? longest : parsed.map { UInt8($0) }
        candidate = String(decoding: candidateBytes, as: UTF8.self)
    }

    /// Any necessary literal of the new pattern can prove a prior plain-text
    /// predicate. The longest prefilter literal is not necessarily that literal.
    /// Apart from an all-name pattern, glob-to-glob refinement is accepted only
    /// for an identical parsed pattern.
    public func isRefinement(of previous: FilenamePattern) -> Bool {
        if self == previous || previous.matchesEveryName { return true }
        guard !previous.isGlob else { return false }
        let candidateProves = candidateBytes.withUnsafeBufferPointer { bytes in
            previous.candidateBytes.withUnsafeBufferPointer { literalContains(bytes, $0) }
        }
        if candidateProves || !isGlob { return candidateProves }
        var run: [UInt8] = []
        func proves() -> Bool {
            run.withUnsafeBufferPointer { bytes in
                previous.candidateBytes.withUnsafeBufferPointer { literalContains(bytes, $0) }
            }
        }
        for token in tokens {
            if token < 256 { run.append(UInt8(token)) }
            else {
                if proves() { return true }
                run.removeAll(keepingCapacity: true)
            }
        }
        return proves()
    }

    public func matches(snapshot: IndexSnapshot, row: Int) -> Bool {
        if let fragments = snapshot.fragments {
            let value = fragments.resolve(row)
            return matches(snapshot: value.source, row: value.row)
        }
        let start = Int(snapshot.offsets[snapshot.offsets.startIndex + row]), end = Int(snapshot.offsets[snapshot.offsets.startIndex + row + 1])
        if !isGlob {
            return snapshot.keys.withUnsafeBufferPointer { bytes in
                candidateBytes.withUnsafeBufferPointer { literalContains(UnsafeBufferPointer(rebasing: bytes[start..<end]), $0) }
            }
        }
        return matchesKey(snapshot.keys[start..<end])
    }

    public func matches(name: String) -> Bool {
        let key = Array(normalizedSearchKey(name).utf8)
        if !isGlob {
            return key.withUnsafeBufferPointer { bytes in
                candidateBytes.withUnsafeBufferPointer { literalContains(bytes, $0) }
            }
        }
        return matchesKey(key[...])
    }

    private func matchesKey<C: RandomAccessCollection>(_ key: C) -> Bool where C.Element == UInt8, C.Index == Int {
        // Plain-text candidates were already checked by the SIMD engine.
        if !isGlob { return true }
        var position = key.startIndex, token = 0, starToken: Int?, retry = position
        func nextScalar(_ index: Int) -> Int {
            var end = index + 1
            while end < key.endIndex && key[end] & 0xc0 == 0x80 { end += 1 }
            return end
        }
        while position < key.endIndex {
            if token < tokens.count, tokens[token] == Self.star {
                starToken = token; token += 1; retry = position
            } else if token < tokens.count, tokens[token] == Self.any {
                position = nextScalar(position); token += 1
            } else if token < tokens.count, tokens[token] == UInt16(key[position]) {
                position += 1; token += 1
            } else if let star = starToken, retry < key.endIndex {
                retry = nextScalar(retry); position = retry; token = star + 1
            } else { return false }
        }
        while token < tokens.count && tokens[token] == Self.star { token += 1 }
        return token == tokens.count
    }
}

/// Scan immutable normalized bytes without allocating one temporary String per
/// previous result. memchr skips non-candidates; memcmp verifies exact UTF-8.
private func literalContains(_ bytes: UnsafeBufferPointer<UInt8>, _ needle: UnsafeBufferPointer<UInt8>) -> Bool {
    guard !needle.isEmpty else { return true }
    guard bytes.count >= needle.count else { return false }
    let base = bytes.baseAddress!, value = needle.baseAddress!
    let last = bytes.count - needle.count
    var offset = 0
    while offset <= last {
        guard let match = memchr(base + offset, Int32(value[0]), last - offset + 1) else { return false }
        let candidate = match.assumingMemoryBound(to: UInt8.self)
        if needle.count == 1 || memcmp(candidate, value, needle.count) == 0 { return true }
        offset = base.distance(to: candidate) + 1
    }
    return false
}

extension IndexSnapshot {
    /// A conservative prefix for natural ordering, not a complete sort key.
    /// All digit runs collapse to the same leading byte and end the prefix,
    /// so numeric magnitude/leading zeros can never be ordered as raw digits.
    /// Distinct prefixes prove order; equal prefixes require compareName.
    public func naturalNamePrefix(at row: Int) -> UInt32 {
        if let fragments { let value = fragments.resolve(row); return value.source.naturalNamePrefix(at: value.row) }
        let start = Int(offsets[offsets.startIndex + row])
        let end = Int(offsets[offsets.startIndex + row + 1])
        return keys.withUnsafeBufferPointer { bytes in
            var result: UInt32 = 0
            for index in 0..<min(4, end - start) {
                let byte = bytes[start + index], digit = byte >= 48 && byte <= 57
                result |= UInt32(digit ? 48 : byte) << (24 - index * 8)
                if digit { break }
            }
            return result
        }
    }

    /// Compare normalized name columns without allocating a String for every comparison.
    /// Digit runs are numeric (file2 before file10); equal keys use a caller-supplied path tie-break.
    public func compareName(at row: Int, to other: IndexSnapshot, row otherRow: Int) -> Int {
        if fragments != nil || other.fragments != nil {
            let a = fragments?.resolve(row) ?? (source: self, row: row)
            let b = other.fragments?.resolve(otherRow) ?? (source: other, row: otherRow)
            return a.source.compareName(at: a.row, to: b.source, row: b.row)
        }
        var a = Int(offsets[offsets.startIndex + row]), b = Int(other.offsets[other.offsets.startIndex + otherRow])
        let ae = Int(offsets[offsets.startIndex + row + 1]), be = Int(other.offsets[other.offsets.startIndex + otherRow + 1])
        return keys.withUnsafeBufferPointer { left in
            other.keys.withUnsafeBufferPointer { right in
                func digit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
                while a < ae && b < be {
                    if digit(left[a]) && digit(right[b]) {
                        var az = a, bz = b
                        while az < ae && left[az] == 48 { az += 1 }
                        while bz < be && right[bz] == 48 { bz += 1 }
                        var ax = az, bx = bz
                        while ax < ae && digit(left[ax]) { ax += 1 }
                        while bx < be && digit(right[bx]) { bx += 1 }
                        if ax - az != bx - bz { return ax - az < bx - bz ? -1 : 1 }
                        while az < ax {
                            if left[az] != right[bz] { return left[az] < right[bz] ? -1 : 1 }
                            az += 1; bz += 1
                        }
                        a = ax; b = bx
                    } else {
                        if left[a] != right[b] { return left[a] < right[b] ? -1 : 1 }
                        a += 1; b += 1
            }
        }
        return a == ae && b == be ? 0 : a == ae ? -1 : 1
            }
        }
    }
}
