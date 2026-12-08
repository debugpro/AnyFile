# AnyFile

Native macOS filename search with a persistent local index and an independent background indexer.

Current source preview: **0.2.65 / build 67**. Requires macOS 14 or later. The preview has been tested on Apple Silicon. This repository contains source, build scripts and regression tests; application binaries and indexes are not committed.

## Upgrading from the 0.2.41 release

**A clean index rebuild is required when upgrading from the previously published 0.2.41 release to this 0.2.61 preview.** The on-disk index structure has changed since 0.2.41. For this release upgrade, start with a fresh index rather than reusing the old `AnyFileIndex` folder.

1. In the old app, choose **Quit AnyFile and Stop Indexing**. Closing the window or choosing **Quit AnyFile** alone leaves the background indexer running.
2. Delete the old `AnyFileIndex` folder beside the app. This removes AnyFile's index and background configuration; it does not delete your original files.
3. Replace the old app with the new version, open it, follow the access instructions, and let it build a new index.

This is the upgrade procedure for the public 0.2.41 release. The reader retains support for several older internal formats, but that is not a guarantee of seamless migration from every preview. Index formats did not change between 0.2.59 and 0.2.61, so users already on those previews do not need to rebuild solely for this update. Ad hoc signing can cause the access setup reminder to appear again after an upgrade, even when an existing index can be restored.

## 0.2.65 update

Known file additions and removals publish before a required full reconciliation starts or retries, rather than being discarded with the watcher inbox. Shallow directory events received during a sweep are replayed against its candidate instead of automatically invalidating it and starting another sweep. Dropped events and ambiguous coverage still require repair, and pending repairs retain non-resumable recovery cursors.

The saved-index format is unchanged. Keep your existing `AnyFileIndex`.

## 0.2.64 update

Precise file changes can now update search results while a background full reconciliation is invalidated and waiting to retry. Known changes in the same callback as a dropped-event notification are retained within the existing bounded inbox. Unknown history still requires a complete repair; intermediate updates keep a non-resumable recovery cursor so they cannot hide missed events after a restart. This fixes a path where a deleted file could remain searchable until the full repair completed.

The saved-index format is unchanged. Keep your existing `AnyFileIndex`.

## 0.2.63 update

The search app checks index status every 250 ms instead of every second. Automatic result refresh uses the latest query cost: fast unsorted searches have a 100 ms minimum cooldown, sorted searches a 250 ms minimum, and expensive queries back off up to two seconds. Failed refreshes retain a two-second cooldown. Existing results remain visible while replacements load, and the timing shown for a user's explicit search remains fixed. These scheduling intervals are not an end-to-end filesystem-to-screen latency guarantee.

The saved-index format is unchanged. Keep your existing `AnyFileIndex`.

## 0.2.62 update

Pure deletion queues with more than 128 independent missing scopes publish in batches, yielding between transactions. Intermediate commits retain the preceding durable event cursors so a restart can replay unfinished work. New events invalidate the deletion-only plan; mixed changes and directory-move processing remain together. Single large subtrees and dropped-event repairs are not divided by this policy.

**The saved-index format is unchanged from 0.2.61. No index reset is needed when upgrading from 0.2.59–0.2.61 for this update.** Each batch uses the existing manifest, segment and recovery encodings.

## Changes since 0.2.41

- Separate GUI and background indexer executables; indexing continues after the search app closes.
- More compact index storage, transaction packs and durable incremental updates.
- Lower temporary memory use during large updates and compaction.
- Faster native filename matching and natural-name sorting, with ARM64 NEON kernels and reusable result orders.
- Coalesced nested event bursts in 0.2.61 to reduce full rescans after bulk file changes. Explicit dropped events still trigger a safe reconciliation.

## Features

- Search the whole Mac by default, or choose a directory. Coverage depends on filesystem permissions.
- Search part of a filename, or use `*` and `?` to match the complete filename. `?` matches one Unicode character.
- Scroll through all matches without a 500-result cap.
- Keep results in index order until a column heading is clicked. Name sorting uses natural numeric order.
- Complete unsorted results use an implicit row range instead of allocating a coordinate for every file. Filtered and sorted results retain compact coordinates.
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
./scripts/swift.sh build -c release --product AnyFileIndexer
```

## Permissions and index storage

On first setup, follow the app's Full Disk Access instructions. macOS may also require permission for background activity under **System Settings → General → Login Items & Extensions**. If protected locations are missing from a background index, allow Full Disk Access for the nested **AnyFile Indexer** as well; the app menu can reveal it in Finder.

The index is stored in `AnyFileIndex` beside the app, outside its signed bundle. Keep the app in a writable location. To reset an index deliberately, first choose **Quit AnyFile and Stop Indexing**. Closing the search window alone does not stop the writer.

Version 0.2.58 can read existing indexes without a rebuild and keeps the 0.2.43 index format. Large indexes group small updates into transaction packs to reduce full-index rewrites. Small transactions share one durable SQLite commit with the manifest and recovery cursor; manifests use a compact binary encoding after journal migration. Previews older than 0.2.43 cannot read these newer saved indexes; use 0.2.43 or later, or deliberately rebuild if downgrading. Upgrade/downgrade checks between 0.2.57 and 0.2.58 preserve complete sorted rows and stable IDs, including offline changes. Stop the old background writer before replacing the app; keep `AnyFileIndex`.

Version 0.2.58 bounds temporary change-path capture to 16,384 paths or 4 MiB of UTF-8 path data. Larger updates switch to a complete comparison of immutable tree generations using compact local coordinates. This bounds the temporary journal, not the number of indexed files or changes. Metadata-only reconciliations can use verified changed-record selections; uncertain or structural changes retain the complete comparison. Filesystem traversal, scan-record storage and commit validation also avoid retaining duplicate full-path collections. These changes do not establish a whole-application memory target or a cold-start performance guarantee.

Version 0.2.60 streams validated, ordered change paths and counts their exact encoded size before compaction. Eligible large mixed updates avoid allocating an encoded update payload that would immediately be discarded. Full validation, stable file identities, directory-move compression and saved-index compatibility remain in place. Saved-index and IPC formats are unchanged. Whole-application memory and cold full-disk startup remain separate acceptance targets.

Version 0.2.54 builds the GUI and background indexer as separate executables. A shared protocol target owns the canonical IPC value types and client transport, so the GUI does not link the file-scanning engine. The indexer keeps its menu bar and persistent background lifecycle. Source runs require both `AnyFile` and the sibling `AnyFileIndexer`; the build script packages both. Existing diagnostic service entrypoints forward without changing the process ID or parent ownership.

If the time-based FSEvents lookup returns no start cursor before a required full scan, AnyFile can obtain a real per-device event ID using a temporary marker in its private index directory on the same volume. The marker is removed, and normal saved-index restoration creates no marker. Failed delivery, changed journal identity, or storage on another volume leaves the checkpoint non-resumable; AnyFile never substitutes a system-wide event ID for a volume cursor.

Initial scans retain metadata and file observations in shared, lossless blocks of 128 records instead of two expanding all-row arrays. Parent validation uses a directory bitmap, and cross-device detection uses an exact device-range summary. Only a bounded record block stays uncompressed during scanning; the saved index format is unchanged.

## Package

Package an existing signed app:

```sh
/bin/sh scripts/package-app.sh \
  dist/AnyFile.app \
  dist/AnyFile-0.2.60-macOS-arm64.zip
```

The filename above assumes an Apple Silicon build. The build script targets the host architecture; packaging does not convert architectures. The packaging script extracts the ZIP and verifies its contents, executable permissions and signatures. Developer ID signing and notarization remain release work.

## Test

Run the full regression suite:

```sh
./scripts/swift.sh test -c release
```

For an opt-in disk-write workload with a disposable 200,000-entry index and 1,100 small updates:

```sh
ANYFILE_DISK_WRITE_BENCHMARK=1 ./scripts/swift.sh test -c release --filter DiskWriteWorkloadTests
```

The report separates segment payload bytes from journal payload bytes; both exclude SQLite and filesystem overhead. It also reports full-base rewrites and saved-index recovery time; it is not a whole-disk or SSD endurance measurement.

For kernel I/O counters and a fresh-process recovery/memory sample at one million entries:

```sh
xcrun clang -O2 -dynamiclib scripts/process-usage.c -o .build/libprocess-usage.dylib
ANYFILE_DISK_WRITE_BENCHMARK=1 ANYFILE_WRITE_ENTRY_COUNT=1000000 \
  ANYFILE_PROCESS_IO_LIBRARY="$PWD/.build/libprocess-usage.dylib" \
  ANYFILE_PROCESS_MEMORY_LIBRARY="$PWD/.build/libprocess-usage.dylib" \
  ./scripts/swift.sh test -c release --filter DiskWriteWorkloadTests
```

The recovery child reads the saved synthetic index in a new process. Its memory figures exclude the GUI and FSEvents; OS caches are uncontrolled. Report RSS and physical footprint separately.

To measure initial publication and complete browse results in a fresh test process:

```sh
ANYFILE_INITIAL_MEMORY_BENCHMARK=1 \
  ANYFILE_PROCESS_MEMORY_LIBRARY="$PWD/.build/libprocess-usage.dylib" \
  ./scripts/swift.sh test -c release --filter InitialMemoryWorkloadTests
```

This uses one million synthetic entries by default (`ANYFILE_INITIAL_ENTRY_COUNT` changes the count). It covers scan-column allocation, canonical ordering, durable publication and unsorted/name-sorted results. It excludes directory traversal, GUI and FSEvents. Keep the publication peak separate from the later verification phase and distinguish RSS from physical footprint.

Version 0.2.45 gives indexing queues a bounded autorelease lifetime and requests allocator cache reclamation after large startup, full-reconciliation and compaction tasks finish. It leaves live snapshots and mapped index pages available. This runs once after a large task, rather than on a timer or in the query/single-file update path.

For allocator attribution in the synthetic benchmark, set `ANYFILE_INITIAL_HEAP_DIAGNOSTICS=1`. Compare a fresh run with `ANYFILE_INITIAL_SKIP_RELIEF=1` against one without it; the diagnostic reports live/allocated heap bytes, RSS, physical footprint and reclamation time. Reclaimable allocator pages can contribute to RSS without contributing the same amount to physical footprint. These measurements do not establish a whole-application memory target.

Version 0.2.46 keeps adaptive kernel match sets through unsorted browsing, with rank/select for arbitrary pages. Sparse results and sorted coordinates use four-byte packed addresses when the page layout fits; unusual layouts retain full-width addresses. Identical queries share their result storage, and selective unsorted refinements filter the prior immutable candidate set.

For an end-to-end browse workload on an owned, inactive synthetic index:

```sh
ANYFILE_ADAPTIVE_BENCHMARK=1 ANYFILE_ADAPTIVE_DB="/absolute/path/to/owned-index" \
  ANYFILE_PROCESS_MEMORY_LIBRARY="$PWD/.build/libprocess-usage.dylib" \
  ./scripts/swift.sh test -c release --filter AdaptiveBrowseMemoryTests
```

It reports result storage, complete coordinate hashes, construction/refinement latency, random 512-row page latency, RSS and physical footprint. It excludes traversal, GUI and FSEvents. Sorted output currently uses a full-width temporary sort buffer before packing; measure its peak separately from retained result storage.

Version 0.2.47 merges sparse edits into the existing canonical page order using compact source coordinates. It avoids constructing and sorting a full path dictionary for ordinary page edits, and materializes fallback paths only when needed. Sequential duplicate edits and Unicode canonical spelling aliases retain the established behavior. Saved-index formats and durability checks are unchanged.

Version 0.2.48 prepares bounded name batches on directory workers, then copies validated byte/offset columns under the shared append lock. This moves Unicode normalization out of the serialized append stage while preserving parent-before-child coordinates, descriptor limits, coverage and strict/best-effort behavior. Unicode-heavy traversal benefits more than ASCII-heavy traversal; this is not a whole-disk timing guarantee.

Version 0.2.49 publishes the initial searchable index without waiting for compression. In the background service, an idle task uses an APFS clone to prepare native filesystem compression for immutable mapped bases of at least 4 MiB. Background compactions can also compress their unpublished output on APFS/HFS+. A separate staging inode is adopted only after checking its logical length, embedded and recomputed checksum, at least 15% savings in filesystem-reported allocation, and a durability flush. Unsupported or restricted storage keeps the original layout. Idle installation preserves the exact logical bytes, manifest, recovery cursor and entry IDs, and replays newer committed updates before refreshing reader mappings. Existing saved indexes remain readable without rebuilding.

Native compression reduces disk allocation, not the logical file size. It does not establish a proportional reduction in physical memory. Idle work is attempted once per immutable base, not for each file update; it is mutually exclusive with background compaction. A failed or superseded candidate never replaces the active base. Compression streams through a 64 KiB input buffer using the macOS system libarchive; no third-party library implementation is bundled. Service shutdown cancels input streaming between chunks; system-library cleanup may finalize the private, discarded candidate before returning. Cancellation and the time budget are cooperative, not hard deadlines for filesystem calls. The system codec also maintains its own buffers and a block table; total memory is measured separately from the input buffer size.

Version 0.2.50 compiles filename patterns into native substring, prefix/suffix, scalar-gap and general wildcard plans. Matching and adaptive result collection are fused, and incremental narrowing intersects native result sets without a Swift callback for each filename. ARM64 NEON paths specialize single-byte and short-literal searches with bounded loads; long literals stay within individual filenames to avoid cross-name candidate amplification. Query syntax and saved-index formats are unchanged. As before, `?` consumes one Unicode scalar in the NFC/lowercase search key, rather than one UTF-8 byte or one extended grapheme cluster.

Version 0.2.51 assigns alternating background colors to reused visible row views instead of drawing the table-wide alternating background. This bounds stripe drawing to displayed rows during query replacement; sorting, selection, query syntax and saved indexes are unchanged.

Version 0.2.52 reuses one sorted result order and its exact coverage, with at most 32 MiB of reported coordinate and coverage storage. Object overhead and shared snapshot memory are measured separately. A first query sorts only its matches. Later broad queries match the current filename columns in parallel; an exact native subset check proves whether the saved order covers every new match. Covered results gather membership into adaptive position bits or sparse rows without another natural sort. Uncovered and rare queries use the ordinary sort path. The cache is invalidated when the snapshot, sort column or direction changes, cleared when all browse clients leave, and expires after two idle minutes. It never changes default index order, query syntax or the saved-index format. The candidate passed the native regression suite, packaged service/background checks and a 2,730,030-entry native GUI comparison on owned real files with synthetic names and layout. Whole-root cold indexing, Activity Monitor memory and full compositor appearance remain separate acceptance items.

Version 0.2.55 accelerates uncached natural-name sorts. It proves a shared literal prefix and fits numeric ranges into temporary keys in the existing hit buffer; key collisions still use exact natural ordering. Canonical contiguous layouts borrow normalized name columns once for a C comparator, including arbitrary-length digit runs and leading zeros. Fragmented and oversized layouts retain the general comparator. No permanent per-file field, saved-index format or query syntax changes. Independent order tests, native memory-safety checks and matched uncached benchmarks cover numeric, Unicode, mixed, long-prefix and real Xcode names. These are engine measurements, separate from GUI latency and whole-disk cold startup.

Version 0.2.56 adaptively refines large natural-name key collisions within the existing hit buffer on canonical contiguous layouts. Integer keys first separate groups whose relative order is already proven; each useful large group gets its own complete prefix/range proof. Refinement has a fixed depth bound and always finishes residual collisions with exact comparison and canonical path ties. A bounded sample selects between this path and the existing adaptive comparator; full candidate-group bounds include numeric outliers before that choice. Small, diverse, already ordered or poorly split inputs keep the original comparison path. No permanent per-file column, query syntax or saved-index format changes.

Version 0.2.57 rebinds shared records through immutable parent/name descriptors and bounds spare capacity in sparse record overlays. Mapped or projected record pages use deletion bits instead of empty record payloads; ordinary owned pages keep their direct readers. One combined presence check handles unchanged rows. Directory move encoding and replay use a temporary component-prefix index and bounded canonical subtree visits while retaining the original overlap, Unicode, identity and durability checks. These changes do not alter saved-index or IPC formats.

On one owned 2,730,030-entry saved-index comparison, 64 continuous updates with 32 live generations of incremental entries and two old query leases reduced median commit time from 3.71 s to 1.71 s; the new core update peak was about 136 MB. A separate half-file deletion case reduced its peak from 594 MB to 503 MB. Complete contents, observations, stable IDs, recovery and all four sorts in both directions were checked. These are synthetic core-update workloads with uncontrolled caches, not whole-disk traversal, application memory or latency-percentile guarantees. Dense update peaks still exceed the 300 MB core target.

The opt-in `NativeFilenameWorkloadTests` benchmark uses `ANYFILE_FILENAME_BENCHMARK=1` and `ANYFILE_ADAPTIVE_DB` pointing to an owned saved mapped index. It verifies all coordinates against an independent regex oracle and compares native narrowing with a fresh search. Oracle work is outside the reported query timings; its memory allocations remain part of the test process lifetime. These component measurements do not establish whole-disk indexing time, GUI latency or a whole-application memory budget.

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
| `Sources/AnyFileIndexer` | Independent indexing process and menu bar agent |
| `Sources/AnyFileRuntime` | Shared launch configuration and helper dispatch |
| `Sources/AnyFileProtocol` | IPC values and client transport |
| `Sources/FileIndex` | Traversal, persistence, stable identities, FSEvents and local IPC |
| `Sources/SearchCore` | Compact filename snapshots, query execution and result handles |
| `Sources/CSearchKernels` | Byte matching, SIMD, compact results and cancellation |
| `Sources/CFilesystemSupport` | Bounded adapter to macOS filesystem compression |
| `Sources/CSQLite` | Binding to the macOS system SQLite library |
| `Sources/BenchmarkSupport` | Deterministic test data and an independent reference interpreter |
| `Sources/SearchBench` | Development CLI and engine benchmarks |
| `Tests` | Application, engine and persistent-index regression tests |
| `Resources` | Bundle metadata and the background service definition |
| `scripts` | Maintained build, packaging and regression entry points |

## Dependencies

The Swift package has no external package dependencies. The application uses the SQLite and libarchive libraries supplied by macOS, the platform Swift runtime, C/POSIX interfaces and Apple frameworks including AppKit, Foundation, CoreServices, CryptoKit, Security and ServiceManagement. Benchmark utilities are separate targets and are not linked into the app.
