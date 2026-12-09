# Purge

## The choice

An agent's part, 22 November 2026. Main's disk holds 60 GB. Ravine offers, biggest first:
`~/code/app/target`, 14 GB; `node_modules` in three repositories, 5 GB; `~/.cargo/registry`, 3 GB. A
build or an install brings each one back. It never offers the `.env` or the database.

The options:

- Build it (recommended). You purge in one step what a rebuild brings back. It costs the next build,
  which is slow, and the space on your Mac comes back only once guest `fstrim` runs and the
  checkpoints that still hold those files are thinned.
- Leave it out. You find and delete such folders by hand. It costs time, and the risk of deleting
  something that was only here.

Recommended: build it. People already clear `node_modules` and `target` by hand to get space back,
and a list that knows what a rebuild brings back makes that one step with no guessing.

## Returning freed space to the host

An agent's part, 9 December 2026. The earlier note asked whether a computer can give freed space
back to your Mac at all. Measurements in `space-the-engine-keeps` (30 November 2026) settled this:
stock `libkrun` translates `VIRTIO_BLK_T_DISCARD` into APFS `fcntl(F_PUNCHHOLE)` on macOS, and
guest `fstrim` reclaimed 4,096 MiB in 1.04 s without the write overhead of online `mount -o discard`.

After deleting rebuildable files or pruning a managed store, Purge invokes guest `fstrim` (or
relies on idle trim) to return unreferenced blocks to the host volume. It reports both guest space
freed inside the computer and host space still pinned by retained checkpoints, sibling forks, or
Time Machine local snapshots.

## Idle pullable paths (9 December 2026)

An agent's part, 9 December 2026. Under `purge-offer-v2`, Purge offers a second, separate
user-confirmed group alongside rebuildable files: idle paths with no live run that
`how-a-path-comes-back` marks as what a pull brings back, shown explicitly as an opinion and
offered only when boundary push facts agree and nothing under the path is marked `only here`. This
aligns Purge with `disk-place` while keeping repository inspection out of core and protecting
untracked files such as `.env` inside pushed checkouts.
