# Storage benchmark notes (LMDB Engine vs ZID Engine)

Raw numbers: [storage.md](storage.md) / [storage.json](storage.json) (round 3, 3 runs),
[storage-round2.md](storage-round2.md) / [storage-round2.json](storage-round2.json) (round 2,
3 runs) and [storage-round1.md](storage-round1.md) /
[storage-round1.json](storage-round1.json) (round 1, 1 run). Produced by
`python3 bench/run_storage_bench.py --runs 3` after `zig build bench`.

- Machine: Apple silicon Mac (arm64), macOS 27.0, internal SSD, Zig 0.17.1,
  ReleaseFast, LMDB 0.9.36 at -O2. Not otherwise idle.
- Keys: 16 bytes in hash (random) order. Values: 100 B or 1 KiB.
- Every commit is fully durable (F_FULLFSYNC on macOS for both engines).
- Phases: load (100 000 puts per commit), mixed (200 000 ops, half random
  reads and half random overwrites, 1 000 per commit), full cursor scan,
  single (200 one-put commits, p50/p99). The runner now ends with a delete
  phase (nine of ten loaded keys in random order, 100 000 deletes per
  commit) and reports the file size before and after every phase. The
  results here are from before that phase and have no numbers for it.
- ZID: 64 MiB page cache; 4 KiB pages for 100 B values, 8 KiB pages for
  1 KiB values; memory-mapped reads on. LMDB: defaults, whole-file map.
- Each cell below is the median of 3 runs, with (min-max). Round 1 is one run.

## Round 2 vs round 3 vs LMDB

| Dataset | Metric | ZID round 2 | ZID round 3 | LMDB | ZID r3 / LMDB |
| --- | --- | ---: | ---: | ---: | ---: |
| 10M x 100 B | random load ops/s | 95,819 (93,758-101,036) | 98,478 (97,860-104,602) | 93,855 (88,823-101,849) | 1.05x |
| 10M x 100 B | mixed ops/s | 72,217 (31,771-78,695) | 81,818 (76,410-83,972) | 38,868 (34,986-40,589) | 2.11x |
| 10M x 100 B | full scan entries/s | 26,628,981 (26,154,811-26,748,299) | 26,694,940 (25,588,206-28,587,203) | 40,888,041 (38,477,706-41,233,040) | 0.65x |
| 10M x 100 B | durable commit p50 ms | 4.0 (4.0-4.1) | 4.0 (4.0-4.1) | 8.9 (8.1-9.0) | 0.45x |
| 10M x 100 B | durable commit p99 ms | 8.0 (6.7-8.0) | 9.0 (8.0-10.1) | 13.8 (13.0-14.0) | 0.65x |
| 10M x 100 B | peak RSS load MiB | 93 (91-93) | 1,767 (1,767-1,768) | 4,794 (4,794-4,795) | 0.37x |
| 10M x 100 B | peak RSS scan MiB | 1,712 | 1,712 (1,712-1,712) | 1,761 | 0.97x |
| 10M x 100 B | files MiB | 1,709 | 1,709 | 3,792 | 0.45x |
| 2M x 1 KiB | random load ops/s | 48,880 (45,066-53,817) | 53,384 (51,231-54,571) | 66,563 (60,184-72,309) | 0.80x |
| 2M x 1 KiB | mixed ops/s | 55,562 (53,755-56,133) | 58,218 (38,742-58,936) | 34,400 (28,469-37,017) | 1.69x |
| 2M x 1 KiB | full scan entries/s | 3,691,740 (3,628,244-3,825,721) | 4,311,298 (4,194,736-4,394,801) | 8,321,152 (7,189,396-8,565,946) | 0.52x |
| 2M x 1 KiB | durable commit p50 ms | 13.6 (4.7-13.6) | 4.0 (4.0-4.1) | 9.0 (8.1-9.1) | 0.45x |
| 2M x 1 KiB | durable commit p99 ms | 25.0 (9.9-27.7) | 7.9 (5.2-10.0) | 16.0 (14.5-17.0) | 0.50x |
| 2M x 1 KiB | peak RSS load MiB | 103 (103-104) | 2,781 (2,779-2,781) | 6,279 (6,279-6,280) | 0.44x |
| 2M x 1 KiB | peak RSS scan MiB | 3,096 (3,096-3,096) | 3,096 (3,096-3,096) | 3,086 (3,086-3,086) | 1.00x |
| 2M x 1 KiB | files MiB | 3,094 | 3,094 | 5,419 | 0.57x |

## What round 3 changed (sampled with macOS `sample` first)

1. Three-way interleaved CRC-32C on ARMv8 (same values, no format change).
2. Write-transaction cache misses copy from the main-file map instead of
   pread. Random load: +3% (100 B) and +9% (1 KiB). Cost: load RSS now
   tracks the touched file (1.8 / 2.8 GiB), still 0.37-0.44x LMDB's.
3. Read-only cursors skip the per-entry key copy.
4. The runner calls os.sync() and waits 2 s before every phase (both
   engines). The 2M x 1 KiB commit latency settled at 4.0 ms p50 in all
   three runs (round 2: 4.7-13.6 ms), and the 10M x 100 B mixed range is
   now 76-84 k (round 2 had a 31.8 k outlier). One 1 KiB mixed run still
   dropped to 38.7 k, so some noise is left.

## Where ZID stands after round 3

- Wins: random load at 10M x 100 B (1.05x, but the min-max ranges
  overlap), mixed (1.7-2.1x), commit p50/p99 (0.45-0.65x), files
  (0.45-0.57x), load RSS (0.37-0.44x, down from a 50x margin).
- Still loses: random load at 2M x 1 KiB (0.80x) and full scan (0.65x and
  0.52x). A hot in-process profile shows that the scan is CPU-bound in the
  cursor step (Cursor.settleForward, about 38 ns per entry), not in
  checksums. Next: a tighter leaf iterator (cached slot and cell pointers
  per leaf, no per-entry bounds or state checks) and overflow pages for
  1 KiB values.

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
