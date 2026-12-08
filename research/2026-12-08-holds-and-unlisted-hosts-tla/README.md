# Holds, asks and unlisted hosts: protocol model for Wave 2

An agent's part, 8 December 2026, on an Apple M4 Max Mac (16 cores, 64 GB, macOS 27.2.1), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25). It is the upfront trial
(`protocol-model-before-code-v2`) for `allow-hold-or-deny`, `held-requests-and-asks` and
`limited-ask-unlisted-hosts`. It builds on `SiloRulesAndHolds` in
`research/2026-12-01-rules-precautions-extensions-tla-audit/README.md` and adds what that model
left out: Ravine's resolver with placeholder addresses, the four answers of an unlisted-host ask,
the computer's one open ask, and the upstream DNS server as a third process.

## Protocol model

- **Files:** `research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla` and
  `HoldsAndUnlistedHosts.cfg`.
- **Triggers (`guides/engineering.md`):**
  1. Cross-process protocol: the engine issues rule versions and keeps the ask and your answers;
     the helper decides lookups and requests, holds requests and applies answers; the upstream DNS
     server answers the helper. Each can crash or lose its connection on its own.
  2. Multi-step crash recovery: a yes is written as spent before the request is forwarded, the
     helper confirms it on spend, and the engine sends every unconfirmed answer again when the
     connection comes back.
  3. Racing actors on shared state: your answer races the hold limit, a rule you add, the guest
     giving up, a retry with another body under the same client request id, and the upstream
     lookup.
  4. Temporal liveness: holds end, rules converge, a yes is never lost, and with no fault an
     answered request passes.
- **Passing run:** `tools/tla/tlc research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla`
  - Deadlock checking on, zero-dead-actions gate on (all 22 actions fired), no `--fault-run`,
    `-deadlock`, `-simulate`, `-dfid` or `--allow-dead-actions`, no `CHECK_DEADLOCK`.
  - Bounds: `Hosts = {"h1", "h2"}` (`h1` listed, `h2` unlisted), `Bodies = {"b1", "b2"}`,
    `NSlots = 2` requests, `MaxV = 2` rule versions, `MaxFaults = 1`.
  - Checked: 7 invariants (`TypeOK`, `NoUnlistedUpstreamDns`, `DenyAlwaysWins`,
    `ApprovalBindsExactBody`, `YesSpentOnce`, `AnswerVersionFence`, `AlwaysDenyNoUpstream`), the
    assumption `StrictestWinsOrderFree`, and 4 temporal properties (`EveryHoldEnds`,
    `RulesConverge`, `YesNeverLost`, `NoFaultProgress`).
  - States: 863,351 states generated, 243,308 distinct states, graph depth 28, 0 errors, in
    1 min 00 s (15 temporal branches over 3,649,620 product states).
- **Planted faults caught (`--fault-run`, each on a scratch copy, reverted before the passing run):**

| # | Planted fault | What TLC printed | Trace |
|---|---|---|---|
| 1 | `UpstreamAfterYes = FALSE`: Ravine's resolver asks upstream for an unlisted name as it hands out the placeholder | `Invariant NoUnlistedUpstreamDns is violated` (exit 12) | 2 states: the guest looks up `h2` |
| 2 | `RecheckAtRelease = FALSE`: a released request is not decided again | `Invariant DenyAlwaysWins is violated` (exit 12) | 11 states: two requests to `h2` are held; you answer Allow once; the helper releases one, which waits for its upstream address; you add a deny rule for `h2`; the helper applies it; the address arrives and the request is forwarded under the deny |
| 3 | `MatchBody = FALSE`: a yes matches by host and client request id, not body hash | `Invariant ApprovalBindsExactBody is violated` (exit 12) | 9 states: `b1` and `b2` to `h2` are held under one request id; you answer Allow once to the `b1` line; the helper releases `b2`, which is forwarded |
| 4 | The fault-free path broken: with no fault, a request released by your yes is refused (`IF faults = 0 THEN Ended` in `HRecvAns`, the yes spent, no lookup) | `Temporal properties were violated` (exit 13) | 9 states then stuttering: `b1`/`b2` held; you answer Allow & add; the helper applies version 2 and the answer, and the request ends. Run with `NoFaultProgress` alone it fails the same way; run with the other three properties and no `NoFaultProgress`, it passes (210,821 distinct states), so `NoFaultProgress` is the one that catches it |
| 5 | `AnswerFence = FALSE`: an answer is applied before the helper holds its version | `Invariant AnswerVersionFence is violated` (exit 12) | 9 states: you answer Allow & add (version 2); the answer reaches the helper before version 2; the request is forwarded under version 1 |
| 6 | `DurableSpent = FALSE`: the spent list is lost in a helper crash | `Invariant YesSpentOnce is violated` (exit 12) | 14 states: Allow once forwards the request; the helper crashes before its confirmation reaches the engine; the guest sends the same request, which is held; on reconnect the engine resends the unconfirmed answer and it forwards the second copy |
| 7 | `Decide` checks hold before deny | `Assumption ... is false` (exit 10), before any state | `StrictestWinsOrderFree` compares `Decide` with "the strictest verdict among the matching rules" over every set of rules and every host |

## What the model holds

| Actor | Keeps | Does |
|---|---|---|
| The guest (hostile) | the address it holds for each name, the requests it sent | looks a name up; connects to the address it holds and sends a body of its choosing, every copy with the same client request id; gives up while held |
| The helper (boundary and resolver) | rule version (in its lease, with the placeholder map), late Allow once answers, spent answers (durable), the real address of each name, its upstream lookups | answers a lookup: refused if denied, upstream if listed, a placeholder if unlisted, refused if no rule lets the name through; decides a request (deny > hold > allow > no rule); parks a held request and raises its ask; applies a newer version and refuses parked requests a new deny matches; applies an answer once it holds its version; releases one exact copy, decides it again, resolves it upstream and forwards it, spending the yes; ends a hold once the limit has passed; crashes |
| The engine (core and store) | newest version, the rules of each version, the ask's lines by fingerprint `(host, body hash)`, each answer with its version and whether the helper confirmed it | opens a line of the one open ask or joins the line of its fingerprint; on reconnect sends the newest version and every unconfirmed answer; crashes |
| The upstream DNS server | | answers a lookup the helper sent it |
| You | | Allow once, Allow & add (allow rule at the next version), Deny (this attempt), Always deny (deny rule at the next version); add a deny rule outside an ask |
| The connection | messages in flight each way, as sets | drops: every message in flight is lost (a socket loses messages only by closing); comes back, and both sides send again what the other may miss |

Time is not forced: `TimerFires` (the limit passed) has no fairness, and `HoldLimit` (the helper
ends the hold) has weak fairness. `EveryHoldEnds` says what must happen from the moment the limit
passed (`guides/engineering.md`, item 6).

## Counterexamples and changes while designing

TLC found no counterexample to the protocol itself: the first full run passed every invariant and
property. What changed was the model, to keep it exact and small enough.

1. The first model had both hosts unresolved, any body to any host, every rule edit, and an engine
   that sends its version and its unconfirmed answers again at any time. Safety alone reached
   9,714,759 distinct states in 1 min 30 s; with liveness, a run passed every property but took
   7 min 20 s at 947,940 states. The listed host now starts resolved and takes one body (the
   exact-body race is checked on the unlisted host), the only rule you add outside an ask is a
   deny on the unlisted host, and a name already given a placeholder is not looked up again.
2. That run's coverage report named actions over constant sets by their inner name
   (`GuestLookup`, not `GuestLookupAny`), so the gate could not find them. `Next` now lists those
   inline and wraps only actions over variable sets (`HRecvRulesAny`, `HRecvAnsAny`,
   `UpstreamReplyAny`, `ERecvAskAny`, `ERecvDoneAny`).
3. Sending again at any time made most of the states. The link is now a connection that loses
   messages only by dropping, and both sides send again on reconnect, as a socket does. An answer
   given under a version the helper does not hold yet now waits on the connection instead of being
   dropped and sent again. A scratch variant that guarded resends by the helper's version
   deadlocked in quiet states; the model has `Settled` for a run with nothing in flight and
   nothing held.
4. The switch to immediate refusal (`limited-ask-unlisted-hosts`: "switch unlisted hosts between
   immediate refusal and holding") doubled the states and pushed the run to 2 min 12 s. It is left
   out of the behaviours; its rule (`AskRule`) and the "no rule means deny" verdict stay in
   `Decide` and are checked by `StrictestWinsOrderFree`.
5. The ghost `cut` (a hold ended early) is read only while no fault happened, so a fault resets
   it: 338,022 states became 243,308.

## Decisions the model makes where the plan does not

1. A rule version the helper applies refuses at once every parked request a new deny rule matches.
   As a result the recheck in `HRecvAns` is unreachable in this model: the planted fault 2 is
   caught at `ForwardResolved`, where a released request waits for its address. Code should keep
   both checks.
2. A yes released into an upstream lookup is spent when the request is forwarded, not when it is
   released. A helper crash during the lookup then loses nothing: the engine sends the answer
   again and it waits for the next copy.
3. Allow & add with no request still held is spent at once: the host is listed, so a retry passes
   by the rule, not by the yes.
4. Allow once beats "hold" and "no rule", never a deny rule, as in `SiloRulesAndHolds`.
5. The helper keeps the placeholder map with its rule version, so a placeholder the guest holds
   still names its host after a helper restart.
6. On reconnect the helper raises again the ask of each request it still holds.

## Mapping to Zig checks

None exists yet; each row says where it goes. Paths are under `engine/`.

| TLA+ invariant / property / fault | Kind | Enforced in Zig |
|---|---|---|
| `TypeOK` | safety | `src/core/invariants.zig`: an ask line's fingerprint (host, body hash), its generation, its answer of four, the version it was given under, whether the helper confirmed it |
| `StrictestWinsOrderFree` | safety | `src/helper/boundary/policy.zig` `decide` over a rule set with the unlisted-hold rule; bounded exhaustive test over every set of rules of two hosts and every order |
| `NoUnlistedUpstreamDns` | safety | `src/helper/boundary/dns.zig`: a limited computer with ask on answers an unlisted name from the placeholder range and calls `exchange` only for listed names or a name `hold.zig` released; hostile test counting upstream packets; law `no_unlisted_upstream_lookup` in `sim/laws.zig` |
| `DenyAlwaysWins` | safety | `src/helper/boundary/hold.zig` (new): decide again at release and again before forwarding a request that waited for its address; law `deny_at_dispatch_wins` in `sim/laws.zig`, searched by `sim/explore.zig` with a deny added between a release and its upstream answer |
| `ApprovalBindsExactBody` | safety | `src/helper/boundary/hold.zig`: an answer and a late yes carry a key `(computer, host, method, path, body hash)`; the client request id only joins copies with an equal key. Hostile test: same `amz-sdk-invocation-id`, different body, after a yes |
| `YesSpentOnce` | safety | `src/helper/boundary/hold.zig` writes the spent list durably before forwarding; law `yes_spent_once` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the helper between the spent write and the forward, and after the forward |
| `AnswerVersionFence` | safety | `src/helper/boundary/hold.zig`: an answer is applied only when the policy epoch in force (`policy.zig` `Registry`) is at least its version; law `answer_applied_under_its_version`; the world in `sim/explore.zig` delivers answers and versions out of order |
| `AlwaysDenyNoUpstream` | safety | `src/helper/boundary/dns.zig` refuses a denied name before any upstream call; `hold.zig` raises no ask for a denied host; law `denied_host_never_asked_or_looked_up` |
| `EveryHoldEnds` | liveness | `src/helper/boundary/hold.zig` timer on every held request and every request waiting for its address; liveness law `every_wait_ends` in `sim/laws.zig` (`liveness-has-a-number`) |
| `RulesConverge` | liveness | `src/helper/boundary/policy.zig` monotone epochs; liveness law `policy_converges` after the last fault in `sim/loop_sim.zig` |
| `YesNeverLost` | liveness | engine resends unconfirmed answers on reconnect; liveness law `yes_never_lost` in `sim/laws.zig` |
| `NoFaultProgress` | liveness | `sim/loop_sim.zig` fault-free run: an unlisted host answered Allow & add resolves upstream and forwards, and Allow once forwards; end-to-end test in `src/helper/runner.zig` (`helper_runner`) with a fake upstream resolver |
| `HCrash` | fault | `sim/loop_sim.zig` helper crash and restart; `src/helper/runner.zig` keeps lease (version, placeholder map) and spent list across restart |
| `ECrash`, `LinkDrop`, `Reconnect` | fault | the engine-helper transport of the world in `sim/world.zig`, driven by `sim/actions.zig`: drop the connection, resend on reconnect |
| `GuestLookup`, `GuestSend`, `GuestCancel` | hostile input | `sim/gen.zig` lookups, bodies and request ids; hostile test with root inside the computer |

## Not checked

- The switch between ask and immediate refusal, as behaviours (see change 4).
- Hold rules on a listed host, and answers on such a host's lines: the precedence is checked by
  the assumption only.
- More than two requests, more than one rule change, more than one fault, an upstream lookup that
  fails or is lost, a raw IP with no lookup, and the ask's own time limit.
