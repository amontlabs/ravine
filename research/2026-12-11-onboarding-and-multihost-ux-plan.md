# Onboarding and multi-host UX: execution plan

11 December 2026, by an agent, read against `main` at `bba3d4fb0`. Evidence for the plan, not the
plan: where this page and `plan/` differ, `plan/` holds. Nothing here is built or taken yet.

## Prompt for a fresh session

### Running inside a Linux Ravine VM (no access to the Mac or the `devbox` host)

```text
Read research/2026-12-11-onboarding-and-multihost-ux-plan.md and AGENTS.md.
You are running inside a Linux Ravine computer, so you cannot reach the devbox host or run macOS Swift/Xcode or RAVINE_TRACE app checks; test everything you can natively on Linux (Zig unit tests, `zig build check-source`, `plan check`, `tools/design/sync.mjs`, TLC TLA+ models) and list any Mac-only or host-level checks clearly as pending verification.
Start with step 0: write the five plan entries of section 2 as files, run `plan check`, and show polarzero each one for a verdict. Do not code steps 3 to 7 before their entry is taken.
Steps 1 and 2 are fixes on taken features and can start at once: reproduce each bug in a test first (section 3).
Draw Add Host, Enable SSH, Install CLI and the Hosts panel's Revoke in design/workbench before any Swift (guides/interface.md), and wait for polarzero's look.
Also review section 6 (recipe follow-ups: updating the stale nixpkgs pin to nixpkgs-unstable and replacing the hardcoded [agents] list in engine/src/recipes/catalog.zig with generic pinned URL+SHA-256 fetches).
```

### Running on the MacBook Pro (full Xcode + `ssh devbox` access)

```text
Read research/2026-12-11-onboarding-and-multihost-ux-plan.md and AGENTS.md, then execute the plan in order.
Start with step 0: write the five plan entries of section 2 as files, run `plan check`, and show polarzero each one for a verdict. Do not code steps 3 to 7 before their entry is taken.
Steps 1 and 2 are fixes on taken features and can start at once: make each bug fail in a test or trace first (section 3).
Draw Add Host, Enable SSH, Install CLI and the Hosts panel's Revoke in design/workbench before any Swift (guides/interface.md), and wait for polarzero's look.
Every claim marked "unverified" in the file is an inference from code: measure it on the devbox host before fixing it.
```

## 1. Goal and UX contract

A person with a Mac and one Linux server gets from a fresh `Ravine.app` to `ssh api.devbox`
without a setup wizard, without a password typed into the app, and without running a script
fetched from the network. Every step of setup falls in exactly one of four buckets.

| Bucket | What is in it | Rule |
|---|---|---|
| **Automatic** (zero clicks) | Engine start, base image fetch and preparation, this Mac's key pair (`{data}/base/id_ed25519`), the local entries file `{data}/ssh/config`, `{data}/ssh/remote.conf` kept current while a host is live, host-key pinning, delivery of let-in keys to computers, reconnect after a network change | Touches only Ravine's own data directory, on the Mac or on a host already set up. Never the user's files, never anything privileged |
| **Contextual one-click approval** in `Ravine.app` | Enable SSH (the two `Include` lines in `~/.ssh/config`), Install CLI (`ravine` on the PATH), Let this Mac in on a host, Revoke a device, Update host | Offered at the place the need appears (the SSH chip, the Hosts panel), never as a wizard at first launch. One button, one sentence that says what file changes. No sudo and no password field in the app |
| **Guided Linux host setup** inside Add Host | Probe over SSH, a setup plan shown before anything changes, `ravine host prepare` on the host, the Linux binaries and the VM runtime pushed from the notarized Mac app over SSH and checked by hash | No `curl \| sh`. The host downloads nothing by itself. Steps that need root are shown as one `ssh -t <target> sudo …` command the user runs in their own terminal, as `FleetStore.storeGrowCommand` already does (`app/Sources/RavineAppCore/FleetStore.swift:213`) |
| **Outside Ravine** (documented only) | The private network (Tailscale, WireGuard), SSH access to the host with the user's own key, the host's OS, virtualization turned on in firmware, removing a lost device's key from the host's own `~/.ssh/authorized_keys` | Ravine detects and names what is missing; it never configures it (`reaching-a-host`) |

In force and not to be reopened: `reaching-a-host`, `computer-reached-over-ssh`,
`main-on-several-devices` (built), `multi-host-fleet` (taken), `linux-server-host` (taken),
`agent-programs-reach-every-computer` (built).

## 2. Plan entries to write first

All go in stage `later` of `plan/order.json`, after `multi-host-fleet`. Each needs a notes file
with `## The choice` (`plan/README.md`). No id below exists yet. Verdicts are polarzero's:
`plan take <id>`.

### What needs no new verdict

| Work | Rests on | Why it is a fix |
|---|---|---|
| Step 1, the SSH command of a remote computer | `multi-host-fleet` scenario check `hosts-grouped-and-addressed-unambiguously` | The taken text already says `ssh api.devbox` |
| Step 2, `remote.conf` kept current, entries dropped with a host, host platform read | `multi-host-fleet`, `main-on-several-devices` | "One SSH config file … across all registered hosts" is taken; the app does not keep it |
| Enable SSH button | `agent-programs-reach-every-computer` ("include that file once, with your yes") | Same `ssh/include.zig` code, asked from the app instead of the command |

### Entry A, decision: `plan/computers/decisions/client-keys-delivered-by-the-host.json`

```json
{
  "asks": "How does a device let in after a computer was made come to sign in to it?",
  "answer": "The host's engine holds the list of devices let in, and gives it to each computer when the computer starts and when the list changes. A base image no longer fixes the list. A device taken off the list is refused by every running computer at its next connection, and by a stopped one from its next start. Revoking a device does not close the host to it: whoever can still reach the host over SSH can let a key in again, and Ravine says so where it offers Revoke.",
  "needs": ["main-on-several-devices", "computer-reached-over-ssh"]
}
```

The choice for the notes: today a key let in after the image was prepared signs in to no
computer made from it (`engine/src/ssh/clients.zig:10-14`, said to the user at
`engine/src/command/host_ssh.zig:75`). So a second Mac registers a host, syncs, and is refused by
every existing computer. Options: prepare the image again (does nothing for existing computers),
or the host delivers the list. Recommended: the host delivers.

### Entry B, feature: `plan/computers/features/devices-let-in-and-revoked.json`

```json
{
  "name": "Devices let in to a host, and revoked",
  "what": "Each device you let in to a host reaches every computer of it, including the ones made before. The Hosts panel lists the devices a host lets in, and Revoke takes one off: its key signs in to no computer of that host any more.",
  "needs": ["client-keys-delivered-by-the-host", "main-on-several-devices"],
  "scenarios": [
    {
      "id": "second-device-reaches-a-computer-made-before-it",
      "kind": "use",
      "surfaces": ["cli", "engine", "guest"],
      "given": "A host with a running computer made from a base image prepared before a second device was let in.",
      "when": "The second device is let in and opens SSH to that computer.",
      "then": [
        { "id": "signs-in-without-a-new-image", "check": "The second device's key signs in to the existing computer, with no base image prepared again and no restart." },
        { "id": "first-device-unchanged", "check": "The first device still signs in." }
      ]
    },
    {
      "id": "revoked-device-is-refused-by-every-computer",
      "kind": "failure",
      "surfaces": ["app", "cli", "engine", "guest"],
      "given": "Two devices let in to a host with one running and one stopped computer.",
      "when": "One device is revoked, then tries SSH to the running computer, and to the stopped one once started.",
      "contrast": "The device that was not revoked signs in to both.",
      "then": [
        { "id": "refused-on-running", "check": "The revoked key is refused by the running computer at its next connection." },
        { "id": "refused-after-start", "check": "The revoked key is refused by the stopped computer after it starts." }
      ]
    }
  ],
  "suggest": { "verdict": "take", "why": "Without it a second Mac cannot use the computers that already exist, which is what `main-on-several-devices` promises." }
}
```

### Entry C, feature: `plan/computers/features/host-set-up-from-add-host.json`

```json
{
  "name": "A Linux host set up from Add Host",
  "what": "Add Host reads the server over SSH and shows a plan: what is ready, what Ravine will install, and what only you can do. On your yes, the Mac app sends the Linux programs it was built with and the VM runtime over that SSH session, the host checks each against its hash, and `ravine host prepare` installs them for your user and starts the engine. Nothing is downloaded by the host. A step that needs root is one command shown for you to run.",
  "needs": ["linux-server-host", "reaching-a-host", "mac-app", "ravine-command"],
  "scenarios": [
    {
      "id": "fresh-server-becomes-a-live-host",
      "kind": "use",
      "surfaces": ["app", "cli", "engine"],
      "given": "An x86_64 Ubuntu server with /dev/kvm open to the user, a store that shares blocks, and no Ravine on it.",
      "when": "The user adds it in the app and accepts the plan.",
      "then": [
        { "id": "plan-shown-before-any-change", "check": "The probe changes nothing on the server, and the plan lists every file and service the setup will add." },
        { "id": "host-goes-live", "check": "The host is listed Live, running the same protocol version as the Mac app." }
      ]
    },
    {
      "id": "setup-refuses-a-payload-whose-hash-differs",
      "kind": "failure",
      "surfaces": ["cli"],
      "given": "A program or runtime archive whose bytes differ from the hash the Mac app holds.",
      "when": "`ravine host prepare` receives it.",
      "contrast": "The same payload with matching bytes is installed and the engine starts.",
      "then": [
        { "id": "nothing-installed", "check": "Nothing is installed or started, and the mismatch is named." }
      ]
    },
    {
      "id": "setup-names-what-only-you-can-do",
      "kind": "failure",
      "surfaces": ["app", "cli"],
      "given": "A server whose user cannot open /dev/kvm, or whose store shares no blocks.",
      "when": "The user adds it in the app.",
      "contrast": "A server with both shows a plan with nothing left for the user.",
      "then": [
        { "id": "root-step-is-a-command", "check": "The plan shows the one command to run as root and installs nothing until the probe passes again." }
      ]
    }
  ],
  "suggest": { "verdict": "take", "why": "Today the host is set up by hand from a comment in `engine/scripts/ravine-engine.service`, and the app registers a host it cannot tell is ready." }
}
```

### Entry D, feature: `plan/computers/features/host-updated-and-removed.json`

```json
{
  "name": "A host updated, and Ravine taken off it",
  "what": "When a host runs another version than your Mac app, the Hosts panel says so and Update host sends the matching programs the way setup did. `ravine host uninstall`, run on the host, removes what setup installed: the service, the programs and the runtime. It leaves the data directory unless you ask, and says what it left.",
  "needs": ["host-set-up-from-add-host"],
  "scenarios": [
    {
      "id": "host-of-another-version-is-updated",
      "kind": "use",
      "surfaces": ["app", "cli", "engine"],
      "given": "A live host whose engine speaks an older protocol than the Mac app.",
      "when": "The user presses Update host.",
      "then": [
        { "id": "computers-kept", "check": "The host's computers, checkpoints and secrets are as they were." },
        { "id": "versions-match", "check": "The host is Live at the Mac app's version." }
      ]
    },
    {
      "id": "update-refused-while-it-would-stop-work",
      "kind": "failure",
      "surfaces": ["app", "cli"],
      "given": "A host with a computer running.",
      "when": "Update host is asked.",
      "contrast": "With every computer stopped, the update runs.",
      "then": [
        { "id": "nothing-replaced", "check": "No program is replaced, and the running computers are named." }
      ]
    },
    {
      "id": "uninstall-removes-only-what-setup-installed",
      "kind": "use",
      "surfaces": ["cli"],
      "given": "A host set up by `ravine host prepare`.",
      "when": "`ravine host uninstall` runs there.",
      "then": [
        { "id": "installed-files-gone", "check": "Every file and service of the setup's manifest is removed, and nothing else." },
        { "id": "data-kept-and-named", "check": "The data directory is kept and its path printed." }
      ]
    }
  ],
  "suggest": { "verdict": "take", "why": "A host that cannot be updated drifts from the app and stops answering (`VersionUnsupported`), and what Ravine installs it must be able to remove." }
}
```

Open point for the notes of D: whether the engine can be replaced under running computers. Helpers
already outlive the engine on Linux (`f559f5ff9`, `--systemd-scope`), so it may be possible; the
entry takes the cautious side until that is shown.

### Entry E, feature: `plan/views/features/ravine-command-installed-from-the-app.json`

```json
{
  "name": "The ravine command installed from the app",
  "what": "Where the app shows a command to run, Install CLI puts `ravine` on your PATH with one click, as a link in `~/.local/bin` to the program inside Ravine.app. It asks for no password, and says when that folder is not on your PATH.",
  "needs": ["mac-app", "ravine-command"],
  "scenarios": [
    {
      "id": "install-cli-links-the-bundled-command",
      "kind": "use",
      "surfaces": ["app", "cli"],
      "given": "A Mac with Ravine.app and no `ravine` on the PATH.",
      "when": "The user presses Install CLI.",
      "then": [ { "id": "link-points-into-the-app", "check": "`~/.local/bin/ravine` is a link to `Contents/Helpers/ravine` of the running app." } ]
    },
    {
      "id": "install-cli-never-replaces-a-file-of-yours",
      "kind": "failure",
      "surfaces": ["app"],
      "given": "`~/.local/bin/ravine` is a regular file, or a link to something outside Ravine.app.",
      "when": "The user presses Install CLI.",
      "contrast": "With no file there, the link is made.",
      "then": [ { "id": "left-as-it-is", "check": "The file is left as it is and the app names it." } ]
    }
  ],
  "suggest": { "verdict": "take", "why": "No taken entry covers writing outside Ravine's data directory for the command." }
}
```

## 3. Two bugs hit live on 11 December

Observed is what polarzero saw or what the code states. Cause is read from code and marked
unverified until a test or trace shows it.

### Bug 1: the app shows the host's own SSH command for a remote computer

**Observed.** For a computer of host `devbox` the app showed and copied
`ssh -F "/home/polarzero/.local/share/ravine/ssh/config" remote-machine`. That path is on the
Linux host, and the name has no `.devbox`.

**Cause (read from code, not yet shown failing).**

- The engine writes the command for the machine it runs on: `sshInfo`,
  `engine/src/drivers/helper.zig:432-453`, prints `ssh -F "{data}/ssh/config" {name}` when that
  machine's settings do not include the entries (`includesEntries`, line 457).
- The app shows that string as it is for any host:
  - `app/Sources/RavineAppUI/Workspace/CheckpointSpineView.swift:1207-1218`, the More menu's
    "Copy SSH command" (`sshInfo?.sshCommand`);
  - `CheckpointSpineView.swift:1337-1346`, `SpineSshDetailsPopover`: `alias`, `config`
    ("installed in ~/.ssh/config" describes the host's settings, not the Mac's) and `command`.
- The top bar is right: `app/Sources/RavineAppUI/Shell/RootShellView.swift:528-530` builds
  `ssh \(fleetHost.host.qualifiedName(alias))`.
- `FleetStore.sshCommand(_:)` (`app/Sources/RavineAppCore/FleetStore.swift:338-341`) is the
  intended source and no view calls it.

**Second half of the same bug.** Even `ssh remote-machine.devbox` is right only when this Mac's
settings include `remote.conf`. Nothing the app reads says whether they do: `configInstalled`
comes from the engine that owns the computer. The fallback for a remote computer is
`ssh -F "<this Mac's data>/ssh/remote.conf" name.host`, as `sayWhereEntriesAre` prints
(`engine/src/command/host_ssh.zig:358-372`).

### Bug 2: `ssh <name>.devbox` breaks or lags

Static gaps, most likely first. None is measured yet.

| # | Gap | Where | Effect |
|---|---|---|---|
| 1 | The app never writes `remote.conf`. Only `ravine host sync-ssh`, by hand, does. No Swift file names `sync-ssh`, `ssh-install` or `remote.conf` | `engine/src/command/host_ssh.zig:231`; `app/Sources` (no match) | A computer made from the app on a host has no entry: `ssh name.devbox` does not resolve. The top bar still offers the command |
| 2 | A computer has an entry only once the host pinned its host key, and the host pins at the first SSH connection through its helper | `engine/src/ssh/fleet.zig:29-30, 275`; `engine/src/helper/runner/managed.zig:1058-1068`; said at `host_ssh.zig:332` | A new fork on a host cannot be reached from the Mac until someone connects to it on the host and syncs again |
| 3 | A key let in after the host's image was prepared signs in to no existing computer | `engine/src/ssh/clients.zig:10-14`; `host_ssh.zig:75` | The second-Mac defect: `Permission denied (publickey)` after a hop that worked |
| 4 | Every remote command is the bare word `ravine`, found on the PATH that a non-interactive SSH session gives | `host_ssh.zig:203-204`; `engine/src/ssh/proxy.zig:293-299`; `engine/src/client/client.zig:200-201` | With `ravine` in `~/.local/bin` (where `engine/scripts/ravine-engine.service` expects it) and a shell that does not add it for commands, the hop exits 127. Unverified on devbox |
| 5 | No connection to a host is reused. Each `ssh name.devbox` is a full handshake to the host, then a full handshake to the computer inside it, relayed by two processes (`ProxyUseFdpass no`). Each app client and follower, and each of the two steps of a sync, is its own session too | `engine/src/io/remote.zig:26-40`; `engine/src/ssh/config.zig:94-95, 150`; `proxy.zig:313-332`; `host_ssh.zig:283, 300` | On a lossy link the wait before a prompt is two key exchanges long. Unverified: measure with `ssh -vvv` timestamps |
| 6 | A dead link is noticed late: 15 s × 3 on the hop, 30 s × 3 on the entry, a 10 s connect limit, a 30 s limit on engine frames | `remote.zig:32-35`; `config.zig:151`; `client.zig:79, 85` | After Wi-Fi roams, a shell hangs up to 90 s and a host stays "Live" in the app up to 45 s |
| 7 | Removing a host in the app edits `hosts.json` only. The command also drops the host's entries (`dropHost`) | `app/Sources/RavineAppCore/FleetStore.swift:236-249` against `engine/src/command/host.zig:113-121` | Stale `Host x.devbox` blocks whose proxy fails with "no host is registered" |
| 8 | With the native relay, which is always there, the SSH probe never runs, so `remotePlatform` stays nil | `app/Sources/RavineClient/RemoteHostTransport.swift:64, 162` (returns before `remoteDataDir()`); read at `FleetStore.swift:194-205` | Every remote host is treated as not a Mac: the root disclosure and the grow-store button show for a remote Mac too (`FleetHostViews.swift:282`) |
| 9 | The app rewrites `hosts.json` whole each time a host goes live or leaves it, and the command writes the same file, each by rename with no lock | `FleetStore.swift:273-282`; `engine/src/io/hosts.zig:243-258` | A `ravine host add` during a flapping link can be lost. Unverified |
| 10 | The app takes `:` in an SSH target and the engine does not | `RemoteHostTransport.swift:23-30` against `hosts.zig:42-62` | A host the app registers and the native relay then refuses |
| 11 | Each entry names the `ravine` that ran the sync, by absolute path | `host_ssh.zig:130`; `config.zig:145` | Entries break when that program moves, such as an app moved after a sync from its bundled command. Unverified |

The brief named `ssh/remote.zig`: there is no such file. The session code is
`engine/src/io/remote.zig`, and the entries are `engine/src/ssh/fleet.zig`.

## 4. Roadmap

Rules that hold for every step (`AGENTS.md`): the bug fails in a test or trace before the fix;
run only the tests that prove the change; never the full check; Conventional Commits; a worker
never pushes. Engine files stay within `cd engine && zig build check-source`. A view that
changes is shown by driving the real app through LCU, started with
`app/Scripts/launch-traced.sh` (`RAVINE_TRACE`), on `e2e-*` computers only.

### Step 0. Entries and model

- Write entries A to E and their notes; `plan check`; one verdict at a time from polarzero.
- Entry B is a protocol of several actors (the Mac, the host's engine, each computer, the image
  preparation that holds `prep.lock`). `guides/protocol-models.md` asks for a TLA+ trial before
  code: `tools/tla/tlc`, frozen under `research/2026-12-..-client-keys-tla/`. Properties to hold:
  a revoked key is never delivered again; a computer that starts during a change ends with the
  list as it is after the change; a delivery that fails is retried and shown, never dropped.
- Done when: `plan check` passes, the taken ids are in `order.json`, the model's README names
  what it checked.

### Step 1. The SSH command of a remote computer (fix, no verdict)

- Failing first: a test in `app/Tests/RavineAppTests/MultiHostFleetTests.swift` where the remote
  `FakeEngine` answers `ssh_info` with `ssh -F "/home/u/.local/share/ravine/ssh/config" api`,
  and the command the workspace copies must be `ssh api.devbox`.
- Fix: one source for the command. `FleetStore.sshCommand(_:)` returns what is shown and copied
  for any host; `SpineMorePopover` and `SpineSshDetailsPopover` take it instead of
  `sshInfo.sshCommand`. For a remote computer the popover's `alias` is `name.host`, and `config`
  describes this Mac's settings.
- This Mac's include state: read it locally (`ssh.include.state` through a new read in
  `libravine_client`, or `ravine ssh-install --check`); when absent, the command is
  `ssh -F "<data>/ssh/remote.conf" name.host`.
- Invariant: no string made by a remote engine is shown as a command to run on this Mac.
- Verify: the new test; `swift test --filter RavineAppTests`; LCU on the traced app with a
  registered host, reading the More menu's copied text and the popover; live on devbox, the
  copied command opens a shell.

### Step 2. Entries that are there when the command is offered (fix, no verdict)

- Failing first, engine: a test in `engine/src/command/host_ssh.zig` where a host lists a
  computer with `-` for its key and the entry is still missing after a second sync (gap 2). A
  test where the fake ssh knows no `ravine` on its PATH (gap 4). App: a test where removing a
  host leaves its block in `remote.conf` (gap 7), and one where `platform(of:)` is nil for a live
  remote host (gap 8).
- Fixes:
  - `ravine ssh-entries` (`engine/src/command/ssh_entries.zig`) has the host pin a running
    computer's key before it prints, so a listed running computer always has a key.
  - The app runs the sync for a host when it goes live and when its computer list changes, off
    the main actor, coalesced, through one entry point shared with the command (a C call in
    `engine/src/client/c.zig`, or the bundled `Contents/Helpers/ravine host sync-ssh <name>`).
  - `FleetStore.removeHost` drops the host's entries as `host.zig` does.
  - The platform comes from the host itself over the native relay; drop the dead
    `SSHRelayCommand` path or keep it only as a tested fallback.
  - `hosts.json` gets an optional absolute path of `ravine` on the host, written by step 4 and
    used by `commandOn`, `RemoteHop.open` and `relayCommand`; both readers
    (`engine/src/io/hosts.zig`, `HostRegistry.swift`) take it. One target rule on both sides
    (gap 10). One lock, or one writer, for `hosts.json` (gap 9).
- Lag (gaps 5 and 6) is measured before it is changed: `ssh -vvv name.devbox true` with
  timestamps on a good link and a throttled one, time to first byte of the hop and of the inner
  session. Then one proposal to polarzero, with the numbers. Candidate: Ravine's own hop
  sessions share one connection per host through a control socket in `{data}/r/<host>/`, private
  to the user. The guard forbids sharing on the user's `ssh` (`engine/src/ssh/guard.zig:11`) and
  that stays. This candidate needs a security review before any code.
- Security checks: what a host says still becomes file names and settings words only after
  `fleet.parseLine`; a sync started by the app writes the same bytes as the command; the
  alias-collision refusal (`AliasCollision`) is shown in the app, not swallowed.
- Verify: the tests above; `zig build check-source`; live on devbox: make a computer from the
  app, then `ssh <name>.devbox` works with no command typed; remove the host, the block is gone.

### Step 3. Keys delivered by the host, and Revoke (entries A and B)

- Failing first: a test where a key is authorized after the image is prepared and a computer
  made earlier refuses it (today's behaviour, stated at `host_ssh.zig:75`).
- Build, engine only: `authorized_clients.pub` stays the one list
  (`engine/src/ssh/clients.zig`). The engine reconciles each computer with it at start and on
  change, over its own pinned, forward-free session to the computer, as a recipe build already
  does (`engine/src/recipes/helper_build.zig`). `ravine host revoke-key` and a listing
  (`ravine host keys`) beside `authorize-key`. The base image keeps signing in the host's own
  key only.
- Invariants: only `ssh-ed25519 <base64>` lines, as `clients.lineOf` keeps them, ever reach a
  computer; a list is delivered whole or not at all; a delivery that failed is shown on the
  computer and retried; the host's own key is never removed by a reconcile; `prep.lock` rules
  are unchanged.
- Honest limits to state in the app and the command: an agent with sudo in a computer can add
  or remove keys there (`computer-reached-over-ssh` already says the way in is the agent's to
  break); a revoked device that still has SSH access to the host can let itself in again.
- Verify: the model of step 0; unit tests in `clients.zig`; a hostile test where the list file
  holds a line with options or a second key type; `zig build check-source`; live with two
  devices on devbox, both scenarios of entry B, then bind each scenario's `at`.

### Step 4. `ravine host probe` and `ravine host prepare` (entry C, engine side)

- `probe` reads only: OS and architecture, `/dev/kvm` and whether the user opens it, what the
  data directory is on and whether it shares blocks (reuse
  `engine/src/drivers/linux_host.zig`), user systemd and linger, an installed Ravine and its
  version. It prints a plan in a fixed form the app parses, as `ravine-ssh-entries 1` does.
- `prepare`, run on the host as the user: takes each payload on standard input with its
  expected SHA-256, writes under `~/.local/lib/ravine/<version>/`, checks the hash before any
  file becomes executable, links `~/.local/bin`, installs the user service from
  `engine/scripts/ravine-engine.service`, starts it, and writes a manifest of what it added.
- What the Mac sends: the linux-x86_64 `ravine`, `ravine-engine` and `ravine-helper`, built
  with the app and inside its signed bundle; the runtime archive
  `ravine-vm-runtime-linux-x86_64-<hash>.tar.xz` (`vm/README.md`), whose hash the app holds.
- Security checks:
  - the first command on a host with no Ravine is a constant in the source; nothing from the
    host or the user is put into a shell line (`remote.safeWord`, `engine/src/io/remote.zig:61`);
  - the host fetches nothing; no step runs as root; no sudo is asked through the app's session;
  - the hash check guards the transfer and the archive, not a hostile host, and the notes say so;
  - an interrupted prepare leaves the previous version running and is safe to run again;
  - the root steps (`usermod -aG kvm`, `loginctl enable-linger`,
    `engine/scripts/linux-setup-xfs-store.sh init`) are printed whole, with no value taken from
    the host unchecked.
- Verify: tests with `remote.writeFakeSsh` (`engine/src/io/remote.zig:269`) for the probe form,
  a wrong hash, a cut transfer, a second run; `zig build check-source`; live on a clean Ubuntu
  x86_64 machine with KVM, from nothing to `ravine host status` answering.

### Step 5. Workbench first (entries B, C, D, E and Enable SSH)

- Draw in `design/workbench/index.html`, from `design/fixtures/scenarios.json` (extend the
  `multi-host-fleet` scenario) and `design/copy.json`, then `node tools/design/sync.mjs`:
  - **Add Host**: target field, probing, plan ready, plan with a root step, sending, live,
    failed at each stage, host of another version, unreachable;
  - **Enable SSH**: at the SSH chip and in SSH details; absent, first, misplaced, refused (a
    link, not yours, writable by others, alias collision), done;
  - **Install CLI**: absent, linked, a file of yours in the way, `~/.local/bin` not on the PATH;
  - **Hosts panel**: devices let in with this Mac marked, Revoke with its one-line limit, Update
    host, the root disclosure, offline.
- Every state in light and dark, wide and narrow, with real text. Copy follows
  `guides/writing.md`. polarzero looks at the workbench before any Swift is written.

### Step 6. Port to Swift

- `app/Sources/RavineAppUI/Shell/FleetHostViews.swift` (`HostsPanel`, today three fields and an
  Add button at lines 305-345), `RootShellView.swift` (SSH chip), `CheckpointSpineView.swift`
  (SSH details), new state in `app/Sources/RavineAppCore/` beside `FleetStore`.
- Invariants: every approval is one action with its outcome traced (`AppTracer`); nothing runs
  at first launch that the Automatic bucket does not list; a refusal from the engine is shown in
  its own words; no secret and no password passes through a view.
- Verify: tests beside `MultiHostFleetTests.swift`; accessibility ids in
  `AccessibilityIdentifierTests.swift`; LCU on the traced app for each flow of step 5, with the
  tools called and what was seen in the report; live on devbox from a second Mac account or
  machine.

### Step 7. Update host, uninstall, and what stays outside (entry D)

- `ravine host update` reuses the payload path of step 4 and refuses while it would stop work;
  `ravine host uninstall` removes exactly the manifest of step 4.
- The Mac's counterpart already exists for SSH (`ravine ssh-install --uninstall`,
  `engine/src/command/ssh_install.zig`); Install CLI gets its remove.
- One page for the Outside Ravine bucket, linked from Add Host's failure states: private
  network, SSH key access, firmware virtualization, removing a lost device from the host.
- Verify: tests for the manifest (a file added by hand is left); live: update devbox from the
  app with computers stopped, uninstall on a scratch host and list what remains.
- Then bind every scenario's `at`, write `built` on B, C, D, E, and on `multi-host-fleet` and
  `linux-server-host` if their own scenarios hold.

## 5. Not verified

- Nothing in section 3 was run. Bug 1's cause is read from code and matches what polarzero saw;
  every row of Bug 2's table is a gap in the source, and which one polarzero hit is open.
- Whether the engine on a host can be replaced under running computers (entry D).
- How a key list reaches a computer made from an image older than step 3 is designed in step 0,
  not here.
- `linux-server-host` holds no `built` date; entries C and D cannot be marked built before it.

## 6. Recipe follow-ups (found during dogfooding)

Two recipe-engine mistakes hit immediately when setting up a Ravine dev recipe:

1. **Stale hardcoded `nixpkgs` pin (`engine/src/recipes/nix.zig:32`):** `default_nixpkgs_rev` is
   hardcoded to `b6018f87da91d19d0ab4cf979885689b469cdd41` (`release-25.11`, dated 30 June 2026 —
   copied from the initial disk/speed benchmark). Every package polarzero needed is already on
   `nixpkgs-unstable` HEAD (verified 11 December 2026): `zig_0_17` (`0.17.1`), `nodejs_26`,
   `lychee` (`0.24.2`), `omp`, `codex`, `claude-code` (`unfree`), and `antigravity-cli` (`agy`,
   `unfree`). Move the default pin to a current `nixpkgs-unstable` commit and let recipes/locks
   update their pin (`ravine recipe update` or an explicit pin field) instead of hardcoding one
   commit in Zig.
2. **Hardcoded `[agents]` enum (`engine/src/recipes/catalog.zig:203-206`):** `catalog.Agent`
   hardcodes only `claude-code` and `codex` (with hardcoded URLs and build-VM allowlisted hosts in
   `nix.zig`), even though `engine/src/core/` is harness-agnostic. Propose a decision replacing
   the hardcoded vendor enum with:
   - explicit per-package unfree opt-in (`allowUnfreePredicate` restricted to packages the recipe
     explicitly names, surfaced in preflight alongside the build hosts it fetches from), so
     `claude-code`, `antigravity-cli`, etc. work straight from `nixpkgs-unstable` with no
     opinionated harness list in Zig; and
   - an optional generic pinned-binary fetch table (`url`, per-arch `sha256`, binary/archive
     extract) for anything absent from or newer than `nixpkgs` (e.g. `agy 1.5.28` when nixpkgs is
     at `1.5.21`), still fixed-output verified and disclosed in preflight.
