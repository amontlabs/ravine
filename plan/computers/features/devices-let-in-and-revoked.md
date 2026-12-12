# Devices let in to a host, and revoked

## The choice

An agent's part, 12 December 2026. You run computers on a Linux host from your laptop, then add the
same host on a second Mac. Today that second Mac can talk to the engine over SSH, yet `ssh api.devbox`
fails because `api` was made from a base image prepared before the second Mac's key was let in. And
if you retire or lose a laptop, there is no command or app control to take its key off the host's
computers.

The options:

- **Build live key delivery, listing and Revoke** (recommended). The host's engine keeps
  `authorized_clients.pub` reconciled into every running computer and on every start, `ravine host
  keys` and `ravine host revoke-key` expose the list from the command line, and the Hosts panel
  lists let-in devices (marking this Mac) with a Revoke button and a one-line limit stating that
  anyone who still has SSH access to the host can let a key in again. It costs a small engine
  reconciliation loop and visible failed-delivery state when a computer cannot be reached.
- **Leave key management to manual edits of `authorized_clients.pub` and re-preparing the image.**
  Existing computers never accept a second device or drop a retired one without being recreated.

Recommended: take it. Without it a second Mac cannot use the computers that already exist, which is
what `main-on-several-devices` promises.

## Protocol model

An agent's part, 12 December 2026. Multi-actor key reconciliation across the host engine, CLI
mutations under `prep.lock`, running and starting computers (including computers made from older
base images), delivery failures, engine crashes, and orphaned SSH delivery children was model-checked
before code in [`research/2026-12-12-client-keys-tla/`](../../../research/2026-12-12-client-keys-tla/):

- **Files:** `ClientKeysDelivery.tla` and `ClientKeysDelivery.cfg`.
- **Machine and run:** Apple Silicon Mac (16 cores, macOS 27.2.1), TLC 2.19 (`tla2tools.jar` 1.7.4,
  OpenJDK 25.0.1), exit 0 with deadlock checking and zero-dead-actions gate on: **3,993,725**
  generated states, **806,775** distinct states, graph depth **33**, **19 of 19** actions covered.
- **Design counterexample caught:** If an engine crash leaves an earlier SSH delivery child in flight,
  an unfenced atomic rename inside the guest lets that orphan commit after the restarted engine has
  already delivered a newer revocation, violating `RevokedNeverReintroduced` (9-state counterexample).
  The protocol fixes this by persisting a monotonic generation number with `authorized_clients.pub`
  and having the guest check `incoming_gen >= guest_gen` under `~/.ssh/.ravine-keys.lock` before
  replacing `authorized_keys` (older images start at `guest_gen = 0`, so their first reconcile
  upgrades them whole).
- **Planted faults caught:** unfenced `CommitOrphan` caught by `RevokedNeverReintroduced` (exit 12);
  marking `synced` on a stale delivery ack caught by `SyncedMatchesDurable` (exit 12); gating
  `StartDelivery` on `faults > 0` caught by `NoFaultProgress` (exit 13).
- **Zig check mapping:**

| TLA+ invariant, property or fault | Zig check |
|---|---|
| `TypeOK`, `AcquirePrepLock`, `MutationBusy` | `engine/src/ssh/clients.zig` parser, generation header, and `prep.lock` `error.Busy` unit tests |
| `HostKeyNeverRemoved`, `NoRevokedKeyStartedInDelivery` | `engine/src/ssh/clients.zig` and delivery builder tests ensuring host key is always first and revoked keys are excluded |
| `AtomicWholeListOnly`, `RevokedNeverReintroduced`, `FenceStaleOrphan` | `engine/src/drivers/helper_test.zig` atomic temp+rename and guest `guest_gen` fencing tests |
| `SyncedMatchesDurable`, `FailedOrPendingVisible` | `engine/src/core/invariants.zig` and `engine/sim/loop_sim.zig` generation-checked ack and failure-visibility checks |
| `EventuallyAllConverge`, `FailedDeliveryEventuallyRetried`, `NoFaultProgress` | `engine/sim/laws.zig` and real-stack acceptance tests binding Entry B's two scenarios |

