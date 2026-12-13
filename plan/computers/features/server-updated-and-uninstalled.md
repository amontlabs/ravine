# A server updated in place, and uninstalled from the app

## Notes

An agent's part, 13 December 2026.

- **In-place engine updates (`--systemd-scope` + `KillMode=process`):** Helpers already survive
  `ravine-engine` restarts on Linux (`engine/scripts/ravine-engine.service`) and macOS (`launchd`),
  and `HelperDriver.setView` adopts running helpers by lock and control socket. Two engine changes
  make cross-version restarts work cleanly for both local Mac updates and remote server updates:
  1. `lease.zig` reads older lease versions instead of marking them `Damaged` (`markStale`), letting
     existing computers keep their helper binary until they stop (refusing any new call an older
     helper cannot perform).
  2. `codec.zig` / `datadir.zig` migrates prior stored state formats instead of failing boot with
     `VersionUnsupported`.
- **Mixed-version Macs:** `decodeHeader` accepts `Kind.hello` across versions so `Hello.versions`
  actually negotiates the highest shared protocol version across compatible releases. Across a
  breaking protocol bump with no overlap, the older Mac app fails closed and prompts to update
  itself; `ssh <name>.<server>` still works because `proxy-vm` talks to the helper directly.
- **One-click uninstall:** Because setup installs only into three user-owned paths (`~/.local/lib/ravine`,
  `~/.local/bin/ravine`, `~/.config/systemd/user/ravine-engine.service`) with no sudo, the app runs
  uninstall directly over SSH from `Remove server` (`Uninstall and remove`) instead of making the
  user copy-paste a terminal command.
