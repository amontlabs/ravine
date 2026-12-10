# What a fork stores of its parent's disk (v3)

## The choice

An agent's part, 10 December 2026 (replacing `fork-shares-disk-blocks-v2` after polarzero's review
with Fable). On a Linux host whose root drive is `ext4`, `ext4` has no reflink. `fork-shares-disk-blocks-v2`
named qcow2 layers for `ext4`, which would require stopping computers to add layers, suffer 64 KiB
write amplification on scattered 4 KiB writes, and add a second backing-file chain beside Ravine's
copy-before-write delta store. Falling back silently to full-file copies would make forks slow and
consume the whole disk per fork.

The options:

- One block-sharing path per OS (`clonefile` on macOS APFS, `FICLONE` on Linux Btrfs/XFS) plus a
  one-time preallocated XFS store file on `ext4` hosts with online grow controls (`ravine store grow`
  and in the app) (recommended). Refused cleanly at engine start if the store directory cannot share
  blocks. Costs a one-time `sudo` setup step and reserving a pool size on `ext4` hosts (growable
  online; shrinking requires recreating the store).
- Build qcow2 backing layers for `ext4`. Costs substantial storage-engine complexity, write
  amplification, and stopping computers to layer.
- Fall back silently to full disk copies on `ext4`. Costs the promise of instant, block-sharing forks.

Recommended: preallocated XFS store file on `ext4` hosts with online grow controls. polarzero
approved this replacement on 10 December 2026 provided Ravine exposes controls to grow the store.
