# A Linux host set up from Add Host

## The choice

An agent's part, 12 December 2026. You have a fresh Ubuntu x86_64 server reachable over SSH and want
to add it in `Ravine.app`. Today the Hosts panel writes the entry to `hosts.json` without checking
whether KVM, a block-sharing store, or `ravine-engine` is present, and installing Ravine on the
server requires following comments in `engine/scripts/ravine-engine.service` by hand.

The options:

- **Guided setup inside Add Host pushing bundled binaries over SSH** (recommended). Add Host first
  runs a read-only check over SSH (`ravine host check` when installed, or a fixed read-only command
  before Ravine is there) and presents a concrete setup plan: what is ready, what Ravine will
  install under `~/.local/lib/ravine/<version>/` and `~/.local/bin`, and any root-only prerequisite
  (such as `usermod -aG kvm`, `loginctl enable-linger`, or initializing the XFS store) shown as one
  `ssh -t <target> sudo ...` command for you to run in your own terminal. Once prerequisites pass
  and you accept the plan, the notarized Mac app pushes the matching Linux x86_64 binaries and VM
  runtime archive over SSH, and `ravine host prepare` checks each SHA-256 before making anything
  executable, installs the user systemd unit, records an install list, and starts the engine.
  The hash check guards transfer integrity and archive corruption, not a compromised host. It costs
  bundling the Linux x86_64 binaries and runtime archive with the Mac app and keeping the setup
  protocol versioned.
- **Have the Linux server fetch binaries with `curl | sh` or a package manager.** That adds a
  network download path on the server, risks version drift between the Mac app and the host, and
  violates keeping host installation tied to the notarized app bundle.
- **Keep host setup manual.** Every user hits `EngineUnreachable`, missing PATH, or version
  mismatch errors and has to debug systemd and store setup by hand.

Recommended: take it. Today the host is set up by hand from a comment in
`engine/scripts/ravine-engine.service`, and the app registers a host it cannot tell is ready.

Note on vocabulary: this entry uses "check" instead of "probe" (already in `plan/words.json` for
the program inside a computer) and "install list" instead of "manifest" (already in
`plan/words.json` for an extension's manifest).
