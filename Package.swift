// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AnyFile",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SearchCore", targets: ["SearchCore"]),
        .library(name: "FileIndex", targets: ["FileIndex"]),
        .executable(name: "searchbench", targets: ["SearchBench"]),
        .executable(name: "AnyFile", targets: ["AnyFileApp"]),
    ],
    targets: [
        .target(name: "CSearchKernels", publicHeadersPath: "include"),
        .target(name: "SearchCore", dependencies: ["CSearchKernels"]),
        .systemLibrary(name: "CSQLite"),
        .target(name: "FileIndex", dependencies: ["SearchCore", "CSQLite"]),
        .target(name: "BenchmarkSupport", dependencies: ["SearchCore"]),
        .executableTarget(name: "SearchBench", dependencies: ["SearchCore", "BenchmarkSupport", "FileIndex"]),
        .executableTarget(name: "AnyFileApp", dependencies: ["SearchCore", "FileIndex"]),
        .testTarget(name: "SearchCoreTests", dependencies: ["SearchCore", "BenchmarkSupport", "CSearchKernels"]),
        .testTarget(name: "FileIndexTests", dependencies: ["FileIndex", "SearchCore", "BenchmarkSupport"]),
        .testTarget(name: "AnyFileAppTests", dependencies: ["AnyFileApp", "FileIndex", "SearchCore"]),
    ]
)
