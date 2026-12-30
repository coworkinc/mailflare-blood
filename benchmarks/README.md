# Mailflare on macOS

This snapshot compares the original Swift client with the Blood-backed client on an Apple M1 with 8 GiB of RAM, macOS 15.3.2, Xcode 16.4, Apple Swift 6.1.2 and Blood 0.0.23. Both clients use native Swift UI and a shared Rust mail core. The results reflect implementation differences, including batching, caching and Swift adapter work. They do not establish an overall language speedup.

## Findings

- At 10,000 messages, the largest absolute saving was nested smart-tab evaluation, from 212.02 to 108.23 ms. Today dropped from 36.14 to 1.76 ms. Unified unread and pagination also improved.
- CSV paging took 3.06 versus 36.66 ms, mbox export took 4.58 versus 40.25 ms, and the first pass over 1,000 HTML previews took 2.82 versus 20.53 ms with Blood versus Swift. Repeat previews and bulk grouping were close.
- Search merging took 3.23 versus 1.03 ms in the larger fixture. Inbox scope filtering and recipient parsing also regressed. Profile ID mapping, repeated array construction and filtering before passing rows across the bridge. The timings alone cannot isolate their costs.
- Fresh builds took 99.04 s for Blood and 93.55 s for Swift. Unchanged-source medians were 78.53 and 76.98 s. Build times varied substantially and the sample counts are small. Fresh bundles grew from 23.70 to 24.91 MiB.

## Reading the exports

The results directory contains a four-page graphs.pdf and individual PNGs, summary.csv, runtime-samples.csv and build-samples.csv. Each chart row has its own zero-based scale. Compare the two bars within a row. The summary uses the midpoint of the two central samples for even-sized medians and nearest rank for runtime p95. The console inbox tool uses nearest rank for both, so its p50 can differ slightly. Negative blood_change_pct means less time or space. For elapsed time, swift_over_blood above 1 means Blood finished faster. No combined score is calculated.

Runtime data contains 1,088 recorded calls excluding warmups. Blocks run Swift, Blood, Blood, Swift. No accounts, mail databases, live sync, startup, network, UI rendering or keychain operations are measured.

1. Inbox measurements use 1,000 and 10,000 deterministic rows. Each block warms each operation three times and measures 15 calls. The original private MailStore filtering, sorting, grouping and merging expressions are mirrored in InboxWorkloads.swift. Both variants compile the relevant model sources directly, including tab and recipient logic. Blood uses the production adapters. Both runners use the same synthetic folder lookup. Merging adds 20% server results with half overlapping. The runners compare ordered IDs, tab counts, parsed names and addresses, and groups normalized by account before timing.
2. Content measurements warm up twice and measure eight batches per block. The harness compiles the clients’ PreviewText and ChatFiles, redirects the attachment directory to scratch storage and extracts the MboxWriter actor with internal visibility. Fixtures include distinct HTML, immediate repeats, 10,000 CSV rows with quoted multiline fields and 2,500 matches, and 64 message files with eight duplicate IDs. CSV returns 50 rows after skipping 100 matches. File timings include local reads and mbox writes. All preview, page and mbox outputs matched across blocks. Fixture creation and result comparisons are outside the timers.
3. Both Xcode projects are copied into separate scratch directories with their own DerivedData and the same prebuilt mail core. Each round runs one fresh Release build followed by three unchanged-source builds per project, alternating variants. Round two reverses the order. Iteration zero denotes a fresh build. The apps retain their project settings, including deployment targets of 14.0 for Swift and 15.3 for Blood. Code signing is disabled. Compiler and filesystem caches are left in place. Xcode recompiled sources during repeated builds. Bundle bytes sum regular files excluding symlinks.

## Repeat from the mailflare-blood root

Keep mailflare-macos and mailflare-core alongside this project. The core requires its generated Swift bindings and macOS XCFramework. Use Apple Silicon, Xcode, Blood, Python 3, librsvg and Poppler. Keep the machine idle during timing. The runtime harnesses compile Swift with -Osize and whole-module optimization for macOS 15.3, and link the Blood release archive where applicable.

```sh
rtk mkdir -p build/bench/lib
rtk env SRCROOT="$PWD" DERIVED_FILE_DIR="$PWD/build/bench/lib" CONFIGURATION=Release sh scripts/build-blood.sh
rtk sh benchmarks/run-inbox.sh
rtk python3 benchmarks/content.py
rtk python3 benchmarks/build_apps.py
rtk python3 -B benchmarks/export.py
```

The first four benchmark steps produce inputs under build/bench. Export after all measurements finish. Export replaces the previous snapshot in benchmarks/results.

## Round 2 runs

`results/round2-runtime.csv` compares the Blood client before and after the round 2 speed changes, with the Swift original as a reference. It was timed on AC power with blocks ordered Swift, before, after, after, before, Swift. The `default` fixture repeats senders and subjects; `unique` sets `BENCH_UNIQUE_FIELDS=1`. To repeat a single variant, keep a copy of its Blood library and point the runner at it:

```sh
BENCH_BLOOD_LIB=<library folder> BENCH_INBOX_OUTPUT=<output folder> sh benchmarks/run-inbox.sh --prepare
BENCH_UNIQUE_FIELDS=1 <output folder>/blood-backed time 10000 3 15
```

`results/apple-mail.csv` comes from `python3 benchmarks/apple_mail.py` after `make macos CONFIGURATION=Release`. Use `--blood` and `--swift` to name other app bundles. It launches each app up to five times and measures only what is visible from outside: time to the first window of at least 300 by 300 points, main-process memory after 15 seconds, and bundle size. An app that is already running is skipped, so quit every copy of Mailflare Blood and Mail first. Launches are warm, accounts and mailbox sizes differ, and helper processes such as WebKit are not counted. It says nothing about the internal workloads above.
