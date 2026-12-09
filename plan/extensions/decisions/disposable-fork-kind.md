# Which kind of action is running a check in a disposable closed-network fork

## The choice

An agent's part, 9 December 2026. An extension installed on `work` wants to run a test command or a
migration dry-run inside a disposable copy-on-write fork of `work` from an existing checkpoint,
either asynchronously after a checkpoint is taken or while a request waits at the boundary
(`extension-check-in-a-fork`). `kind-before-design` and `every-action-has-a-kind` require every
action to be filed in the compile-time action table before its feature is built, and
`no-tool-grants-or-destroys` restricts extension tools to protective actions. `kinds-of-action-v2`
files general `fork` as granting and `stop` and `drop` as destructive, leaving the disposable check
fork unfiled (as noted in `extension-check-in-a-fork.md`).

The options:

- File running a check in a disposable closed-network fork as a distinct protective action
  (recommended). It grants nothing because the disposable fork runs with its network closed
  (`fork-run-closed`), no secrets attached, no rotating logins, scheduled jobs off and no channel
  back to the target computer, and the tool never creates checkpoints itself. It destroys nothing
  because the target computer stays untouched and discarding the fork removes only ephemeral check
  work without entering the bin, not user state. A wrong check costs only time, memory and a
  temporary running-computer slot, bounded by a per-extension concurrency cap. Filing it as
  protective satisfies `kind-before-design` and lets `extension-check-in-a-fork` keep
  `no-tool-grants-or-destroys`. It costs keeping a separate action entry in the compile-time action
  table from general `fork` and `drop`.
- Leave disposable check forks filed under general `fork` (granting) and `drop` (destructive). That
  forbids any extension tool from running them under `no-tool-grants-or-destroys` and requires you
  to grant every check by hand, defeating background verification extensions.

Recommended: file running a check in a disposable closed-network fork as protective, distinct from
creating a persistent peer fork or dropping a user's computer.
