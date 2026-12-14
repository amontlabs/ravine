# Server setup, in-place upgrade, and non-root uninstall

An agent's part, 14 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1),
using TLC 2.19 from tla2tools.jar 1.7.4 and OpenJDK 25.0.1.

## Protocol model

The Mac app and CLI check a remote Linux server over SSH, gate installation when root
prerequisites or a foreign `~/.local/bin/ravine` file are present, stream the six bundled payload
files into a private staging folder and verify SHA-256 before `chmod +x` and atomic swap, restart
`ravine-engine.service` in place while surviving computer helpers stay alive in their systemd
scopes and are adopted across lease versions, sign this Mac's SSH public key with the server CA,
refuse newer breaking servers without downgrading them, and remove only the three fixed user-owned
install paths on uninstall while keeping `~/.local/share/ravine` intact.

[Protocol model guide](../../guides/protocol-models.md) ·
[A Linux server set up from Add server](../../plan/computers/features/server-set-up-from-add-server.json) ·
[A server updated in place, and uninstalled from the app](../../plan/computers/features/server-updated-and-uninstalled.json) ·
[Server SSH CA](../../plan/computers/decisions/server-ssh-certificate-authority.json)

### Model state and bounds

| State | What it holds |
|---|---|
| `prereqs`, `binSlot` | Whether `/dev/kvm`, CoW storage and user linger are ready (`missing_root` or `ready`) and what occupies `~/.local/bin/ravine` (`absent`, `ravine_link`, or `foreign`) |
| `sshLink`, `macPhase` | SSH channel state (`closed`, `open`, `dropped`) and Mac onboarding/update/uninstall phase |
| `stage`, `installedVer`, `installedVerified` | Remote staging state (`none`, `unverified`, `corrupted`, `verified`, `executable`), installed version (`0..3`), and whether the active install passed SHA-256 verification before `chmod +x` |
| `serviceState`, `helperAlive`, `leaseAdopted` | `ravine-engine.service` lifecycle, a live computer helper in its own systemd scope, and lease adoption after restart |
| `caSigned`, `dataIntact`, `uninstallRequested`, `faults` | Server CA certificate signing, data directory preservation, explicit uninstall request, and bounded faults (`MaxFaults = 2`) |

Four initial topologies are explored together: (1) a fresh server missing root prerequisites,
(2) an older v1 server with a running computer helper being updated in place to v2, (3) a newer
breaking v3 server that must fail closed without downgrading, and (4) a fresh server with an
unrelated regular file at `~/.local/bin/ravine`.

### Design counterexample caught during modeling

The first TLC run caught a liveness counterexample under weak fairness on `UserRunsRootCommand`
alone: if the Mac repeatedly polled `StartCheck` while `prereqs = "missing_root"`, each
`StartCheck` transition temporarily disabled `UserRunsRootCommand` while `macPhase = "checking"`,
allowing an infinite check loop without the user ever running the root command. Modeling the user's
manual "Check again" after running the root command with strong fairness on `UserRunsRootCommand`
eliminated the spurious loop while preserving the `Add server` UX contract (only the user triggers
re-check after running the displayed root command).

### TLC run

Run from the repository root:

```bash
tools/tla/tlc research/2026-12-14-server-setup-and-upgrade-tla/ServerSetupAndUpgrade.tla
```

| Model | Exit | Generated states | Distinct states | Graph depth | Next actions covered |
|---|---:|---:|---:|---:|---:|
| ServerSetupAndUpgrade | 0 | 208 | 151 | 19 | 20 of 20 |

Deadlock checking and the zero-dead-actions gate were enabled on the passing run.

### Planted faults

Run with `tools/tla/tlc --fault-run` on temporary scratch copies:

| Mutation | Check and exit | Counterexample |
|---|---|---|
| Allow `SwapAndRestartService` when `stage \in {"corrupted", "executable"}` | `NoUnverifiedActivation`, 12 | Corrupted payload is swapped into `~/.local/lib/ravine/<ver>/` without passing SHA-256 |
| Set `dataIntact' = FALSE` inside `CompleteUninstall` | `DataDirAlwaysPreserved`, 12 | Uninstall deletes `~/.local/share/ravine` instead of leaving user data intact |
| Guard `StreamPayloadClean` with `faults > 0` (`-deadlock`) | `NoFaultProgress`, 13 | Fault-free setup with ready prerequisites stalls before streaming |

## Zig and Swift check mapping

| Invariant, property, or fault | Implementation check |
|---|---|
| `TypeOK` | `engine/src/io/server_setup.zig` parser and script state tests (`zig build test-io`) |
| `NoInstallWhenRootNeeded` | `engine/test/command_test.zig::ravine server check reports ready, root_needed with exact root command, and newer_installed` |
| `NoUnverifiedActivation` | `engine/src/io/server_setup.zig` SHA-256 mismatch tests (corrupted tar entry rejected before `chmod +x`, staging cleaned) |
| `ForeignBinNeverReplaced` | `engine/src/io/server_setup.zig` `file_in_way` pre-move guard tests and `engine/src/io/cli_link.zig` regular-file refusal tests |
| `NoServerDowngrade` | `engine/test/engine_test.zig::Hello.versions negotiates highest shared version across live clients and followers, and fails closed on breaking versions` and `app/Tests/RavineAppTests/MultiHostFleetTests.swift::inPlaceUpdateKeepsComputersUpAndBreakingVersionPromptsMacUpdate` |
| `RunningHelperSurvivesUpdate` | `engine/src/helper/daemon/lease.zig` v4/v5 compatibility tests, `engine/src/drivers/helper.zig` v4 adoption/fail-closed tests, and `engine/test/engine_test.zig::engine boots cleanly on a genuine v11 state file and upgrades it to v12 while preserving computers, checkpoints, history, and secrets` |
| `DataDirAlwaysPreserved` | `engine/test/command_test.zig::ravine server setup, update, and uninstall end-to-end with verified push, CA signing, and untouched data dir` and `app/Tests/RavineAppTests/MultiHostFleetTests.swift::uninstallAndRemoveHostDropsRegistryAndReturnsKeptDataDir` |
| `LiveImpliesVerifiedAndSigned` | `engine/src/ssh/cert.zig` (`ssh-keygen -L` verification), `engine/src/ssh/config.zig` (`ssh -G` + `guard.judge`), and `app/Tests/RavineAppTests/MultiHostFleetTests.swift::addAlreadyInstalledServerSkipsInstallAndSignsCaKey` |
| `EventuallySettles`, `NoFaultProgress`, `DropSsh`, `RecoverFromDrop` | `engine/test/command_test.zig` end-to-end setup/update/uninstall tests and `app/Tests/RavineAppTests/ServersOnboardingUITests.swift` cancellation/retry tests |
