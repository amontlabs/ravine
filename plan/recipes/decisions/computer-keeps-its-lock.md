# Existing computers keep their lock

## The choice

An agent's part, 12 December 2026. `main` was made in December and has lived since. In February you
run `ravine recipe update`: the lock now holds a newer Claude Code and a newer Node.js. `main`
still has December's.

The options:

- **A. Existing computers keep their lock (recommended).** New computers get February's. In `main`,
  `claude update` installs into `~/.local/bin` and wins on `PATH`; Node.js stays December's until
  you make `main` again or install another version yourself. It costs drift: `main` is no longer
  what its recipe says, and for nixpkgs packages there is no one-command catch-up.
- **B. `ravine computers update <name>`: switch the computer's Nix profile to the new lock, with
  your yes.** Ravine builds the new profile in the isolated build computer, copies that closure
  into the running computer, and sets `/nix/var/nix/profiles/ravine` to it; the old generation
  stays for rollback. `main` matches its recipe again. It costs a new path that writes into a
  running computer's store (closure import, trust of what is imported, disk for two generations,
  programs running from the old generation), none of it built or measured.
- **C. Catch up at the next start, without asking.** Ruled out: programs change under running work
  with no yes from you.

Recommended: A now. B is a feature to propose later on its own entry once A is lived with; nothing
in A blocks it, since the profile path and the lock are already what B would switch.

## Notes

An agent's part, 12 December 2026, from `research/2026-12-11-recipes-model-a-and-tools-plan.md`.
