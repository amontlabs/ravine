# A Linux server set up from Add server

## Notes

An agent's part, 13 December 2026.

- **Three fixed install paths under the user's home:** `~/.local/lib/ravine/<version>/` (programs and
  VM runtime), `~/.local/bin/ravine` (symlink), and `~/.config/systemd/user/ravine-engine.service`.
  Fixed paths avoid maintaining an install list file and make uninstall exact.
- **No `curl | sh`, no sudo over SSH:** The Mac app pushes bundled Linux x86_64 binaries (`ravine`,
  `ravine-engine`, `ravine-helper`) and the pinned VM runtime archive over the user's existing SSH
  connection. Every payload is SHA-256 verified before `chmod +x`. The check command on a fresh
  server is a compile-time constant with no interpolated user input (`remote.safeWord`).
- **One SSH `Include` line on the Mac:** `Enable SSH` adds a single `Include` line pointing to
  `{data}/ssh/ravine.conf`, which includes local and remote entries. Symlinked `~/.ssh/config` files
  are never edited; the app hands over that single line to paste.
- **Secrets disclosure:** Linux servers store secrets in their own data folder where root on that
  server can read them; Add server states this plainly once the server is live.

## Protocol model

An agent's part, 14 December 2026. Cross-machine SSH preflight gating, SHA-256 verified staged
transfer prior to `chmod +x` and atomic swap, refusal to overwrite a foreign `~/.local/bin/ravine`
file, systemd user service startup, SSH transport drops, and post-setup server CA key signing are
modeled in `research/2026-12-14-server-setup-and-upgrade-tla/` (`ServerSetupAndUpgrade.tla`:
208 generated / 151 distinct states, graph depth 19, 20/20 actions covered, 3 planted faults caught,
TLC exit 0).
