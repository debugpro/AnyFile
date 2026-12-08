import Foundation
import Darwin
import CSearchKernels

/// Plain text is a substring. An unescaped * or ? switches to a whole-name glob.
/// Matching uses the index's NFC/lowercase keys; ? consumes one Unicode scalar.
public struct FilenamePattern: Equatable {
    private static let star: UInt16 = 256, any: UInt16 = 257
    private let tokens: [UInt16]
    public let isGlob: Bool
    /// Every match must contain this literal, so the existing SIMD engine can prefilter.
    public let candidate: String
    let candidateBytes: [UInt8]
    private let kernelMode: Int32
    private let kernelBytes: [UInt8]
    private let prefixLength: Int
    private let requiredScalars: Int
    private let exactScalarCount: Bool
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
        let stars = parsed.indices.filter { parsed[$0] == Self.star }
        let firstWildcard = parsed.firstIndex { $0 >= 256 }, lastWildcard = parsed.lastIndex { $0 >= 256 }
        let gap: Range<Int>?
        if let first = firstWildcard, let last = lastWildcard,
           parsed[first...last].allSatisfy({ $0 >= 256 }), parsed[first...last].contains(Self.any) {
            gap = first..<last + 1
        } else { gap = nil }
        requiredScalars = gap.map { parsed[$0].filter { $0 == Self.any }.count } ?? 0
        exactScalarCount = gap.map { !parsed[$0].contains(Self.star) } ?? false
        if let gap {
            kernelMode = 5; kernelBytes = parsed.filter { $0 < 256 }.map(UInt8.init); prefixLength = gap.lowerBound
        } else if !glob || parsed == [Self.star] {
            kernelMode = 0; kernelBytes = candidateBytes; prefixLength = 0
        } else if !parsed.contains(Self.any), stars.count == 1 {
            let star = stars[0]
            if star == parsed.count - 1 {
                kernelMode = 1; kernelBytes = candidateBytes; prefixLength = 0
            } else if star == 0 {
                kernelMode = 2; kernelBytes = candidateBytes; prefixLength = 0
            } else {
                kernelMode = 3; kernelBytes = parsed.filter { $0 < 256 }.map(UInt8.init); prefixLength = star
            }
        } else if !parsed.contains(Self.any), stars.count == 2, stars[0] == 0, stars[1] == parsed.count - 1 {
            kernelMode = 0; kernelBytes = candidateBytes; prefixLength = 0
        } else {
            kernelMode = 4; kernelBytes = candidateBytes; prefixLength = 0
        }
    }

    /// Borrows the compiled plan once across a synchronous native scan. Worker
    /// threads finish before any token/literal buffer can leave this scope.
    static func withKernelPattern<R>(_ pattern: FilenamePattern?,
        _ body: (UnsafePointer<EMFilenamePattern>?) throws -> R) rethrows -> R {
        guard let pattern else { return try body(nil) }
        return try pattern.kernelBytes.withUnsafeBufferPointer { bytes in
            try pattern.tokens.withUnsafeBufferPointer { tokens in
                var native = EMFilenamePattern(mode: pattern.kernelMode, literal: bytes.baseAddress,
                    literal_len: bytes.count, prefix_len: pattern.prefixLength,
                    tokens: tokens.baseAddress, token_count: tokens.count,
                    required_scalars: pattern.requiredScalars, exact_scalars: pattern.exactScalarCount ? 1 : 0)
                return try withUnsafePointer(to: &native) { try body($0) }
            }
        }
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
        return snapshot.keys.withUnsafeBufferPointer { bytes in
            matchesBytes(UnsafeBufferPointer(rebasing: bytes[start..<end]))
        }
    }

    public func matches(name: String) -> Bool {
        let key = Array(normalizedSearchKey(name).utf8)
        return key.withUnsafeBufferPointer(matchesBytes)
    }

    private func matchesBytes(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        Self.withKernelPattern(self) { native in
            em_filename_matches(bytes.baseAddress, bytes.count, native, 1, nil) == 1
        }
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
