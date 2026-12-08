# Base image acquisition and offline prep protocol model

An agent's part, 8 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.1).

## Protocol model

- **Files:** `research/2026-12-08-base-image-prep-tla/BaseImagePrep.tla` and `BaseImagePrep.cfg`.
- **Triggers (`guides/engineering.md`):**
  1. Cross-process protocol (`ravine-engine` worker spawning offline `ravine-helper`, polling guest setup completion over `ssh.sock`, requesting `shutdown` over `ctl.sock`, and waiting for clean exit).
  2. Multi-step crash recovery and concurrent callers (`ubuntu.img.part` resumable download -> pinned SHA-256 verification -> `rootfs.raw` whole-disk ext4 conversion -> isolated `prep.tmp/` boot -> ordered key-then-disk atomic publish under exclusive `prep.lock`).
- **Passing run:** `tools/tla/tlc research/2026-12-08-base-image-prep-tla/BaseImagePrep.tla`
  - Deadlock checking on, zero-dead-actions gate on (all 22 actions fired), no `--fault-run` or relaxations.
  - Bounds: `Workers = {1, 2}`, `TotalChunks = 2`, `MaxFaults = 2`, `MaxAttempts = 4`.
  - States: 2,590 states generated, 1,271 distinct states, graph depth 29, 0 errors.
- **Planted faults caught (`--fault-run`):**
  1. Swapping `PublishDisk` before `PublishKeys` -> `Invariant DiskMatchesKeys is violated` (exit 12).
  2. Removing `~part_corrupt` guard in `VerifyOk` -> `Invariant NoCorruptImageAccepted is violated` (exit 12).
  3. Requiring `had_fault` on `PublishDisk` -> `Temporal properties were violated` on `NoFaultProgress` (exit 13).

## Mapping to Zig checks

| TLA+ invariant / property / fault | Enforced in Zig |
|---|---|
| `MutualExclusion` | `engine/src/drivers/base_image.zig` (`prep.lock` `flock` + in-process mutex; concurrent worker test) |
| `NoUnverifiedDisk` | `engine/src/drivers/download.zig` + `engine/src/helper/storage/diskprep.zig` (SHA-256 mismatch deletes `.part`, `checkWholeDiskExt4` before publish) |
| `DiskMatchesKeys` | `engine/src/drivers/base_image.zig` (flush + rename `id_ed25519` & `ssh_host_ed25519_key.pub` + `flushDir` strictly before renaming `disk.raw`) |
| `NoCorruptImageAccepted` | `engine/src/drivers/download.zig` (corrupt download test deletes `.part` and tries fallback mirror) |
| `DoneImpliesDurableDisk` | `engine/src/drivers/base_image.zig` (`F_FULLFSYNC` on all published files + `flushDir`) |
| `PublishedDiskImmutable` | `engine/src/drivers/base_image.zig` (`AlreadyReady` fast path returns immediately once `disk.raw` exists; idempotency test) |
| `EventuallyReady` / `NoFaultProgress` | `engine/src/drivers/base_image.zig` (resumable partial download, mirror fallback, stale `prep.tmp` cleanup, fake-helper prep boot end-to-end test) |
| `HelperCrash` / `EngineCrash` | `engine/src/drivers/base_image.zig` (helper early exit / crash recovery tests, stale `prep.tmp` wipe on next acquire) |
