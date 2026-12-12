# Storage benchmark notes (LMDB Engine vs ZID Engine)

Raw numbers: [storage.md](storage.md) / [storage.json](storage.json) (round 2,
3 runs) and [storage-round1.md](storage-round1.md) /
[storage-round1.json](storage-round1.json) (round 1, 1 run). Produced by
`python3 bench/run_storage_bench.py --runs 3` after `zig build bench`.

- Machine: Apple silicon Mac (arm64), macOS 27.0, internal SSD, Zig 0.17.1,
  ReleaseFast, LMDB 0.9.36 at -O2. Not otherwise idle.
- Keys: 16 bytes in hash (random) order. Values: 100 B or 1 KiB.
- Every commit is fully durable (F_FULLFSYNC on macOS for both engines).
- Phases: load (100 000 puts per commit), mixed (200 000 ops, half random
  reads and half random overwrites, 1 000 per commit), full cursor scan,
  single (200 one-put commits, p50/p99).
- ZID: 64 MiB page cache; 4 KiB pages for 100 B values, 8 KiB pages for
  1 KiB values; memory-mapped reads on. LMDB: defaults, whole-file map.
- Each cell below is the median of 3 runs, with (min-max). Round 1 is one run.

## Round 1 vs round 2 vs LMDB

| Dataset | Metric | ZID round 1 | ZID round 2 | LMDB | ZID r2 / LMDB |
| --- | --- | ---: | ---: | ---: | ---: |
| 10M x 100 B | random load ops/s | 64,315 | 95,819 (93,758-101,036) | 102,267 (99,654-103,733) | 0.94x |
| 10M x 100 B | mixed ops/s | 43,227 | 72,217 (31,771-78,695) | 41,148 (40,227-41,163) | 1.76x |
| 10M x 100 B | full scan entries/s | 10,682,042 | 26,628,981 (26,154,811-26,748,299) | 44,593,038 (44,001,891-46,523,015) | 0.60x |
| 10M x 100 B | durable commit p50 ms | 4.1 | 4.0 (4.0-4.1) | 9.0 (9.0-9.1) | 0.45x |
| 10M x 100 B | durable commit p99 ms | 6.0 | 8.0 (6.7-8.0) | 14.0 (13.8-15.0) | 0.57x |
| 10M x 100 B | peak RSS load MiB | 89 | 93 (91-93) | 4,794 (4,794-4,795) | 0.02x |
| 10M x 100 B | peak RSS scan MiB | 67 | 1,712 | 1,761 (1,761-1,761) | 0.97x |
| 10M x 100 B | files MiB | 1,709 | 1,709 | 3,792 | 0.45x |
| 2M x 1 KiB | random load ops/s | 34,299 | 48,880 (45,066-53,817) | 72,995 (71,313-73,594) | 0.67x |
| 2M x 1 KiB | mixed ops/s | 32,818 | 55,562 (53,755-56,133) | 37,444 (32,438-37,527) | 1.48x |
| 2M x 1 KiB | full scan entries/s | 1,169,666 | 3,691,740 (3,628,244-3,825,721) | 9,109,243 (8,741,907-9,830,274) | 0.41x |
| 2M x 1 KiB | durable commit p50 ms | 4.1 | 13.6 (4.7-13.6) | 9.0 (9.0-27.3) | 1.50x |
| 2M x 1 KiB | durable commit p99 ms | 7.9 | 25.0 (9.9-27.7) | 15.3 (15.0-50.0) | 1.64x |
| 2M x 1 KiB | peak RSS load MiB | 103 | 103 (103-104) | 6,279 (6,278-6,279) | 0.02x |
| 2M x 1 KiB | peak RSS scan MiB | 67 | 3,096 (3,096-3,096) | 3,086 | 1.00x |
| 2M x 1 KiB | files MiB | 3,378 | 3,094 | 5,419 | 0.57x |


## What round 2 changed (each step sampled with macOS `sample` first)

1. Memory-mapped reads for read transactions (Pager.getReadOnly): clean
   main-file pages are read in place, with no copy and no system call.
   Scans: 10.7 M to 26.6 M entries/s (100 B), 1.2 M to 3.7 M (1 KiB).
2. Checksums verified once per page per open, not on every cache fill.
3. Buffered log writes (64 frames per write) and checkpoints in page
   order with one write per run of consecutive pages. Profiles of random
   load were dominated by pwritev.
4. Checkpoint every 65 536 frames instead of 16 384. Fewer F_FULLFSYNC
   calls (the second-largest profile entry), and pages changed several
   times between checkpoints are written once. 3M-key load went from
   123 k to 191 k ops/s.
5. 8 KiB pages for 1 KiB values (measured against 4 KiB and 16 KiB). The
   cache is sized in bytes so larger pages do not grow memory.

## Where ZID stands

- Wins: mixed read/write (1.5-1.8x), durable commit latency for 100 B
  values (about 2x lower p50 and p99), file size (0.45-0.57x), and load
  RSS (about 50x lower).
- Still loses: random load (0.94x at 10M x 100 B, 0.67x at 2M x 1 KiB) and
  full scan (0.60x and 0.41x).
- Scan RSS now matches LMDB's: pages read through the map count as
  resident memory. Config.mmap_reads = false keeps the round 1 behaviour
  (about 67 MiB) at round 1 scan speed.
- The 2M x 1 KiB commit latency was noisy for both engines (ZID p50 4.7-13.6
  ms, LMDB 9.0-27.3 ms), so it is not a clear result either way.

## Next steps (from the profiles)

- Scan: every first page read verifies a CRC-32C over the whole page, and
  the ARMv8 instruction runs as one dependent chain (about 8 bytes per 3
  cycles). Three interleaved streams combined with carry-less multiplies,
  or a faster page hash (a format change), should cut that by about 3x.
- Load: misses in write transactions still pread pages one at a time.
  Reading through the map (with a copy into the cache) would remove those
  system calls, at the cost of resident memory.
- 1 KiB values: overflow pages, or prefix-compressed keys, to fit more
  entries per page.
