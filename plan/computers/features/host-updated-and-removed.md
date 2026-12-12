# A host updated, and Ravine taken off it

## The choice

An agent's part, 12 December 2026. After you update `Ravine.app` on your Mac to a newer protocol
version, your Linux server still runs the previous `ravine-engine`, so connections fail with
`VersionUnsupported`. Likewise, when you retire a server or want to remove Ravine from it, you need
a clean way to remove the user systemd service, links, binaries, and runtime files that setup added
without deleting your computers and records by mistake.

The options:

- **One-click Update host (reusing `prepare`) and `ravine host uninstall` driven by the setup's
  install list** (recommended). When the host's protocol differs from the Mac app's, the Hosts panel
  offers Update host; it refuses while computers are running (naming them) so no work is cut short,
  and when stopped it pushes the matching programs over SSH and checks hashes the same way setup
  did. On the host, `ravine host uninstall` stops and removes the service and every file recorded on
  the setup's install list, leaving any unrelated files untouched and keeping the data directory
  (printing its path) unless explicitly asked. It costs refusing updates until computers stop.
  Open point to verify later: Linux helpers already outlive the engine (`--systemd-scope`), so
  replacing the engine under running computers may become possible; this entry takes the cautious
  rule until that is shown on a real Linux host.
- **Require manual SSH reinstall and manual file cleanup on every update.** Users lose access to
  their host whenever the Mac app updates and are left guessing which files setup created.

Recommended: take it. A host that cannot be updated drifts from the app and stops answering
(`VersionUnsupported`), and what Ravine installs it must be able to remove.
