# Multi-host SSH relay and recipe build cache

An agent's part, 10 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1),
using TLC 2.19 from tla2tools.jar 1.7.4 and OpenJDK 25.0.1.

## Protocol model

The Mac app and CLI reach devbox over SSH stdio and recover their view and outstanding call
independently of the local engine. The selected host builds an approved Linux recipe in a blank
computer and publishes one reusable disk for concurrent create callers.
[Protocol model guide](../../guides/protocol-models.md) ·
[Multi-host fleet](../../plan/computers/features/multi-host-fleet.json) ·
[Reaching a host](../../plan/computers/decisions/reaching-a-host.json) ·
[Call IDs](../../plan/engine/decisions/call-ids.json) ·
[Recipe computers](../../plan/recipes/features/made-from-a-recipe.json) ·
[Recipe format](../../plan/recipes/decisions/recipe-format.json) ·
[Nix under recipes](../../plan/recipes/decisions/nix-under-recipes.json)

| Trial | Trigger | Bounds |
|---|---|---|
| [MultiHostRelay](MultiHostRelay.tla) ([configuration](MultiHostRelay.cfg)) | Cross-machine protocol, an engine commit racing transport loss, and eventual resync | One Mac engine, one devbox engine, one mutating call with up to two sends, two independent devbox updates, a one-event ring and up to two faults |
| [RecipeBuildCache](RecipeBuildCache.tla) ([configuration](RecipeBuildCache.cfg)) | Engine and build computer exchange signals, create callers race for the same cache, crashes interrupt publication | One cache key on the selected host, Mac or devbox, two create callers and up to two faults. Each host choice is a separate initial state |

### Multi-host relay state

| State | What it holds |
|---|---|
| `link` | Physical SSH channel, client handshake or follow stage, visible devbox status and whether a connection failure has been reported |
| `control` | Hello and version response, or snapshot request and response with event sequence and projection |
| `stream` | Last whole projection shown by the client, its cursor, the engine send cursor and one outstanding follow frame |
| `call` | One symbolic `(session, number, content)`, send count, request and reply frames, accepted or committed engine state, final client evidence and an execution count |
| `engine`, `record`, `external` | Devbox process state, the durable sequence of whole projections and the count of independent updates |
| `local`, `faults` | A local operation that can run during a devbox outage, and the number of faults used |

The model treats SSH as an ordered stream. A drop loses the old channel's unread frames. A reply
can be repeated by resending the same call on the new channel. EOF or an I/O deadline makes the
outage visible, and the named host stays unavailable across backoff and handshake until a fresh
snapshot arrives. A follow gap requests another snapshot. The model covers restart in the same
engine history. Process registration, replacement histories, multiple concurrent IDs, different
content under one ID and SSH authentication are outside this bound.

A devbox commit can happen after the transport drops. The client's one retry keeps the original
ID. Only a result for that ID settles the call as done. A replay whose result is too old or whose
answer is lost yields `outcomeUnknown` even if a fresh projection shows the requested state.
Weak fairness applies to enabled progress, including EOF handling and restart. Version rejection
models a transient incompatible endpoint, and the progress claim assumes faults stop.

### Recipe build cache state

| State | What it holds |
|---|---|
| `host`, `power` | Selected engine host and whether it is running or down after power loss |
| `callers`, `holders` | Each create caller's lock, build, clone or retry phase, its private identity and the independent set of lock holders |
| `guest` | Launch, evaluation, build and shutdown signals, plus isolation, secret, host mount and pinned-egress settings |
| `stage` | The unpublished disk from partial build through identity removal and data flush, or abandoned content after power loss |
| `cache` | Complete bytes visible at the cache key after atomic rename and a directory-sync bit recording whether the entry is durable |
| `identities`, `faults` | Machine IDs, SSH host keys and random seeds of committed computers, and the number of faults used |

The cache is keyed on the approved TOML recipe, version lock and pinned base for the selected
host. Evaluation and build run inside the guest. The lock holder waits for clean guest exit,
strips identity offline, flushes the disk, atomically renames it and syncs the directory. A
crash after rename can leave a complete entry whose directory write is still pending. If that
entry survives, the next holder syncs it before cloning. A holder reaps a leftover guest and
discards abandoned staging before starting a fresh build. Callers release the lock before
cloning and commit each computer after assigning identity in private.

TLC checks this sequence for valid, approved inputs. Tokens represent fresh identities and
configured isolation. TOML and checksum validation, real Nix and guest confinement, identity
generation, and filesystem behavior need the implementation checks below. The model assumes
atomic rename within one filesystem and an atomic durable commit for the stamped computer.
Weak fairness applies to recovery and create progress once the bounded faults stop.

### TLC runs

Run from the repository root.

```bash
tools/tla/tlc research/2026-12-10-multi-host-and-recipes-tla/MultiHostRelay.tla
tools/tla/tlc research/2026-12-10-multi-host-and-recipes-tla/RecipeBuildCache.tla
```

| Model | Exit | Generated states | Distinct states | Graph depth | Next actions covered |
|---|---:|---:|---:|---:|---:|
| MultiHostRelay | 0 | 35,638 | 10,786 | 42 | 32 of 32 |
| RecipeBuildCache | 0 | 6,502 | 1,854 | 27 | 26 of 26 |

Deadlock checking and the zero-dead-actions gate were enabled for both passing runs.

### Planted faults

Run `tools/tla/tlc --fault-run <scratch-copy>/<module>.tla` after applying one mutation from
the table. TLC produced the following counterexamples. These were the only protocol
counterexamples found. The mutations were run on temporary copies.

| Model | Mutation | Check and exit | Counterexample |
|---|---|---|---|
| Relay | In `AcceptCall`, also accept a second send when the original is already committed | `NoDuplicateCallExecution`, 12 | The engine commits, the reply times out, and replay commits again after reconnect |
| Relay | Require `faults > 0` in `SendCall` | `NoFaultProgress`, 13 | The Mac completes snapshot and follow without a fault and then waits forever without sending the call |
| Cache | In `PublishCache`, permit `stripped` as well as `flushed` | `NoPartialCacheVisible`, 12 | The lock holder renames the disk before flushing its data |
| Cache | In `AssignIdentity`, use `FreshId(1)` for both callers | `UniqueIdentityPerStampedComputer`, 12 | Both callers commit a clone with the same machine ID, SSH host key and random seed |
| Cache | Require `faults > 0` in `UseCacheAndUnlock` | `NoFaultProgress`, 13 | The cache directory is synced and both callers wait forever without a fault. This diagnostic used `--fault-run -deadlock` and removed `EveryCreateEventuallyStamps` from the scratch configuration to isolate the witness |

## Zig and Swift check mapping

The entries below name the implementation checks for the handoff. Existing checks named in the
table are starting points for the new host and cache paths.

| Relay invariant, property or fault | Zig and Swift check |
|---|---|
| `TypeOK` | Zig `engine/src/core/invariants.zig` for projections and an `engine/sim/loop_sim.zig` relay harness for frame types and handshake phases |
| `AppShowsOnlyRealStates` | Extend the Zig follower comparison in `engine/test/engine_test.zig` across SSH disconnect and resync. Swift `StoreStateMachineTests` compares the displayed projection to whole engine states |
| `NoDuplicateCallExecution` | Extend the same-ID restart test in `engine/test/engine_test.zig` and replay injection in `engine/sim/loop_sim.zig`. Count committed inputs when losing the reply before and after commit |
| `UnreachableHostExplicit` | Zig CLI integration lists `devbox` as unreachable and still lists local computers. Swift `StoreStateMachineTests` checks the devbox row and disabled actions throughout backoff, with the local group live |
| `OutcomeHonest` | Zig `engine/sim/loop_sim.zig` checks a missing or too-old reply against the recorded commit. Extend Swift `aLostCallIsUnknownUntilANewConnectionIsLive` to SSH and an unrelated event that produces the same projection |
| `EventuallyResynced` | Zig `engine/sim/laws.zig` checks that after the last injected fault the follower reaches the engine head within a bounded run. Extend Swift `ringEvictionResyncsAndConverges` across reconnect |
| `EventuallyCallSettled` | Zig `engine/sim/laws.zig` checks that the original ID gets a result or `outcomeUnknown` within the reconnect and retry budget |
| `EventuallyLocalUse` | Zig CLI and Swift `StoreStateMachineTests` issue a local operation while the remote transport is broken and assert local completion before remote recovery |
| `NoFaultProgress` | Zig `engine/sim/laws.zig` runs a clean SSH fixture through version negotiation, snapshot, follow and a successful mutating call. Swift verifies the devbox projection and call result |
| `RejectVersion`, `ReceiveVersionRejection` | Zig `engine/sim/loop_sim.zig` forces a mismatched protocol version and checks for the named refusal before any snapshot or mutation. Swift displays the named devbox error |
| `DropSsh`, `ObserveEof` | Zig `engine/sim/loop_sim.zig` closes the channel at each send and receive boundary. Swift verifies the unavailable state and that stale callbacks cannot replace the fresh snapshot |
| `ExpireDeadline` | Zig `engine/sim/loop_sim.zig` stalls connect, handshake, follow and a call reply against a controllable clock. Swift verifies the unavailable label and call outcome |
| `ForgetReply` | Zig `engine/sim/loop_sim.zig` evicts the ID after a commit and verifies that replay does not commit again or turn ambiguity into a refusal |
| `CrashEngine`, `RestartEngine` | Zig `engine/sim/loop_sim.zig` kills devbox before and after the durable commit, restarts it and checks the projection and call ID. Swift checks the fresh snapshot makes the host actionable |

| Cache invariant, property or fault | Zig check |
|---|---|
| `TypeOK` | Zig `engine/src/core/invariants.zig` checks the create lifecycle. Add a driver contract for the declared staging, guest and cache phase transitions |
| `NoPartialCacheVisible` | Zig `engine/sim/loop_sim.zig` inspects the final cache path from a second caller at each filesystem boundary. The driver contract verifies clean shutdown, identity stripping and flush before rename |
| `NoSecretsInBuildComputer` | Zig driver contract asserts an empty secret handoff, zero host mounts and pinned egress. A guest fixture checks that host or computer secrets and the host Nix store are absent during evaluation and build |
| `UniqueIdentityPerStampedComputer` | Zig driver contract inspects both committed disks for distinct machine IDs, SSH host keys and random seeds, and the cache disk for the absence of all three |
| `MutualExclusionOnBuildLock` | Zig `engine/sim/loop_sim.zig` races two callers for one host and cache key. The check requires one owner and one clean build. Run the lock contract with independent processes |
| `NoCorruptCacheOnRecovery` | Zig `engine/sim/loop_sim.zig` crashes between disk flush, rename and directory sync with the entry surviving and disappearing. Reopen the cache and require a durable valid disk before either caller can clone |
| `DurableCacheImmutable` | Zig `engine/sim/loop_sim.zig` compares the published disk across retries, subsequent creates and restart. The driver contract checks that identity writes go to private clones |
| `EveryCreateEventuallyStamps` | Zig `engine/sim/laws.zig` checks both requests finish within a bounded run after the last fault, with different identities |
| `NoFaultProgress` | Zig `engine/sim/laws.zig` runs two approved creates without injecting faults and requires one publish and two completed clones |
| `KillGuest`, `RecoverGuestFailure` | Zig `engine/sim/loop_sim.zig` kills the guest during launch, evaluation, build and shutdown. Its partial disk must be discarded before retry |
| `KillCaller`, `RetryCaller` | Zig `engine/sim/loop_sim.zig` kills the owner or waiter at each lock, publish and clone phase and restarts the create. Check lock release, orphan exit before staging cleanup, and absence of visible partial clones |
| `PowerLoss`, `RestartHost` | Zig `engine/sim/loop_sim.zig` cuts power before and after every persistence boundary. The driver recovery contract verifies that durable cache entries and committed computers survive and unfinished work is rebuilt or cloned again |
