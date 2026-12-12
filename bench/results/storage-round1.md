Machine: Darwin 27.0.0 arm64. Runs: 1. Every commit uses full durability.

| Dataset | Phase | Engine | ops/s | p50 us | p99 us | peak RSS MiB | files MiB |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 10M x 100 B | load | lmdb | 86387 | - | - | 4793 | 3792 |
| 10M x 100 B | mixed | lmdb | 37563 | - | - | 2908 | 3792 |
| 10M x 100 B | scan | lmdb | 38084707 | - | - | 1761 | 3792 |
| 10M x 100 B | single | lmdb | 35 | 28211 | 42320 | 21 | 3792 |
| 10M x 100 B | load | zid | 64315 | - | - | 89 | 1709 |
| 10M x 100 B | mixed | zid | 43227 | - | - | 71 | 1709 |
| 10M x 100 B | scan | zid | 10682042 | - | - | 67 | 1709 |
| 10M x 100 B | single | zid | 234 | 4064 | 5995 | 4 | 1709 |
| 2M x 1 KiB | load | lmdb | 56312 | - | - | 6278 | 5419 |
| 2M x 1 KiB | mixed | lmdb | 33018 | - | - | 3458 | 5419 |
| 2M x 1 KiB | scan | lmdb | 7108253 | - | - | 3086 | 5419 |
| 2M x 1 KiB | single | lmdb | 117 | 8130 | 11960 | 21 | 5419 |
| 2M x 1 KiB | load | zid | 34299 | - | - | 103 | 3377 |
| 2M x 1 KiB | mixed | zid | 32818 | - | - | 71 | 3377 |
| 2M x 1 KiB | scan | zid | 1169666 | - | - | 67 | 3377 |
| 2M x 1 KiB | single | zid | 230 | 4076 | 7932 | 5 | 3378 |
