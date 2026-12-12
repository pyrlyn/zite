# Storage benchmark notes (LMDB Engine vs ZID Engine)

Raw numbers: [storage.md](storage.md) and [storage.json](storage.json),
produced by `mise run bench:storage` (bench/run_storage_bench.py).

- Machine: Apple silicon Mac (arm64), macOS 27.0, internal SSD, Zig 0.17.1,
  ReleaseFast, LMDB 0.9.36 at -O2. One run per number (see caveats).
- Keys: 16 bytes, inserted in hash (random) order. Values: 100 B or 1 KiB.
- Every commit uses full durability: LMDB default sync, ZID log sync
  (both F_FULLFSYNC on macOS).
- Phases: load (100 000 puts per commit), mixed (200 000 ops, 50 % random
  reads and 50 % random overwrites, 1 000 ops per commit), full cursor
  scan, single (200 commits of one put each; p50/p99 latency).
- ZID cache: 16 384 pages (64 MiB). LMDB: memory map over the whole file.
- File size: data file plus side files (lock / log) after the phase.

## Results

| Dataset | Metric | LMDB Engine | ZID Engine | ZID vs LMDB |
| --- | --- | ---: | ---: | --- |
| 10M x 100 B | load ops/s | 86 387 | 64 315 | 0.74x (loses) |
| 10M x 100 B | mixed ops/s | 37 563 | 43 227 | 1.15x (wins) |
| 10M x 100 B | scan entries/s | 38.1 M | 10.7 M | 0.28x (loses) |
| 10M x 100 B | durable commit p50 / p99 | 28.2 / 42.3 ms (8.0 / 12.0 ms in an earlier run) | 4.1 / 6.0 ms | 2.0-7x faster |
| 10M x 100 B | peak RSS (load) | 4 793 MiB | 89 MiB | 54x less |
| 10M x 100 B | file size | 3 792 MiB | 1 709 MiB | 2.2x smaller |
| 2M x 1 KiB | load ops/s | 56 312 | 34 299 | 0.61x (loses) |
| 2M x 1 KiB | mixed ops/s | 33 018 | 32 818 | 1.0x (tie) |
| 2M x 1 KiB | scan entries/s | 7.1 M | 1.17 M | 0.16x (loses) |
| 2M x 1 KiB | durable commit p50 / p99 | 8.1 / 12.0 ms | 4.1 / 7.9 ms | 2.0x faster |
| 2M x 1 KiB | peak RSS (load) | 6 278 MiB | 103 MiB | 61x less |
| 2M x 1 KiB | file size | 5 419 MiB | 3 377 MiB | 1.6x smaller |

## Reading the numbers

- ZID wins on resources everywhere (RSS, file size) and on durable commit
  latency (one log sync per commit vs LMDB's two). LMDB's RSS is its mapped,
  touched file pages; they are reclaimable page cache, but they do count
  as resident memory.
- ZID loses random load and scans. Scans and cold reads go through pread
  plus a checksum check into a 64 MiB cache; LMDB reads straight from its
  memory map. With 1 KiB values ZID fits only three entries per 4 KiB page,
  so the tree is taller and scans touch more pages.
- Optimization rounds in this PR: (1) ARMv8 CRC32C instructions for page
  and log checksums; (2) one write per log frame; (3) a page cache hash
  map rehash: tombstones had made eviction-heavy workloads CPU-bound
  (10M random load went from more than 5 minutes, unfinished, to 155 s).
- Next rounds, not done here: memory-mapped reads of clean pages (scan and
  get), verifying a page checksum once per read from disk rather than on
  every cache fill, larger pages or overflow pages for 1 KiB values,
  sorted and coalesced checkpoint writes, and batching log writes with
  pwritev.

## Caveats

- One run per number; the LMDB durable-commit latency varied 3.5x between
  two runs on the same machine (8.0 ms vs 28.2 ms p50), so treat latency
  as indicative. Use `--runs 3` for publishable numbers.
- The machine was not otherwise idle. Disk had about 16 GB free; database
  files were deleted after each dataset.
