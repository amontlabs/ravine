# The ravine command installed from the app

## Notes

An agent's part, 13 December 2026.

- Ravine itself calls its bundled `ravine` by full path and never depends on `PATH`.
- `Install CLI` is an optional convenience under **This Mac** and **⌘K** (like VS Code's *Install
  `code` command in PATH*), never pushed during first launch or stuffed into a computer's SSH chip.
- Prefers an existing user-writable directory already on `$PATH` (such as `/opt/homebrew/bin` on
  Apple Silicon or `/usr/local/bin`) so no shell-profile edit is needed; falls back to
  `~/.local/bin/ravine` only when no existing `PATH` directory is user-writable.
- Never runs with sudo and never overwrites an existing file or foreign symlink.

## Protocol model

An agent's part, 14 December 2026. None of the four triggers in `guides/protocol-models.md` applies:
CLI link management (`engine/src/io/cli_link.zig`) is a single-process local `lstat`/`readlink`/
`symlink` check and atomic link operation with no cross-process protocol, multi-step durable crash
recovery, racing external actors, or non-trivial temporal liveness.
