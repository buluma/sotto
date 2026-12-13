# Library and automatic backup benchmark

Run from the repository root on a quiet Mac with Xcode selected. The default test run exercises 12 meetings once and skips the two large fixtures.

```sh
SOTTO_LIBRARY_BACKUP_BENCH=1 swift test --filter LibraryBackupBenchmarkTests
```

[LibraryBackupBenchmarkTests](../Tests/SottoTests/Benchmarks/LibraryBackupBenchmarkTests.swift) builds a temporary migrated SQLite database per size. Each completed meeting has a deterministic ID, timestamp, short transcript (about 1 KB) and a local folder with a tiny manifest dated one second after the row. No audio, timing arrays, Drive credentials or network access are needed. XCTest removes the fixtures at teardown.

Each workload has one warm-up and seven timed samples. Timing excludes setup, verification and teardown. The test reports elapsed milliseconds and the largest process resident set size (RSS) sampled immediately after each operation while its result is still available. RSS includes the runner, prior workloads and caches. Short-lived peaks can escape sampling.

- **Load** fetches the first 100 Library summary rows in descending date order. UI rendering is outside the measurement.
- **Search** uses the same query with a transcript-only match for `quartz` every thousandth meeting. Returning one or ten hits requires scanning the full fixture.
- **Manifests** times a separate sweep of one modification-date request per file, including URL construction. This measures warm filesystem metadata work. OS caching determines physical I/O.
- **Idle** reads automatic backup status, fetches candidates and runs discovery against an isolated queue enabled after the last manifest change. Each pass must return all manifest dates, leave zero entries and preserve queue bytes and inode. This covers an empty queue without uploads or accumulated receipts. Discovery includes its own metadata lookups, so do not add the separate sweep time.

## Baseline

Measured 2026-12-13 on MacBookAir10,1 (M1, 8 GB), macOS 27.3, Apple Swift 6.4.2, production sources at `e7119263`. This run used a focused XCTest bundle containing only this test file linked to the Debug `SOTTO_SKIP_WHISPERKIT=1 swift build --product SottoCore` build. Establish a fresh reference with the command above when using the full SwiftPM runner, especially for RSS.

| Meetings | Workload | Min ms | Median ms | Max ms | Max sampled RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1,000 | load | 5.15 | 5.40 | 6.25 | 91.2 |
| 1,000 | search | 86.93 | 87.54 | 91.36 | 91.2 |
| 1,000 | manifests | 25.68 | 26.50 | 27.69 | 95.0 |
| 1,000 | idle | 50.93 | 51.90 | 58.67 | 95.7 |
| 10,000 | load | 5.18 | 5.37 | 7.71 | 118.8 |
| 10,000 | search | 879.28 | 884.50 | 896.25 | 118.8 |
| 10,000 | manifests | 253.93 | 264.01 | 268.34 | 138.7 |
| 10,000 | idle | 494.85 | 508.64 | 521.33 | 88.3 |

First-page latency stayed near 5 ms. Sparse search and idle discovery each took about ten times as long with ten times as many meetings. The 10,000-file metadata sweep alone took about a quarter of a second. The higher RSS during that sweep can fall again as the process releases memory.

## Regression review

Treat incorrect rows, dates, unexpected queue entries or queue replacement as failures at any size. For performance changes, run the base and candidate alternately three times on the same machine with the same runner, build flags and power settings. Investigate when the candidate exceeds the paired base by both 20% and 2 ms in median latency, or by both 20% and 16 MiB in maximum sampled RSS, in at least two of three pairs for the same size and workload. These are review thresholds for this synthetic workload. Keep timing out of CI assertions.
