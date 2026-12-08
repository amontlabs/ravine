# Record compression and on-disk index

## The choice

An agent's part, 8 December 2026, split out of MVP after the contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). A computer runs agents daily for a month and accumulates tens of gigabytes of JSONL record segments. Restarting the engine or opening an older receipt scans uncompressed segments from disk.

The options:

- Add sealed-segment compression and an on-disk index after MVP (recommended). Active tail segments remain uncompressed JSONL for crash-safe appends, while sealed segments compress transparently and keep an index mapping sequence numbers and timestamps to byte offsets while preserving `old-records-stay-readable`. It costs index maintenance and migration verification.
- Keep all segments uncompressed with in-memory indexes rebuilt at startup. It costs disk space and startup latency on large multi-week histories.

Recommended: build it after MVP once the MVP record format and real-VM workflows are settled.
