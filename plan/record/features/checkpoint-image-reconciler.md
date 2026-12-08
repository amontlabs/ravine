# Checkpoint image reconciler for file changes

## The choice

An agent's part, 8 December 2026, split out of `file-changes-in-the-record` after the MVP contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). A computer writes bursts of files that overflow the outside disk-tap table, or writes metadata outside the journal. The live tap emits a `disk_gap` fact so nothing is hidden, but the individual files modified during the gap are missing from the stream.

The options:

- Build an outside checkpoint-image comparer after MVP (recommended). Between two retained checkpoints surrounding a gap, the helper walks the two ext4 trees from outside and emits reconciled file-change facts under the `.comparer` source after the gap. It costs reading and diffing ext4 trees across checkpoints in the helper.
- Rely on live journal-tap facts and explicit `disk_gap` markers alone. It costs leaving file lists incomplete whenever a disk-tap gap occurs.

Recommended: build it after MVP. MVP ships live outside ext4 journal facts with honest `disk_gap` markers without claiming an unbuilt comparer backstop.
