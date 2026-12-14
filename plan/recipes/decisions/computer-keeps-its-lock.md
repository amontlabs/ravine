# What happens to existing computers when a recipe's lock moves

## The choice

An agent's part, 13 December 2026. `main` was made in December and has lived since. In February you
run `ravine recipe update`: the lock now holds a newer Claude Code and a newer Node.js. `main` still
has December's versions.

The options:

- **A. Existing computers keep their lock, with background self-updaters off (recommended).**
  New computers get February's lock. Existing computers stay on December's until you make a new
  computer or intentionally install a newer version yourself (or let an agent install one into
  `~/.local/bin`, which precedes `/nix/var/nix/profiles/ravine/bin` on `PATH` and affects only that
  computer). Keeping background auto-updaters off matches `claude-code-fetched-by-recipe`'s
  reasoning (silent updates can change session formats and break resuming a conversation in a fork)
  and matches nixpkgs' `claude-code` package (`DISABLE_AUTOUPDATER=1`). It costs manual catch-up
  for long-lived computers until an explicit update-computer feature exists.
- **B. `ravine computers update <name>`: switch a running computer's Nix profile to the new lock, with your yes.**
  Ravine builds the new profile in the isolated build computer, copies that closure into the
  running computer, and switches `/nix/var/nix/profiles/ravine` to it. `main` matches its recipe
  again. It costs a new closure-import path into a running computer (trust of what is imported,
  disk for two generations, running processes holding the old generation), none of it built or
  measured yet. Nothing in A blocks proposing B as a later feature.
- **C. Rely on background self-updaters or auto-catch-up on start.**
  Programs change underneath running work without your yes and can break conversation resume in
  forks.

Recommended: A now. B can be proposed later on its own entry, since the profile path and lock are
already what B would switch.

## Notes

polarzero, 13 December 2026: agreed to keep background auto-updaters off and let users or agents
update intentionally inside a computer when needed. Also noted a future app UX idea: showing a
computer's packages with one-click update actions and flagging when a computer is behind its recipe.

Verified live on an Apple Silicon Mac (Ubuntu 26.04 `arm64`, 14 December 2026):
- First check exposed that non-login `ssh <computer> '<cmd>'` and `ravine-run` sourced only
  `/etc/profile.d/ravine.sh` (via `~/.bashrc` and `BASH_ENV`), missing `/etc/profile.d/ravine-recipe.sh`.
- After `nix.zig`'s build script wired `/etc/profile.d/ravine.sh` to source `/etc/profile.d/ravine-recipe.sh`
  with an idempotent `PATH` guard, `PATH` began with `/home/ravine/.local/bin:/nix/var/nix/profiles/ravine/bin:`
  in login shells, non-login `ssh dev2 '<cmd>'`, and `ravine-run`.
- Placing an executable stub at `~/.local/bin/claude` overrode `/nix/var/nix/profiles/ravine/bin/claude`
  in login shells, non-login SSH commands, and `ravine-run`.
- After updating `update-demo` (`codex` `0.177.3 -> 0.177.4`), existing computer `u1` still ran
  `codex-cli 0.177.3` while new computer `u2` ran `codex-cli 0.177.4`.

Verified live on `devbox` (Ubuntu 26.04 `x86_64` KVM, 14 December 2026):
- `PATH` began with `/home/ravine/.local/bin:/nix/var/nix/profiles/ravine/bin:` in login shells,
  non-login `ssh dev-x64 '<cmd>'`, and `ravine-run`, and `~/.local/bin/claude` overrode `claude`
  across all three.
- After single-package `update-demo` update (`codex` `0.177.3 -> 0.177.4`), existing `x86_64`
  computer `u1` stayed on `codex-cli 0.177.3` while new `x86_64` computer `u2` ran `0.177.4`.
