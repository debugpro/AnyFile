# AnyFile

Native macOS filename search with a persistent local index and an independent background indexer. Searches run locally, without Spotlight.

Requires **macOS 14 or later**. Tested on Apple Silicon. This is an early preview; full-disk indexing, memory use and update latency are still being optimized. Content search and pinyin search are not implemented.

## Features

- Search the whole Mac by default, or choose a directory. Coverage depends on filesystem permissions.
- Find part of a filename, or use `*` and `?` to match a complete filename.
- Scroll through all matches without a 500-result cap.
- Click column headings to sort by name, location, size or modification time. Names use natural numeric order.
- Keep indexing in the background after closing the search app.
- Restore the saved index and recover offline changes from filesystem event history when available.

The engine uses compact memory-mapped snapshots, incremental updates and native filename-matching kernels with ARM64 NEON acceleration. These implementation choices are not a guarantee of whole-disk indexing time or application memory use.

## Setup and permissions

Keep `AnyFile.app` in a writable location. On first launch, follow the Full Disk Access instructions. macOS may also require background activity permission under **System Settings → General → Login Items & Extensions**.

If protected locations are missing from a background index, allow Full Disk Access for the nested **AnyFile Indexer** as well; the app menu can reveal it in Finder.

The app starts or connects to background indexing automatically. Closing its window or choosing **Quit AnyFile** leaves indexing running. Choose **Quit AnyFile and Stop Indexing** to stop both.

## Index storage and upgrades

Search changes are published in memory, with ordinary updates committed in batches every 180 seconds or earlier under capacity pressure. Continuously verified local read-only volumes avoid repeated online scans; unjournaled volumes are still repaired on reopen. An orderly indexer shutdown commits remaining changes. After an unexpected exit, filesystem event history recovers changes not yet committed when that history is available.

The index lives in `AnyFileIndex` beside the app, outside its signed bundle. Stop the old background indexer before replacing the app, and keep the replacement in the same location to reuse that index. Ad hoc signing can cause the access setup reminder to appear again after an upgrade.

**Upgrading from the public 0.2.41 release requires a clean index rebuild:**

1. In the old app, choose **Quit AnyFile and Stop Indexing**.
2. Delete the old `AnyFileIndex` folder. This removes the index and background configuration, not your original files.
3. Replace the app, reopen it and follow the access instructions.

The index format is unchanged between 0.2.59 and 0.2.76; those upgrades do not require deleting `AnyFileIndex`. Future compatibility requirements will be documented with the relevant release.

## Build and package

Install Xcode or Command Line Tools with Swift 5.10 or later:

```sh
git clone https://github.com/debugpro/AnyFile.git
cd AnyFile
/bin/sh scripts/build-app.sh
```

This builds `dist/AnyFile.app`, including its background indexer, for the host architecture. Both bundles are ad hoc signed by default; the preview is not Apple-notarized. Binaries and indexes are not committed to this repository.

To build separately without replacing an existing app:

```sh
APP_OUTPUT="$PWD/.build/preview/AnyFile.app" /bin/sh scripts/build-app.sh
```

Package an existing signed app:

```sh
/bin/sh scripts/package-app.sh dist/AnyFile.app dist/AnyFile-macOS.zip
```

The packaging script verifies extracted contents, executable permissions and signatures. It preserves the existing signature; it does not add Developer ID signing or notarization.

## Tests

Run the full regression suite:

```sh
./scripts/swift.sh test -c release
```

After building the app, check its packaged service and background helper:

```sh
python3 scripts/test-app-service.py
python3 scripts/test-background-agent.py \
  --app dist/AnyFile.app \
  --output .build/background-agent-validation
```

These checks use disposable sources and indexes. The background-helper check does not register a system login item; use a fresh output path for each run. Run permission tests without `sudo`.

The development CLI provides filesystem checks and synthetic engine benchmarks:

```sh
./scripts/swift.sh build -c release --product searchbench
python3 scripts/test-scan-cli.py
python3 scripts/test-persistence-cli.py
.build/release/searchbench help
```

Synthetic engine measurements exclude whole-disk traversal and GUI latency. Regression tests and opt-in benchmarks live in `Tests`; their environment flags and workload definitions are documented in the test sources.

For a read-only I/O recording of an existing background indexer:

```sh
xcrun clang -O2 -dynamiclib scripts/process-usage.c -o .build/libprocess-usage.dylib
python3 scripts/monitor-index-io.py --pid INDEXER_PID --db /path/to/AnyFileIndex/root-index \
  --duration 86400 --output .build/index-io.jsonl
```

Use the index directory shown in the app's index details. The recorder never starts or stops indexing and creates a new output file. System process I/O counters differ from SSD NAND wear. `indexPayloadBytesWritten` counts encoded index payload only, excluding SQLite and filesystem overhead. Short synthetic workloads do not establish daily background I/O. Add `--include-paths` to record up to 32 local directory counters for diagnosis; omit it when sharing logs.

## Source layout

| Directory | Purpose |
|---|---|
| `Sources/AnyFileApp`, `Sources/AnyFileIndexer` | Native GUI and independent background indexer |
| `Sources/AnyFileRuntime`, `Sources/AnyFileProtocol` | Launch configuration and app/service communication |
| `Sources/FileIndex` | Traversal, persistence, stable identities and FSEvents |
| `Sources/SearchCore`, `Sources/CSearchKernels` | Compact search snapshots and native matching kernels |
| `Sources/CFilesystemSupport`, `Sources/CSQLite` | macOS compression and SQLite bindings |
| `Sources/BenchmarkSupport`, `Sources/SearchBench` | Test data, reference interpreter and development CLI |
| `Tests`, `scripts`, `Resources` | Regression tests, build tools and bundle metadata |

## Dependencies

The Swift package has no external package dependencies. It uses SQLite and libarchive supplied by macOS, the platform Swift runtime, C/POSIX interfaces and Apple frameworks. Benchmark utilities are separate targets and are not linked into the app.
