import Foundation

/// macOS exposes Data-volume firmlinks twice in a root traversal. Keep the normal
/// user-facing path and omit only its physical alias, retaining Data-only paths.
enum WholeDiskLayout {
    static let dataPrefix = "/System/Volumes/Data"
    static let aliases: [(physical: String, logical: String)] = {
        let text = (try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8)) ?? ""
        return parse(text)
    }()
    static func parse(_ text: String) -> [(physical: String, logical: String)] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("/"), !parts[1].hasPrefix("/"),
                  !parts.contains(where: { $0.split(separator: "/").contains("..") }) else { return nil }
            return (dataPrefix + "/" + parts[1], parts[0])
        }.sorted { $0.physical.count > $1.physical.count }
    }
    /// Apple internal APFS container helper partitions under `/System/Volumes`
    /// (swap, OTA update scratch/mnt1 staging, preboot firmware, recovery, SEP/xarts).
    /// Spotlight does not index these for user search, and they lack FSEvents journals.
    /// `/System/Volumes/Data` is intentionally omitted so `synthetic.conf` targets
    /// (e.g. `/System/Volumes/Data/nix`) remain searchable.
    static let internalHelperVolumes: [String] = [
        "/System/Volumes/BaseSystem",
        "/System/Volumes/FieldService",
        "/System/Volumes/FieldServiceDiagnostic",
        "/System/Volumes/FieldServiceRepair",
        "/System/Volumes/Hardware",
        "/System/Volumes/Preboot",
        "/System/Volumes/Recovery",
        "/System/Volumes/Update",
        "/System/Volumes/VM",
        "/System/Volumes/iSCPreboot",
        "/System/Volumes/xarts",
    ]
    static var exclusions: [String] { ["/dev"] + internalHelperVolumes + aliases.map(\.physical) }
    static func logicalPath(_ raw: String, aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases) -> String {
        for alias in aliases where inside(raw, alias.physical) {
            return alias.logical + raw.dropFirst(alias.physical.count)
        }
        return raw
    }
}
