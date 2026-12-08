# Byte and line file content diffs between checkpoints

## The choice

An agent's part, 8 December 2026, split out of MVP after the contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). Between checkpoints `#2` and `#5`, an agent edited `/etc/nginx/nginx.conf` and a migration file outside Git. MVP's Diff view and receipt export show that both paths changed and their byte size deltas, but not the line-by-line patch.

The options:

- Add outside checkpoint file-content diffs after MVP (recommended). The helper reads the file bytes from the two checkpoint images directly from outside, runs a bounded text diff (with secret redaction and size caps), and serves unified patches to the CLI, receipt export, and Mac app Diff pane. It costs outside ext4 file reads, diff formatting, and careful size/memory bounds.
- Keep path, change kind, and byte size metadata diffs only. It costs opening the computer or comparing files manually to see exact line changes outside Git.

Recommended: build it after MVP so MVP receipts stay fast and honest about delivering path, kind, and size diffs.
