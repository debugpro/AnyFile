import Foundation
import AnyFileProtocol

enum IndexPreparationDetails {
    static func lines(for status: ResidentStatus?) -> [String] {
        guard let status else { return ["Connecting to the index service…"] }
        let phase: String
        if status.state == "failed" { phase = "Index preparation failed" }
        else {
            switch status.startupPhase {
            case "scanning": phase = "Scanning files"
            case "preparing": phase = "Preparing filename columns"
            case "saving": phase = "Saving the initial index"
            default: phase = status.state == "scanning" ? "Scanning files" : "Opening the saved index"
            }
        }
        var lines = ["Status: \(phase)", "Recovery: \(status.recovery)"]
        if let count = status.scannedEntries {
            lines.append("Files inspected: \(count.formatted(.number.locale(Locale(identifier: "en_US"))))")
        }
        if let error = status.lastError { lines.append("Index error: \(error)") }
        return lines + stageLines(for: status)
    }

    static func stageLines(for status: ResidentStatus) -> [String] {
        let stages = [("scan", "File scan"), ("canonicalColumns", "Filename preparation"), ("commit", "Index write")]
        return stages.compactMap { key, label in
            guard let ms = status.startupStageMs?[key] else { return nil }
            return String(format: "%@: %.2f seconds", label, ms / 1000)
        }
    }
}
