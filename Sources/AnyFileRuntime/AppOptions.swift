import Foundation
import Darwin
import AnyFileProtocol

public struct AppOptions {
    public var root: String?
    public var directory: String?
    public var query = ""
    public var restore = true
    public var service = false
    public var backgroundAgent = false
    public var parent: Int32?
    public var limit = 20_000_000
    public var reconcile = false

    public init(_ arguments: [String]) throws {
        var i = 0
        while i < arguments.count {
            let key = arguments[i]
            if key.hasPrefix("-psn_") { i += 1; continue }
            if key == "--index-service" { service = true; i += 1; continue }
            if key == "--background-agent" { backgroundAgent = true; i += 1; continue }
            if key == "--no-restore" { restore = false; i += 1; continue }
            if key == "--reconcile" { reconcile = true; i += 1; continue }
            guard ["--root", "--db", "--query", "--parent-pid", "--limit"].contains(key), i + 1 < arguments.count else {
                throw SearchError.invalidRequest("Unknown or incomplete option: \(key)")
            }
            let value = arguments[i + 1]
            switch key {
            case "--root": root = value
            case "--db": directory = value
            case "--query": query = value
            case "--limit":
                guard let number = Int(value), (1...20_000_000).contains(number) else { throw SearchError.invalidRequest("Invalid entry limit") }
                limit = number
            default:
                guard let pid = Int32(value), pid > 1 else { throw SearchError.invalidRequest("Invalid parent PID") }
                parent = pid
            }
            i += 2
        }
        guard !(service && backgroundAgent), !backgroundAgent || parent == nil else {
            throw SearchError.invalidRequest("Conflicting service modes")
        }
    }

    public func serviceOwner(parentPID: Int32 = getppid()) throws -> (root: String, directory: String, parent: Int32) {
        guard let root, let directory, let parent, parentPID == parent else {
            throw SearchError.invalidRequest("The index service requires its owning app")
        }
        return (root, directory, parent)
    }

}
