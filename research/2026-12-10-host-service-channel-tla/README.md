# A channel to a named service on your Mac: protocol model

An agent's part, 10 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25). It is the upfront trial
(`protocol-model-before-code-v2`) for `host-service-channel`, under the rules of
`operation-of-a-request`.

## Protocol model

- **Files:** `research/2026-12-10-host-service-channel-tla/HostServiceChannel.tla` and
  `HostServiceChannel.cfg`.
- **Triggers (`guides/engineering.md`):**
  1. Cross-process protocol: the engine issues each computer's grants as numbered policies; the
     helper applies them, decides each call on the channel and dials the Mac's loopback port; the
     guest sends calls over vsock; the service on the Mac answers or is down. Each can crash, lag
     or lose its link on its own.
  2. Multi-step crash recovery: a helper that crashed is started again from the computer's row in
     two steps (the engine takes the row's policy, then the helper comes up with it), and the
     engine sends the newer policy again; while no helper runs, the engine confirms a policy
     itself.
  3. Racing actors on shared state: your grant, revoke and fork race calls in flight, held calls,
     your Allow once, a helper start and the service going down.
  4. Temporal liveness: policies converge, holds end, and with no fault a granted call the rules
     allow is answered.
- **Passing run:** `tools/tla/tlc research/2026-12-10-host-service-channel-tla/HostServiceChannel.tla`
  - Deadlock checking on, zero-dead-actions gate on, no `--fault-run`, `-deadlock`, `-simulate`,
    `-dfid` or `--allow-dead-actions`, no `CHECK_DEADLOCK`.
  - Actions: the 21 actions of `Next`, named on the `\* ACTIONS:` lines of the `.cfg`, all fired.
  - Bounds: two computers (`src`, and `fork` once you fork it), port `1` you may grant to `src` and
    port `2` nobody grants, `MaxEpoch = 3` (grant, revoke, grant again), `MaxCalls = 2`,
    `MaxFaults = 1`.
  - Checked: 7 invariants (`TypeOK`, `GrantNeedsYou`, `ForkNeverInheritsGrant`,
    `NoCallWithoutGrant`, `RevokeAckedOnlyAfterCut`, `EveryForwardedCallRecorded`,
    `HostPinnedOriginStripped`) and 3 temporal properties (`PoliciesConverge`, `EveryHoldEnds`,
    `NoFaultProgress`).
  - States: 25,939,200 states generated, 4,203,814 distinct states, graph depth 29, no error, in 19 min 57 s with 16 workers. The coverage report lists `Init` and the 21 actions of `Next`; each fired, and the zero-dead-actions gate passed.
- **Fairness:** weak fairness only on the engine's and the helper's own steps (sending a policy
  again, reading an acknowledgement, starting a helper, applying a policy, deciding, forwarding,
  ending a hold at its limit) and on the service answering and coming back. You, the guest and the
  faults are never forced. `NoFaultProgress` holds while no fault happened and you revoked nothing.

## What the model holds

| Actor | Keeps | Does |
|---|---|---|
| You | | grant `src` the port (a new grant id: the policy that made it), revoke it, fork `src`, answer a held call with Allow once |
| The engine (core and store) | each computer's newest policy, the grant of every policy it issued, the newest policy it counts in force, the row's policy a helper start took | sends the newest policy again while it is not acknowledged; reads acknowledgements; starts a helper from the row (a narrowing is in the row at once, a widening once acknowledged); confirms a policy itself while no helper runs and no start is under way |
| The helper (boundary) | the policy it applies and the grant id it enforces | applies a newer policy, cuts every call admitted under a grant id the policy does not hold, then acknowledges; decides a call by the port the guest names; records a call and its header edits, then forwards it with Host pinned and Origin stripped, after checking its grant id once more; ends a hold at its limit |
| The guest (hostile) | one call at a time | names any port, writes any Host and Origin, asks for an operation the rules allow or hold; closes a call that ended |
| The Mac service | | answers a forwarded call while it listens; goes down (a fault) and comes back |
| The link | messages in flight each way, as sets | drops (a fault): every message in flight is lost |

## Planted faults caught (`--fault-run`, each with one constant of the `.cfg` set `FALSE`)

| # | Constant set `FALSE` | What it breaks | What TLC printed | Trace |
|---|---|---|---|---|
| 1 | `FreshFork` | a fork's row takes its source's grant | `Invariant GrantNeedsYou is violated` (exit 12) | 3 states: you grant `src`; you fork it |
| 2 | `CutByGrantId` | a policy cuts a call only when its port is no longer granted, not by grant id | `Invariant RevokeAckedOnlyAfterCut is violated` (exit 12) | 9 states: grant (1), revoke (2), grant again (3) while the helper has seen none; the guest opens a call; the helper applies 1 and admits the call under grant 1; it applies 3 without seeing 2, still granted, so nothing is cut; the engine reads the acknowledgement of 3 while the call admitted under the revoked grant 1 is live |
| 3 | `CutOnNarrow` | a narrowing cuts nothing | `Invariant RevokeAckedOnlyAfterCut is violated` (exit 12) | 10 states: as fault 2, with a fork made on the way |
| 4 | `ConfirmFence` | the engine confirms a policy while a helper start is under way | `Invariant RevokeAckedOnlyAfterCut is violated` (exit 12) | 10 states: grant; the helper crashes; the engine confirms the grant itself and starts a helper from the row (granted); you revoke; the engine confirms the revoke itself; the helper comes up with the grant, and nothing sends it the revoke; the guest's call is admitted |
| 5 | `RecordBeforeForward` | a call goes on before it is in the record | `Invariant EveryForwardedCallRecorded is violated` (exit 12) | 6 states: grant; the guest opens a call; the helper applies the grant, decides and forwards |
| 6 | `PinHeaders` | the guest's Host and Origin reach the service | `Invariant HostPinnedOriginStripped is violated` (exit 12) | 6 states: as fault 5, with a guest-written Host and Origin |
| 7 | `ServeGranted` (with `MaxEpoch = 1`, `MaxCalls = 1`) | with no fault, a granted call the rules allow is refused | `Temporal properties were violated` (exit 13) | 10 states then stuttering: the guest opens a call; you grant; the helper applies it; the call is refused and closed, never answered |

## Counterexamples and changes while designing

1. The first draft had no grant ids (a policy cut a call when its port was no longer granted),
   started a helper in one step, let the guest of either computer write Host and Origin apart and
   ran `MaxEpoch = 2`. It was stopped at 3.7 million distinct states with the queue still growing,
   before any error, and replaced: Host and Origin are one flag (a guest that writes both), and a
   design consult predicted two races the draft could not reach. Both were put in the model from
   its next version and are now planted faults that TLC catches:
   - Revoke then grant again with the helper seeing only the last policy (fault 2): a call admitted
     under the first grant stays live under the second. Fix: a grant id of its own, the number of
     the policy that made it, carried with the grant to the helper; a call is cut by any policy
     whose grant of its port has another id.
   - A revoke racing a helper start while the engine confirms policies of a computer with no helper
     itself (fault 4): the helper comes up with the revoked grant and nothing sends it the revoke.
     Fix: the start takes the row's policy as a step of its own, and the engine confirms a policy
     itself only while no start is under way.
2. With these two changes the model passed on its first run (25,939,200 states, the same numbers as
   the final run).

## Decisions the model makes where the plan does not

1. A grant has an id of its own, the number of the policy that made it. A call is admitted under a
   grant id and cut by any policy whose grant of that port has another id, so a revoke the helper
   never saw (revoke then grant again, both sent while the link was down) still cuts what the first
   grant admitted.
2. The engine counts a stopped computer's policy in force itself only while no helper start is
   under way: a start takes the row's policy first, and a helper started from a row older than the
   policy counted in force would enforce a revoked grant with nothing to send it the newer one.
3. A call allowed by the rules, or released by Allow once, is written to the record with each edit
   made to its headers before the helper dials the service, and is checked against the grant id it
   was admitted under just before it is forwarded.
4. The channel works in every network mode: no step of the model reads the computer's network
   setting.
5. A fork's row takes no grant. Granting the fork is a grant of its own, by its name, with its own
   id.

## Mapping to Zig checks

Each row names the check that enforces it in the build (`feat/host-service-channel`); the test
names are the ones the build gives them.

| TLA+ invariant / property / fault | Kind | Enforced in Zig |
|---|---|---|
| `TypeOK` | safety | `engine/src/core/invariants.zig`: each computer's service grants are classed (port at least 1024, at most `services_max`, no two on one port, a grant's id is a policy number not above the computer's newest); `api.ComputerRow.services` cannot be added without its line in `fork_inherits` |
| `GrantNeedsYou` | safety | `engine/src/core/core.zig`: a grant is made only by `network.grant_service`, a call you make; an extension's enable installs rules and never a grant; core tests of the grant refusals; a law of `engine/sim/laws.zig` that every grant a computer holds was granted to it by name |
| `ForkNeverInheritsGrant` | safety | `fork_inherits.services = .reset` in `engine/src/core/core.zig` (checked at compile time); core test that a fork of a computer with a grant, or one under way, starts with none and a grant of the fork has an id of its own |
| `NoCallWithoutGrant` | safety | `engine/src/helper/runner/managed_net.zig`: the preamble's port is decided against the live grant, and a port with no grant is closed and recorded; the boundary checks the call's grant id again just before it dials `127.0.0.1:<port>`; relay tests of a port with no grant and of a revoke between decision and forward |
| `RevokeAckedOnlyAfterCut` | safety | `engine/src/helper/daemon/lease.zig` `widerThan`: a grant removed, or its id changed, is a narrowing; the boundary's policy registry cuts every service call and held call admitted under a grant id the new policy does not hold before the policy is acknowledged; lease tests and relay tests of a revoke and of a revoke then grant again |
| `ConfirmFence` (fault 4) | safety | `engine/src/core/core.zig`: the engine confirms a stopped computer's policy itself only while no helper start is under way; core test of a revoke while a start is under way |
| `EveryForwardedCallRecorded` | safety | the boundary writes the `service-call` fact and the `header-set` / `header-removed` notes before the first byte reaches the service, and refuses the call when it cannot; relay test that compares what the service received with the record |
| `HostPinnedOriginStripped` | safety | the boundary replaces Host with `127.0.0.1:<port>` and removes every Origin on every service call, whatever the rules; relay tests under a rule naming operations and under All calls |
| `PoliciesConverge` | liveness | the engine sends an unacknowledged policy again on reconnect and after a helper start (`engine/src/drivers/helper.zig`); `engine/sim/loop_sim.zig` and the core simulator grant, revoke and fork with services among their moves and check that policies converge after the last fault |
| `EveryHoldEnds` | liveness | `engine/src/helper/boundary/hold.zig` timers, unchanged, on held service calls |
| `NoFaultProgress` | liveness | relay test: a granted call the rules allow is forwarded to a fake service on the Mac's loopback and its answer reaches the guest, in every network mode, `closed` included |
| `HelperCrash`, `EngineStartHelper`, `HelperUp` | fault, recovery | `engine/src/helper/runner/runner_test.zig`: a helper started again takes the row's services; `rowPolicyEpoch` in `engine/src/core/state.zig` leaves out a grant under way and keeps a revoke |
| `LinkDrop` | fault | the engine-helper link of `engine/sim/world.zig`, dropped by `engine/sim/actions.zig`, with services in the policy it resends |
| `ServiceDown`, `ServiceBack` | fault | relay test: nothing listens on the granted port, and the call is refused and recorded |
| `GuestOpen` (hostile) | hostile input | relay tests with any port in the preamble, any Host, any Origin, `CONNECT`, absolute-form targets, two lengths, `Upgrade`, dot segments and `;` parameters |

## Not checked

- One port you may grant per computer, one call at a time per computer, two calls in a run, and at
  most one fault.
- The operation rules themselves (method, path and body fields, deny over hold over allow): the
  model takes their verdict, allow or hold, as the guest's choice. `StrictestWinsOrderFree` in
  `research/2026-12-08-holds-and-unlisted-hosts-tla/` and `rules.zig`'s tests check the order.
- Rule edits racing a held call: checked in `HoldsAndUnlistedHosts`.
- The guest-side forwarder and the list of granted ports it reads: it is convenience, outside what
  Ravine trusts; the helper decides by the port the preamble names and the grant it holds.
- An engine crash: its tables are durable and a crash is, to the helper, a dropped link
  (`LinkDrop`) followed by the engine sending its newest policy again.
