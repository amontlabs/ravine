# Memory given back when idle

## The choice

An agent's part, 22 November 2026. On a Mac with 32 GB, main and two forks each grew to 10 GB during
a build. At night the forks' agents finish and the forks sit idle.

The options:

- Build it (recommended). The idle forks give memory back to your Mac, how much is measured and
  shown, and Ravine shows how many computers can run on your Mac. It costs measuring at each release.
  For macOS computers, whether Apple's framework gives memory back at all is to find out, so this
  may first hold only for Linux computers.
- Leave it out. A computer keeps the most memory it ever used until you stop it. It costs computers:
  fewer fit on your Mac, and you stop idle ones by hand.

Recommended: build it. Memory decides how many computers a Mac holds, and you want memory to be
where Ravine does better.

## Linux-first reclaim and peer computers (9 December 2026)

An agent's part, 9 December 2026. Under `computers-are-peers` and `computers-linux-main-on-a-mac`,
Linux peer computers ship first on a Mac, so idle reclaim ships for Linux computers first rather
than waiting on `computers-main-on-a-mac`. The 30 November 2026 measurements in
`memory-given-back.md` (`research/2026-11-30-libkrun-mac-benchmark/README.md`) showed the three
pieces needed on Apple Silicon: enabling `KRUN_FREE_PAGE_REPORTING_MODE_REPLACE` (which returned
4,058 MiB within 5 s where default `MADV_FREE` returned 0 MiB), running guest-side idle reclaim
(`memory.reclaim` plus `compact_memory`, bringing post-build footprint from 3,542 MiB to 1,972 MiB
within 20 s), and loading the kernel straight into guest RAM to remove 156.5 MiB of dirty helper
heap. macOS balloon reclaim attaches later when `computers-main-on-a-mac` lands, governed by
`idle-memory-by-kind`.
