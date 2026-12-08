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
        .executable(name: "AnyFileIndexer", targets: ["AnyFileIndexer"]),
    ],
    targets: [
        .target(name: "CSearchKernels", publicHeadersPath: "include"),
        .target(name: "CFilesystemSupport", publicHeadersPath: "include",
                linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "AnyFileProtocol"),
        .target(name: "SearchCore", dependencies: ["CSearchKernels", "AnyFileProtocol"]),
        .systemLibrary(name: "CSQLite"),
        .target(name: "FileIndex", dependencies: ["SearchCore", "CSQLite", "CFilesystemSupport", "AnyFileProtocol"]),
        .target(name: "BenchmarkSupport", dependencies: ["SearchCore"]),
        .executableTarget(name: "SearchBench", dependencies: ["SearchCore", "BenchmarkSupport", "FileIndex"]),
        .target(name: "AnyFileRuntime", dependencies: ["AnyFileProtocol"]),
        .executableTarget(name: "AnyFileApp", dependencies: ["AnyFileProtocol", "AnyFileRuntime"]),
        .executableTarget(name: "AnyFileIndexer", dependencies: ["SearchCore", "FileIndex", "AnyFileRuntime"]),
        .testTarget(name: "SearchCoreTests", dependencies: ["SearchCore", "BenchmarkSupport", "CSearchKernels"]),
        .testTarget(name: "FileIndexTests", dependencies: ["FileIndex", "SearchCore", "BenchmarkSupport"]),
        .testTarget(name: "AnyFileAppTests", dependencies: ["AnyFileApp", "FileIndex", "SearchCore", "AnyFileRuntime", "AnyFileProtocol"]),
    ]
)
