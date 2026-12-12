# The ravine command installed from the app

## The choice

An agent's part, 12 December 2026. You install `Ravine.app`, open a terminal, and try running a
`ravine` command shown in the app (such as `ravine host status` or `ravine store grow`). Today
`Ravine.app` bundles `Contents/Helpers/ravine`, yet puts nothing on your PATH, and no taken entry
covers creating a link outside Ravine's own data directory.

The options:

- **One-click Install CLI linking `~/.local/bin/ravine` to `Contents/Helpers/ravine`**
  (recommended). Offered contextually where the app shows a CLI command, never as a first-launch
  wizard. It needs no password or administrator prompt, refuses to overwrite any existing regular
  file or link pointing outside `Ravine.app` (naming that path), tells you if `~/.local/bin` is not
  on your PATH, and offers a matching remove action. It costs users whose shell does not include
  `~/.local/bin` adding one PATH line themselves.
- **Install into `/usr/local/bin/ravine` with an administrator prompt.** That breaks the rule of no
  sudo or password prompt in the app.
- **Leave CLI installation to manual shell aliases.** New users have to look inside
  `Ravine.app/Contents/Helpers/` by hand.

Recommended: take it. No taken entry covers writing outside Ravine's data directory for the
command.
