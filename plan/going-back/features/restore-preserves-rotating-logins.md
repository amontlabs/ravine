# Preserving rotating logins across restore

## The choice

An agent's part, 8 December 2026, split out of `restore-to-a-checkpoint` after the MVP contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). You take checkpoint `#1`, Claude Code rotates its OAuth refresh token at 14:10, and at 14:20 you restore the computer to `#1`. Putting the disk back verbatim restores the spent refresh token, and the provider revokes the login on the next refresh.

The options:

- Preserve known rotating login files across restore once `what-a-restore-leaves` is decided (recommended). Before swapping the restored disk in, Ravine copies known login files off the current disk image safely from outside (never following symlinks inside the guest) and places them back onto the restored image. It costs maintaining the list of agent-program login paths and handling crash recovery around the copy.
- Restore the disk verbatim and sign in again whenever a restore crosses a token rotation. It costs an extra browser sign-in after older restores.

Recommended: build it after MVP once polarzero decides `what-a-restore-leaves`, keeping MVP `restore-to-a-checkpoint` honest about restoring the checkpoint disk verbatim.
