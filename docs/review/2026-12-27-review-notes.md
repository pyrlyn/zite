# Review notes (Dec 27)

Scope: the changes since Dec 24 and a pass over the rest of the repository (pager, WAL, B+tree, ZID store, LMDB wrapper, file layer and their tests). The one bug found is fixed in its own pull request; these are remarks.

## Read-only mapped pages are not counted as pinned

`Pager.getReadOnly` hands out views into the memory map without counting them in `pinnedCount`. A commit or a checkpoint can therefore write over bytes that a live read-only view still points at. ZID is safe today because `Store.begin` keeps the writer and readers apart, but nothing in the pager itself enforces that, so another user of the pager could read torn pages. Either counting mapped views like pinned pages or documenting the rule on `getReadOnly` would make the contract explicit.

Fixed since: a checkpoint fails with `error.PagePinned` while a mapped view is in use. A commit never writes to the main file, so it cannot change one.

## LMDB lock errors are mapped by numbers of the other OS

`src/storage/lmdb.zig` maps errno 35 and 11 to `DatabaseLocked` on both Linux and macOS. 11 is `EAGAIN` on Linux but `EDEADLK` on macOS, and 35 is `EAGAIN` on macOS but `EDEADLK` on Linux, so a deadlock report becomes "locked" on each system. Using `std.posix.E.AGAIN` (and handling `DEADLK` separately) would follow the running OS.

Fixed since: `EAGAIN` is `DatabaseLocked` and `EDEADLK` is `Deadlock`, both by the constants of the running OS.

## The WAL is reopened with salt 0 after a damaged header

When the WAL header is damaged, the log is reset and reopened with salt 0. This is safe today because the reset also truncates the log, so no old frame can match; a fresh random salt would keep it safe even if truncation ever stopped being part of the reset.

Fixed since: such a log, and the log of a new database, start with a random salt.
