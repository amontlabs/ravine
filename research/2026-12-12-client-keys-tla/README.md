# Client keys delivered by the host

An agent's part, 12 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1),
using TLC 2.19 from `tla2tools.jar` 1.7.4 and OpenJDK 25.0.1.

## Protocol model

The host's engine holds the durable list of let-in client public keys (`authorized_clients.pub`)
paired with a monotonic durable generation number, and reconciles that list into every running
computer when the computer starts and whenever the list changes. Computers created from base images
prepared before this protocol hold the host's own key and possibly older client keys with guest
generation `0`, so the first reconcile upgrades them whole.

[Protocol model guide](../../guides/protocol-models.md) ·
[Client keys delivered by the host](../../plan/computers/decisions/client-keys-delivered-by-the-host.json) ·
[Devices let in and revoked](../../plan/computers/features/devices-let-in-and-revoked.json) ·
[Computer reached over SSH](../../plan/computers/decisions/computer-reached-over-ssh.json)

| Trial | Trigger | Bounds |
|---|---|---|
| [ClientKeysDelivery](ClientKeysDelivery.tla) ([configuration](ClientKeysDelivery.cfg)) | Cross-process and cross-VM delivery (host engine, CLI key mutations, guest `sshd`, `prep.lock`), crash recovery with orphaned SSH children, and convergence liveness | Host key `host`, two client keys (`k1` initially let in and later revoked; `k2` let in later), two computers (`c1` initially running from an older image, `c2` initially stopped from an older image and starting concurrently with key changes; optional stop/restart of `c1`), one `prep.lock` cycle, and up to two delivery/engine faults |

### State and design

| State | What it holds |
|---|---|
| `durableKeys`, `durableGen` | Host's durable `authorized_clients.pub` set and monotonic generation counter persisted atomically in the same file (`# ravine-keys-gen <N>`) under `prep.lock` |
| `authorizedEver`, `revoked`, `revokeGen`, `snapshots` | Bounded workload history and every complete valid `{host} ∪ durableKeys` snapshot ever durable on disk |
| `prepLock`, `prepOps`, `busyObserved` | Exclusive `prep.lock` held by base-image preparation, confirming mutations return `Busy` without touching the file while reads of the atomically replaced file proceed |
| `engine`, `compState`, `c1StoppedOnce` | Host engine up/down state and each computer's `stopped` / `starting` / `running` lifecycle |
| `guestKeys`, `guestGen` | Committed `authorized_keys` inside each computer and durable guest generation stamp (`~/.ssh/.ravine-keys.gen`, starting at `0` for older images) |
| `appliedGen`, `syncStatus`, `inFlight` | Host engine's volatile per-computer reconciliation state (at most one active SSH delivery per computer: `sending` → `staged` → `acked` / `failed`) |
| `orphan` | In-flight SSH delivery child process left behind when `CrashEngine` kills the engine mid-delivery |
| `removedAfterRevoke`, `faults` | Ghost tracker proving a revoked key removed from a computer is never reintroduced, and bounded fault counter |

### Design counterexample found during modeling

Modeling `CrashEngine` with a surviving orphaned SSH delivery (`orphan`) exposed a real ABA/reintroduction
race if the guest simply runs an unfenced atomic rename:

1. Engine starts delivery at `gen = 1` containing `{host, k1}` to `c1`.
2. `k1` is revoked (`durableGen = 2`, `{host}`), and the engine crashes (`CrashEngine`) while the `gen = 1` SSH child survives.
3. Engine restarts, reads `gen = 2`, delivers `{host}` to `c1`, and marks `c1` synced (`k1` removed).
4. The orphaned `gen = 1` SSH child finishes renaming its temp file over `authorized_keys`, reintroducing revoked `k1`.

Fix encoded in the protocol: persist a monotonic generation number with `authorized_clients.pub` on the host,
and inside the guest acquire an exclusive lock (`~/.ssh/.ravine-keys.lock`), compare incoming `gen` against
`~/.ssh/.ravine-keys.gen` (default `0` on older images), ignore any stale delivery (`gen < guest_gen`), and
atomically replace `authorized_keys` and update `guest_gen` only when `gen >= guest_gen`.

### TLC run

Run from the repository root:

```bash
tools/tla/tlc research/2026-12-12-client-keys-tla/ClientKeysDelivery.tla
```

| Model | Exit | Generated states | Distinct states | Graph depth | Next actions covered |
|---|---:|---:|---:|---:|---:|
| ClientKeysDelivery | 0 | 3,993,725 | 806,775 | 33 | 19 of 19 |

Deadlock checking and the zero-dead-actions gate were enabled (`0` dead actions across all 19 actions).

### Planted faults

Run `tools/tla/tlc --fault-run <scratch-copy>/ClientKeysDelivery.tla` on temporary copies after
applying one mutation:

| Mutation | Check and exit | Counterexample |
|---|---|---|
| Remove `orphan[c].gen >= guestGen[c]` guard in `CommitOrphan` | `RevokedNeverReintroduced`, exit 12 | 9-state trace: `gen = 1` delivery starts with `k1`, `k1` is revoked (`gen = 2`), engine crashes leaving orphan, engine restarts and removes `k1` at `gen = 2`, then orphan commits `gen = 1` and reintroduces `k1` |
| In `ObserveDeliveryOk`, set `syncStatus` to `"synced"` without checking `inFlight[c].gen = durableGen` | `SyncedMatchesDurable`, exit 12 | 8-state trace: delivery starts before `AuthorizeK2`, `k2` is added while delivery is in flight, delivery acks and falsely marks `c1` synced without `k2` |
| Require `faults > 0` in `StartDelivery` (with `--fault-run -deadlock` and only `NoFaultProgress` enabled) | `NoFaultProgress`, exit 13 | 11-state trace: with zero faults both computers boot and both key mutations succeed, then stall forever without converging |

## Zig check mapping

| TLA+ invariant, property or fault | Zig check |
|---|---|
| `TypeOK` | `engine/src/ssh/clients.zig` strict line parser (`lineOf`, `authorized`, `revoke`) and generation header parser |
| `HostKeyNeverRemoved` | `engine/src/ssh/clients.zig` unit test and guest-delivery payload builder verifying the host's own public key is always emitted first and cannot be revoked |
| `AtomicWholeListOnly` | `engine/src/drivers/helper_test.zig` delivery test asserting temp-file write + rename leaves previous `authorized_keys` whole on mid-stream cut |
| `NoRevokedKeyStartedInDelivery` | `engine/src/ssh/clients.zig` + reconciler test verifying every delivery started after `revoke` excludes the revoked key |
| `RevokedNeverReintroduced` | Guest fencing test (`guestGen` check under `~/.ssh/.ravine-keys.lock`) verifying an older-generation delivery is a no-op after a higher generation committed |
| `SyncedMatchesDurable` | `engine/sim/loop_sim.zig` / reconciler test confirming a delivery ack for `gen < durable_gen` stays pending and schedules a follow-up delivery |
| `FailedOrPendingVisible` | `engine/src/core/invariants.zig` and reconciler test verifying delivery failure surfaces failed sync state on the computer rather than silently clearing |
| `EventuallyAllConverge` | `engine/sim/laws.zig` and real-stack acceptance tests for Entry B scenarios (second device reaches existing computer; revoked device refused on running and newly started computers) |
| `FailedDeliveryEventuallyRetried` | Reconciler retry test injecting a transient SSH failure and verifying automatic retry converges once reachable |
| `NoFaultProgress` | Clean delivery test with no injected faults verifying `authorize` and `revoke` converge on running and newly started computers |
| `AcquirePrepLock` / `MutationBusy` | Existing + extended `prep.lock` test in `engine/src/ssh/clients.zig` verifying `authorize` and `revoke` return `error.Busy` while `prep.lock` is held |
| `DropDelivery`, `CrashEngine`, `CommitOrphan`, `FenceStaleOrphan` | Reconciler restart + stale-generation delivery test and `engine/sim/loop_sim.zig` crash injection |
