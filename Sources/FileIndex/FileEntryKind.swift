import Foundation

/// One classification rule for initial enumeration and persisted hierarchy checks.
/// Incremental/delta readers use the same Foundation semantics as the reference.
enum FileEntryKind {
    static func classify(mode: UInt32, name: String) -> UInt8 {
        var name = name
        return name.withUTF8 { classify(mode: mode, name: $0) }
    }
    /// Names are already valid UTF-8 components. Preserve Foundation's full
    /// Unicode extension semantics; common ASCII names need no String bridge.
    static func classify(mode: UInt32, name: UnsafeBufferPointer<UInt8>) -> UInt8 {
        switch mode & 0o170000 {
        case 0o040000: return 1
        case 0o120000: return 2
        case 0o100000: break
        default: return 0
        }
        if name.contains(where: { $0 >= 128 }) {
            let value = String(decoding: name, as: UTF8.self)
            return ["png", "jpg", "jpeg", "heic"].contains((value as NSString).pathExtension.lowercased()) ? 4 : 3
        }
        guard let dot = name.lastIndex(of: 46), dot > 0,
              name[..<dot].contains(where: { $0 != 46 }) else { return 3 }
        let start = dot + 1, count = name.count - start
        func folded(_ index: Int) -> UInt8 {
            let byte = name[start + index]
            return byte >= 65 && byte <= 90 ? byte + 32 : byte
        }
        if count == 3 {
            return (folded(0) == 112 && folded(1) == 110 && folded(2) == 103) ||
                (folded(0) == 106 && folded(1) == 112 && folded(2) == 103) ? 4 : 3
        }
        if count == 4 {
            return (folded(0) == 106 && folded(1) == 112 && folded(2) == 101 && folded(3) == 103) ||
                (folded(0) == 104 && folded(1) == 101 && folded(2) == 105 && folded(3) == 99) ? 4 : 3
        }
        return 3
    }
}
