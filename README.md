# AnyFile

Native macOS filename search with a persistent local index and an independent background indexer.

Current source preview: **0.2.41 / build 43**. Requires macOS 14 or later. The preview has been tested on Apple Silicon. This repository contains source, build scripts and regression tests; application binaries and indexes are not committed.

## Features

- Search the whole Mac by default, or choose a directory. Coverage depends on filesystem permissions.
- Search part of a filename, or use `*` and `?` to match the complete filename. `?` matches one Unicode character.
- Scroll through all matches without a 500-result cap.
- Keep results in index order until a column heading is clicked. Name sorting uses natural numeric order.
- Open the app to start or connect to background indexing. Closing the window or choosing **Quit AnyFile** leaves indexing running.
- Choose **Quit AnyFile and Stop Indexing** to stop the current session. Opening AnyFile again starts background indexing automatically.
- Keep indexing and searches on your Mac, independently of Spotlight's search index.

This is an early filename-search preview. Full-disk startup, memory use and latency under continuous updates are still being optimized. Content search and pinyin search are not implemented.

## Build

Install Xcode or Command Line Tools with Swift 5.10 or later.

```sh
git clone https://github.com/debugpro/AnyFile.git
cd AnyFile
/bin/sh scripts/build-app.sh
```

The script builds `dist/AnyFile.app`, including its nested `AnyFileIndexer.app`, and signs both bundles. By default it uses an ad hoc signature. The preview is not Apple-notarized.

To create a separate build without replacing an existing app:

```sh
APP_OUTPUT="$PWD/.build/preview/AnyFile.app" /bin/sh scripts/build-app.sh
```

To build only the executable:

```sh
./scripts/swift.sh build -c release --product AnyFile
```

## Permissions and index storage

On first setup, follow the app's Full Disk Access instructions. macOS may also require permission for background activity under **System Settings → General → Login Items & Extensions**. If protected locations are missing from a background index, allow Full Disk Access for the nested **AnyFile Indexer** as well; the app menu can reveal it in Finder.

The index is stored in `AnyFileIndex` beside the app, outside its signed bundle. Keep the app in a writable location. To reset an index deliberately, first choose **Quit AnyFile and Stop Indexing**. Closing the search window alone does not stop the writer.

## Package

Package an existing signed app:

```sh
/bin/sh scripts/package-app.sh \
  dist/AnyFile.app \
  dist/AnyFile-0.2.41-macOS-arm64.zip
```

The filename above assumes an Apple Silicon build. The build script targets the host architecture; packaging does not convert architectures. The packaging script extracts the ZIP and verifies its contents, executable permissions and signatures. Developer ID signing and notarization remain release work.

## Test

Run the full regression suite:

```sh
./scripts/swift.sh test -c release
```

Build the development CLI and run filesystem/persistence checks:

```sh
./scripts/swift.sh build -c release --product searchbench
python3 scripts/test-scan-cli.py
python3 scripts/test-persistence-cli.py
```

After building the app, run the packaged-helper and independent background-helper checks:

```sh
python3 scripts/test-app-service.py
python3 scripts/test-background-agent.py \
  --app dist/AnyFile.app \
  --output .build/background-agent-validation
```

These scripts create disposable sources and indexes. The background-helper check launches a temporary helper without registering a system login item. Use a fresh output path for each run. The permission test must run without `sudo`.

The CLI also provides synthetic engine verification and benchmarks:

```sh
.build/release/searchbench verify --count 2000
.build/release/searchbench bench --count 100000 --runs 5 --verify
```

The benchmark compares our adaptive SIMD, array SIMD and adaptive scalar implementations against an independent reference interpreter. These are hot-engine measurements, not full-disk indexing or GUI latency measurements. `searchbench help` lists the indexing, searching and inspection commands.

## Source layout

| Directory | Purpose |
|---|---|
| `Sources/AnyFileApp` | AppKit GUI, onboarding, background lifecycle and app/service entry points |
| `Sources/FileIndex` | Traversal, persistence, stable identities, FSEvents and local IPC |
| `Sources/SearchCore` | Compact filename snapshots, query execution and result handles |
| `Sources/CSearchKernels` | Byte matching, SIMD, compact results and cancellation |
| `Sources/CSQLite` | Binding to the macOS system SQLite library |
| `Sources/BenchmarkSupport` | Deterministic test data and an independent reference interpreter |
| `Sources/SearchBench` | Development CLI and engine benchmarks |
| `Tests` | Application, engine and persistent-index regression tests |
| `Resources` | Bundle metadata and the background service definition |
| `scripts` | Maintained build, packaging and regression entry points |

## Dependencies

The Swift package has no external package dependencies. The application uses the SQLite library supplied by macOS, the platform Swift runtime, C/POSIX interfaces and Apple frameworks including AppKit, Foundation, CoreServices, CryptoKit, Security and ServiceManagement. Benchmark utilities are separate targets and are not linked into the app.
