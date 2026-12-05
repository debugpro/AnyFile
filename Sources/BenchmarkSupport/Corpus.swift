import Foundation
import Darwin
import SearchCore

public struct Corpus {
    public let snapshot: IndexSnapshot
    public let paths: [String]?
    public let label: String
    public let seed: UInt64?
    public var scanReport: DirectoryScanReport? = nil
}

public enum DirectoryScanPolicy { case strict, bestEffort }

public struct DirectoryScanIssue {
    public let path: String
    public let message: String
}

/// Coverage of this enumeration, not a guarantee of an atomic filesystem snapshot.
public struct DirectoryScanReport {
    public private(set) var errorCount = 0
    public private(set) var issueSamples: [DirectoryScanIssue] = []
    public internal(set) var reachedLimit = false
    public var isPartial: Bool { errorCount > 0 || reachedLimit }

    mutating func record(url: URL, error: Error) {
        errorCount += 1
        // Keep diagnostics bounded even on a disk with many inaccessible entries.
        if issueSamples.count < 20 {
            issueSamples.append(DirectoryScanIssue(path: url.path, message: error.localizedDescription))
        }
    }
}

public enum Corpora {
    public static func synthetic(count: Int, hitPercent: Int = 99, seed: UInt64 = 42) throws -> Corpus {
        guard (0...20_000_000).contains(count), (0...100).contains(hitPercent) else {
            throw SearchError.invalidRequest("count must be 0...20000000 and hit-percent 0...100")
        }
        var builder=SnapshotBuilder(reserving:count), state=seed
        for i in 0..<count {
            // SplitMix64; deterministic even with a zero seed.
            state &+= 0x9e3779b97f4a7c15
            var random=state
            random=(random ^ (random >> 30)) &* 0xbf58476d1ce4e5b9
            random=(random ^ (random >> 27)) &* 0x94d049bb133111eb
            random ^= random >> 31
            let selected=Int(random % 100)<hitPercent
            let name:String
            if selected {
                switch (random >> 8) % 8 {
                case 0: name="needle"
                case 1: name="NEEDLE-\(i).txt"
                case 2: name="report-needle-\(i).pdf"
                case 3: name="beneedle\(i).dat"
                case 4: name="项目-needle-\(i).swift"
                case 5: name="\(i)-needle-middle-needle.txt"
                case 6: name="needleman-\(i).png"
                default: name="long-" + String(repeating:"x",count:96) + "-needle-\(i).txt"
                }
            } else { name="asset-\(i)-\(random & 0xffff).txt" }
            try builder.append(name:name,kind:i%20==0 ? 4:3)
        }
        return Corpus(snapshot:builder.finish(),paths:nil,label:"synthetic-v1-\(count)-\(hitPercent)p",seed:seed)
    }

    public static func semantic() throws -> Corpus {
        var builder=SnapshotBuilder()
        let names=["", "readme", "README.md", "breadme", "a-readme", "ab", "cd", "abc", "bcd",
            "文档.txt", "项目计划.pdf", "café", "cafe\u{301}", "ÉCOLE", "école", "👨‍👩‍👧‍👦.png",
            "a*b?.txt", "two words", "[draft]", "İstanbul", "ß", ".hidden", "needle", "NEEDLE",
            "xneedle-needle", "xneedlez", "a/needle", "needle-ending", "n", "e", "日本語.txt"]
        for (i,name) in names.enumerated() { try builder.append(name:name,kind:UInt8(i%9)) }
        return Corpus(snapshot:builder.finish(),paths:nil,label:"semantic-v1",seed:nil)
    }

    /// Strict for benchmark validation; interactive search may return explicitly partial coverage.
    public static func directory(_ path: String, limit: Int = 1_000_000,
                                 policy: DirectoryScanPolicy = .strict) throws -> Corpus {
        guard limit > 0 else { throw SearchError.invalidRequest("Directory limit must be positive") }
        // POSIX realpath preserves /private/var, unlike Foundation's alias shortening.
        // Only the selected root is resolved; descendant links are not traversed.
        guard let resolved=realpath(path,nil) else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
        defer { free(resolved) }
        let root=URL(fileURLWithPath:String(cString:resolved))
        var isDirectory:ObjCBool=false
        guard FileManager.default.fileExists(atPath:root.path,isDirectory:&isDirectory),isDirectory.boolValue else {
            throw SearchError.invalidRequest("Root must be an existing directory")
        }
        var failure:Error?
        var report = DirectoryScanReport()
        guard let enumerator=FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isDirectoryKey],options:[],errorHandler:{ url,error in
            // An unreadable root is a failed request, never an empty successful search.
            if policy == .strict || url.standardizedFileURL.path == root.standardizedFileURL.path {
                failure = error
                return false
            }
            report.record(url: url, error: error)
            return true
        }) else {
            throw SearchError.invalidRequest("Cannot enumerate directory")
        }
        var paths:[String]=[]
        for case let url as URL in enumerator {
            if paths.count >= limit {
                if policy == .strict { throw SearchError.invalidRequest("Directory exceeds --limit; refusing a silently truncated corpus") }
                report.reachedLimit = true
                break
            }
            paths.append(url.path)
        }
        if let failure { throw failure }
        paths.sort()
        var builder=SnapshotBuilder(reserving:paths.count)
        for path in paths {
            let name=URL(fileURLWithPath:path).lastPathComponent
            let ext=(name as NSString).pathExtension.lowercased()
            try builder.append(name:name,kind:["png","jpg","jpeg","heic"].contains(ext) ? 4:3)
        }
        return Corpus(snapshot:builder.finish(),paths:paths,label:root.path,seed:nil,scanReport:report)
    }
}
