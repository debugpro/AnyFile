import Foundation
import SearchCore
import BenchmarkSupport
import FileIndex

struct Arguments {
    let command:String
    let values:[String:String]
    let flags:Set<String>
    init() throws {
        let args=Array(CommandLine.arguments.dropFirst())
        command=args.first ?? "help"
        var values:[String:String]=[:],flags=Set<String>(),i=1
        let toggles:Set<String>=["--verify","--strict","--json","--live"]
        let valued:Set<String>=["--count","--hit-percent","--seed","--query","--kind","--top","--runs","--workers","--chunk-size","--root","--limit","--output","--db","--reconcile-seconds"]
        while i<args.count {
            let key=args[i]
            if toggles.contains(key) { flags.insert(key);i+=1 }
            else if valued.contains(key),i+1<args.count { values[key]=args[i+1];i+=2 }
            else { throw SearchError.invalidRequest("Unknown or incomplete option: \(key)") }
        }
        self.values=values;self.flags=flags
    }
    func integer(_ key:String,_ fallback:Int,range:ClosedRange<Int>) throws -> Int {
        guard let text=values[key] else { return fallback }
        guard let n=Int(text),range.contains(n) else { throw SearchError.invalidRequest("\(key) must be in \(range)") }
        return n
    }
}

struct Series:Codable {
    let mode:String
    let runs:Int
    let p50Ms:Double
    let p95Ms:Double
    let minMs:Double
    let total:Int
    let retainedBytes:Int
    let sampleMetrics:SearchMetrics?
    let samplesMs:[Double]
}
struct Report:Codable {
    let operatingSystem:String
    let architecture:String
    let logicalCPUCount:Int
    let physicalMemoryBytes:UInt64
    let corpusBuildMs:Double
    let schemaVersion:Int
    let date:String
    let corpus:String
    let seed:UInt64?
    let entries:Int
    let query:String
    let kind:UInt8?
    let topK:Int
    let workers:Int
    let chunkSize:Int
    let snapshotColumnBytes:Int
    let verified:Bool
    let normalization:String
    let ranking:String
    let notes:[String]
    let series:[Series]
}
func percentile(_ samples:[Double],_ q:Double)->Double {
    let sorted=samples.sorted();return sorted[max(0,Int(ceil(Double(sorted.count)*q))-1)]
}

func main() throws {
    let args=try Arguments()
    if args.command=="help" {
        print("""
        searchbench index --root PATH [--db DIRECTORY] [--limit N] [--strict]
        searchbench compact [--db DIRECTORY]
        searchbench status [--db DIRECTORY] [--json] [--verify]
        searchbench search --query TEXT [--db DIRECTORY] [--top K] [--strict]
        index builds a persistent snapshot; search without --root never rescans.
        Default storage: ~/Library/Application Support/AnyFile/Index
        searchbench serve [--root PATH] [--db DIRECTORY] [--limit N] [--strict]
                          [--reconcile-seconds N]
        searchbench search --live --query TEXT [--db DIRECTORY] [--json]
        searchbench status --live [--db DIRECTORY] [--json]
        serve watches and reconciles before accepting queries; Ctrl-C stops it.
        Without --live, search reads the latest durable snapshot from disk.

        searchbench verify [--root PATH | --count N] [--query TEXT]
        searchbench bench [--count N] [--hit-percent 1|50|99] [--query TEXT]
                          [--kind N] [--top K] [--workers N] [--runs N]
                          [--chunk-size N] [--verify] [--output FILE]
        searchbench search --root PATH --query TEXT [--top K] [--limit N] [--strict]
        Search continues past unreadable descendants and reports partial coverage.
        --strict fails on scan errors or limits. Bench/verify always use strict scans.
        Literal basename matching only. Empty query matches all. No query syntax yet.
        """);return
    }
    guard ["verify","bench","search","index","status","serve","compact"].contains(args.command) else { throw SearchError.invalidRequest("Unknown command") }
    if try liveCommand(args) { return }
    if try persistentCommand(args) { return }
    #if DEBUG
    if args.command == "bench" { throw SearchError.invalidRequest("Benchmarks require a release build: scripts/swift.sh build -c release") }
    #endif
    let n=try args.integer("--count",args.command=="bench" ? 1_000_000:20_000,range:0...20_000_000)
    let hits=try args.integer("--hit-percent",99,range:0...100)
    let seed=try args.integer("--seed",42,range:0...Int.max)
    let top=try args.integer("--top",100,range:0...10_000)
    let runs=try args.integer("--runs",20,range:1...10_000)
    let workers=try args.integer("--workers",ProcessInfo.processInfo.activeProcessorCount,range:1...64)
    let chunk=try args.integer("--chunk-size",65_536,range:64...1_048_576)
    let kind=try args.values["--kind"].map { _ in UInt8(try args.integer("--kind",0,range:0...8)) }
    let request=try SearchRequest(literal:args.values["--query"] ?? "needle",kind:kind,topK:top)
    let buildBegan=monotonicMilliseconds()
    let corpus:Corpus
    if let root=args.values["--root"] {
        let policy: DirectoryScanPolicy = args.command == "search" && !args.flags.contains("--strict") ? .bestEffort : .strict
        if args.command == "search" { fputs("Scanning \(root)...\n", stderr) }
        corpus=try Corpora.directory(root,limit:try args.integer("--limit",1_000_000,range:1...20_000_000),policy:policy)
    } else { corpus=try Corpora.synthetic(count:n,hitPercent:hits,seed:UInt64(seed)) }
    let buildMs=monotonicMilliseconds()-buildBegan
    let snapshot=corpus.snapshot
    let configurations:[(String,EngineConfiguration)]=[
        ("adaptive-simd",EngineConfiguration(kernel:.simd,storage:.adaptive,chunkSize:chunk,workers:workers)),
        ("array-simd",EngineConfiguration(kernel:.simd,storage:.array,chunkSize:chunk,workers:workers)),
        ("adaptive-scalar",EngineConfiguration(kernel:.scalar,storage:.adaptive,chunkSize:chunk,workers:workers)),
    ]
    if args.command=="search" {
        if let report = corpus.scanReport {
            fputs("Scanned \(snapshot.count) entries; scan/build=\(String(format: "%.1f", buildMs))ms; coverage=\(report.isPartial ? "partial" : "no-reported-errors")\n", stderr)
            if report.errorCount > 0 {
                fputs("warning: \(report.errorCount) scan errors; inaccessible or failed entries were skipped. Results cover scanned entries only.\n", stderr)
                for issue in report.issueSamples {
                    fputs("  skipped \(issue.path): \(issue.message)\n", stderr)
                }
                if report.errorCount > report.issueSamples.count {
                    fputs("  ... \(report.errorCount - report.issueSamples.count) additional errors omitted.\n", stderr)
                }
            }
            if report.reachedLimit {
                fputs("warning: --limit reached; remaining entries were not scanned. Increase --limit or narrow --root.\n", stderr)
            }
        }
        let result=try CompactSearchEngine(configuration:configurations[0].1).search(request,snapshot:snapshot)
        for hit in result.top {
            let row=Int(hit.entryID-1)
            print("\(hit.rank)\t\(corpus.paths?[row] ?? snapshot.name(at:row))")
        }
        let coverage = corpus.scanReport?.isPartial == true ? "partial" : "no-reported-errors"
        print(String(format:"total=%d engine=%.3fms retained=%d bytes coverage=%@",result.totalCount,result.metrics.totalMs,result.metrics.retainedBytes,coverage));return
    }
    let shouldVerify=args.command=="verify" || args.flags.contains("--verify")
    let expected=shouldVerify ? ReferenceEngine.search(request,snapshot:snapshot):nil
    if let expected {
        for (_,configuration) in configurations {
            let result=try CompactSearchEngine(configuration:configuration).search(request,snapshot:snapshot)
            try ReferenceEngine.validate(result,against:expected)
        }
    }
    if args.command=="verify" {
        print("PASS: \(snapshot.count) entries; all identities and Top \(top) agree with independent reference in 3 modes")
        return
    }
    var samples=[[Double]](repeating:[],count:configurations.count),last=[ResultHandle?](repeating:nil,count:configurations.count)
    for (_,configuration) in configurations { _=try CompactSearchEngine(configuration:configuration).search(request,snapshot:snapshot) }
    // Rotate mode order; each old result is released before starting the next sample.
    for run in 0..<runs {
        for step in configurations.indices {
            let i=(run+step)%configurations.count
            last[i]=nil
            let result=try CompactSearchEngine(configuration:configurations[i].1).search(request,snapshot:snapshot)
            samples[i].append(result.metrics.totalMs);last[i]=result
        }
    }
    var series:[Series]=[]
    for i in configurations.indices {
        let result=last[i]!
        series.append(Series(mode:configurations[i].0,runs:runs,p50Ms:percentile(samples[i],0.5),p95Ms:percentile(samples[i],0.95),
            minMs:samples[i].min()!,total:result.totalCount,retainedBytes:result.metrics.retainedBytes,sampleMetrics:result.metrics,samplesMs:samples[i]))
    }
    #if arch(arm64)
    let architecture="arm64"
    #else
    let architecture="x86_64"
    #endif
    let report=Report(operatingSystem:ProcessInfo.processInfo.operatingSystemVersionString,
        architecture:architecture,logicalCPUCount:ProcessInfo.processInfo.activeProcessorCount,
        physicalMemoryBytes:ProcessInfo.processInfo.physicalMemory,corpusBuildMs:buildMs,schemaVersion:2,date:ISO8601DateFormatter().string(from:Date()),corpus:corpus.label,seed:corpus.seed,
        entries:snapshot.count,query:request.literal,kind:request.kind,topK:top,workers:workers,chunkSize:chunk,
        snapshotColumnBytes:snapshot.columnBytes,verified:shouldVerify,normalization:"NFC + lowercase + NFC; literal UTF-8 substring",
        ranking:"exact > prefix > delimiter boundary > substring; EntryID ascending tie break",
        notes:["Release hot-engine timings; no GUI, filesystem scan or corpus construction included.",
               "The three engine modes have identical semantics and ranking.",
               "retainedBytes describes result allocations, not process RSS or peak temporary memory.",
               "Synthetic basename-only snapshot is not the production filesystem index."],series:series)
    let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
    let json=try encoder.encode(report)
    if let output=args.values["--output"] { try json.write(to:URL(fileURLWithPath:output),options:.atomic) }
    print("mode\tcount\tp50_ms\tp95_ms\tretained_bytes")
    for item in series { print(String(format:"%@\t%d\t%.3f\t%.3f\t%d",item.mode,item.total,item.p50Ms,item.p95Ms,item.retainedBytes)) }
}
do { try main() } catch { fputs("error: \(error)\n",stderr);exit(1) }
