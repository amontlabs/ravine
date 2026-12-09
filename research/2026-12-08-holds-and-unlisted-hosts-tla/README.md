# Holds, asks and unlisted hosts: protocol model for Wave 2

An agent's part, 8 December 2026, on an Apple M4 Max Mac (16 cores, 64 GB, macOS 27.2.1), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25). It is the upfront trial
(`protocol-model-before-code-v2`) for `allow-hold-or-deny`, `held-requests-and-asks` and
`limited-ask-unlisted-hosts`. It builds on `SiloRulesAndHolds` in
`research/2026-12-01-rules-precautions-extensions-tla-audit/README.md` and adds what that model
left out: Ravine's resolver with placeholder addresses (`name-lookups`), the four answers of an
unlisted-host ask, the computer's one open ask (`asks-for-a-burst`), and the upstream DNS server as
a third process that may never answer.

## Protocol model

- **Files:** `research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla` and
  `HoldsAndUnlistedHosts.cfg`.
- **Triggers (`guides/engineering.md`):**
  1. Cross-process protocol: the engine issues rule versions and keeps the ask and your answers;
     the helper decides lookups and requests, holds requests and applies answers; the upstream DNS
     server answers the helper, or fails. Each can crash or lose its connection on its own.
  2. Multi-step crash recovery: a yes is written as spent before the request is forwarded, the
     helper confirms it on spend, and the engine sends every unconfirmed answer again when the
     connection comes back.
  3. Racing actors on shared state: your answer races the hold limit, the limit on the wait for an
     address, a rule you add, the guest giving up, a retry with another body under the same client
     request id, and the upstream lookup.
  4. Temporal liveness: holds and waits end, rules converge, a yes is never lost, and with no fault
     an answered request passes.
- **Passing run:** `tools/tla/tlc research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla`
  - Deadlock checking on, zero-dead-actions gate on, no `--fault-run`, `-deadlock`, `-simulate`,
    `-dfid` or `--allow-dead-actions`, no `CHECK_DEADLOCK`.
  - Actions: the 24 actions of `Next`, named on the `\* ACTIONS:` lines of the `.cfg`, all fired.
  - Bounds: `Hosts = {"h1", "h2"}` (`h1` listed, `h2` unlisted), `Bodies = {"b1", "b2"}`,
    `NSlots = 2` requests, `MaxV = 2` rule versions, `MaxFaults = 1`.
  - Checked: 7 invariants (`TypeOK`, `NoUnlistedUpstreamDns`, `DenyAlwaysWins`,
    `ApprovalBindsExactBody`, `YesSpentOnce`, `AnswerVersionFence`, `AlwaysDenyNoUpstream`), the
    assumption `StrictestWinsOrderFree`, and 4 temporal properties (`EveryHoldEnds`,
    `RulesConverge`, `YesNeverLost`, `NoFaultProgress`).
  - States: see "Final run" at the end of this page.
- **Fairness:** weak fairness only on the engine's and the helper's own steps (applying a version
  or an answer, forwarding, ending a hold or a wait once its limit passed, reading an ask or a
  confirmation, reconnecting). The guest, you, both clocks, the upstream DNS server and faults are
  never forced. `NoFaultProgress` takes the upstream server's answers as its own hypothesis
  (`UpstreamAnswers`), not as fairness of the spec.

### Planted faults caught (`--fault-run`, each on a scratch copy, reverted before the passing run)

| # | Planted fault | What TLC printed | Trace |
|---|---|---|---|
| 1 | `UpstreamAfterYes = FALSE`: the resolver asks upstream for an unlisted name as it hands out the placeholder | `Invariant NoUnlistedUpstreamDns is violated` (exit 12) | 2 states: the guest looks up `h2` |
| 2 | `RecheckAtRelease = FALSE`: a released request is not decided again | `Invariant DenyAlwaysWins is violated` (exit 12) | 10 states: `h2` `b1` held; Allow once; the helper releases it and it waits for its address; the address arrives; you add a deny rule for `h2`; the helper applies it; the request is forwarded under the deny |
| 3 | `MatchBody = FALSE`: a yes matches host and client request id, not body hash | `Invariant ApprovalBindsExactBody is violated` (exit 12) | 9 states: `b1` and `b2` to `h2` held under one request id; Allow once on the `b1` line; `b2` is forwarded |
| 4 | Fault-free path broken: with no fault, a request your yes releases is refused (`IF faults = 0 THEN Ended` in `HRecvAns`, the yes spent, no lookup) | `Temporal properties were violated` (exit 13) | 9 states then stuttering. With `NoFaultProgress` alone: 10 states then stuttering (Allow & add; version 2 and the answer applied; the request ends). With the other three properties and no `NoFaultProgress`, the faulty spec passes (283,254 distinct states), so `NoFaultProgress` is what catches it, and it is not vacuous |
| 5 | `AnswerFence = FALSE`: an answer is applied before the helper holds its version | `Invariant AnswerVersionFence is violated` (exit 12) | 9 states: Allow & add (version 2) reaches the helper before version 2; forwarded under version 1 |
| 6 | `DurableSpent = FALSE`: the spent list is lost in a helper crash | `Invariant YesSpentOnce is violated` (exit 12) | 14 states: Allow once forwards the request; the helper crashes before its confirmation reaches the engine; the same request is held again; on reconnect the resent answer forwards it a second time |
| 7 | `Decide` checks hold before deny | `Assumption ... is false` (exit 10), before any state | `StrictestWinsOrderFree` compares `Decide` with "the strictest verdict among the matching rules" over every set of rules and every host |
| 8 | A request waiting for its address ends without its yes going back to the late yeses (`KeepYeses` without `hTok'`) | `Temporal properties were violated` (exit 13) | Full `.cfg`: 9 states then stuttering, ending in a failed upstream lookup. With `YesNeverLost` alone and `MaxFaults = 0`: 12 states then stuttering, with no fault: Allow once releases `b1`, which waits for its address; the guest gives up; the yes is gone |

## What the model holds

| Actor | Keeps | Does |
|---|---|---|
| The guest (hostile) | the address it holds for each name, the requests it sent | looks a name up; connects to the address it holds and sends a body of its choosing, every copy with the same client request id; gives up while a request is held or waits for its address |
| The helper (boundary and resolver) | rule version and placeholder map (in its lease), late yeses, spent answers (durable), each name's real address, its upstream lookups with the yes behind each | answers a lookup: refused if denied, upstream if listed, a placeholder if unlisted, refused if no rule lets the name through; decides a request (deny > hold > allow > no rule); parks a held request and raises its ask; applies a newer version and refuses parked requests a new deny matches; applies an answer once it holds its version; releases one exact copy, decides it again, resolves it upstream and forwards it, spending the yes; ends a hold, or a wait for an address, once its limit passed, keeping an unspent yes; crashes |
| The engine (core and store) | newest version, the rules of each version, the ask's lines by fingerprint `(host, body hash)`, each answer with its version and whether the helper confirmed it | opens a line of the one open ask or joins the line of its fingerprint; on reconnect sends the newest version and every unconfirmed answer; crashes |
| The upstream DNS server | | answers a lookup, or the lookup fails or is lost (a fault); never forced to answer |
| You | | Allow once, Allow & add (allow rule at the next version), Deny (this attempt), Always deny (deny rule at the next version); add a deny rule outside an ask |
| The connection | messages in flight each way, as sets | drops: every message in flight is lost (a socket loses messages only by closing); comes back, and both sides send again what the other may miss |

Time is not forced. `TimerFires` and `ResolveTimerFires` (a limit passed) have no fairness;
`HoldLimit` and `ResolveLimit` (the helper ends the hold or the wait) have weak fairness.
`EveryHoldEnds` says what must happen from the moment a limit passed (`guides/engineering.md`,
item 6): a held request stops being held, and a wait for an address ends.

## Counterexamples and changes while designing

1. The first model had both hosts unresolved, any body to any host, every rule edit, and an engine
   that sends its version and its unconfirmed answers again at any time. Safety alone reached
   9,714,759 distinct states; with liveness, it passed in 7 min 20 s at 947,940 states. The listed
   host now starts resolved and takes one body (the exact-body race is checked on the unlisted
   host), the only rule you add outside an ask is a deny on the unlisted host, and a name already
   given a placeholder is not looked up again.
2. TLC's coverage report names actions over constant sets by their inner name, so `Next` lists
   those inline and wraps only actions over variable sets (`HRecvRulesAny`, `HRecvAnsAny`,
   `UpstreamReplyAny`, `UpstreamFailAny`, `ERecvAskAny`, `ERecvDoneAny`).
3. Sending again at any time made most of the states. The link is now a connection that loses
   messages only by dropping, and both sides send again on reconnect. An answer given under a
   version the helper does not hold yet waits on the connection. A scratch variant that guarded
   resends by the helper's version deadlocked in quiet states; `Settled` lets a run with nothing in
   flight and nothing waiting stay where it is.
4. The switch to immediate refusal doubled the states and is left out of the behaviours (see "Not
   checked"). The ghost `cut` is read only while no fault happened, so a fault resets it.
5. Review round 1 found that a request released by a yes and waiting for its address dropped the
   yes when it ended without forwarding (H1), that the model forced the upstream server to answer
   (M1), and that `NoUnlistedUpstreamDns` needed a waiting request as witness, which a guest that
   gives up after the lookup was sent breaks (M2). Three counterexamples came out of the fixes:
   - With `GuestCancel` on a waiting request, the yes was lost at depth 8 with no fault. Fix:
     `KeepYeses`, below, and planted fault 8.
   - With the upstream server no longer forced, `EveryHoldEnds` failed: a hold whose limit had
     passed was released by a yes into a wait for its address, which never ended. Time is not
     forced, so a passed hold limit now requires only that the request stop being held, and the
     wait for an address has its own limit (`ResolveTimerFires`, `ResolveLimit`).
   - `NoUnlistedUpstreamDns` with the ask line as witness failed in 14 states: a stale ask message
     reopened the line (a new generation) while the approved lookup was still in flight. The
     witness is now the ghost `approved`, every Allow once and Allow & add you gave.

## Decisions the model makes where the plan does not

1. A rule version the helper applies refuses at once every parked request a new deny rule matches.
   The recheck in `HRecvAns` is then unreachable in this model; planted fault 2 is caught at
   `ForwardResolved`, where a released request waits for its address. Code should keep both
   checks.
2. A yes released into an upstream lookup is spent when the request is forwarded, not when it is
   released.
3. **`hold.zig` must keep an unspent yes when a request waiting for its address ends without being
   forwarded** (the program gives up, Ravine's limit on the wait passes, the lookup fails or is
   lost). The yes goes back to the late yeses, so the next exact copy passes once, as
   `hold-sentence` promises; or, if the host is listed now, it is spent, since the rule lets that
   copy through. Only a deny rule at release uses a yes up without forwarding. A helper crash
   loses late yeses, and the engine sends them again (`YesNeverLost`).
4. Allow & add with no request still held is spent at once: the host is listed, so a retry passes
   by the rule.
5. Allow & add and Always deny carry the version that adds their rule (`va = cv + 1`), not the
   version in force when you answered, as `rule-versions` words it. The helper applies them only
   once it holds the new rule. This is stricter than the plan.
6. Allow once beats "hold" and "no rule", never a deny rule, as in `SiloRulesAndHolds`.
7. The helper keeps the placeholder map with its rule version, so a placeholder the guest holds
   still names its host after a helper restart.
8. On reconnect the helper raises again the ask of each request it still holds.

## Mapping to Zig checks

Built in `feat/rules-holds-and-unlisted-asks` (`65570fd7f1`) across `engine/src/helper/boundary/rules.zig`, `engine/src/helper/boundary/hold.zig`, `engine/src/helper/boundary/test/hold_test.zig`, `engine/src/helper/boundary/dns.zig`, `engine/src/helper/boundary/relay.zig`, `engine/src/core/core.zig`, and `engine/sim/laws.zig`. The table below records the upfront mapping from each TLA+ invariant, temporal property, and fault to its Zig enforcement and test checks. Paths are under `engine/`.

| TLA+ invariant / property / fault | Kind | Enforced in Zig |
|---|---|---|
| `TypeOK` | safety | `src/core/invariants.zig`: an ask line's fingerprint (host, body hash), its generation, its answer of four, the version it was given under, whether the helper confirmed it |
| `StrictestWinsOrderFree` | safety | `src/helper/boundary/policy.zig` `decide` over a rule set with the unlisted-hold rule; bounded exhaustive test over every set of rules of two hosts in every order; law `decision_is_strictest_match` in `sim/laws.zig` on every decision of the world's helper, with `sim/explore.zig` generating rule sets in shuffled order |
| `NoUnlistedUpstreamDns` | safety | `src/helper/boundary/dns.zig`: with ask on, an unlisted name is answered from the placeholder range and `exchange` runs only for a listed name or a yes `hold.zig` released; law `no_unlisted_upstream_lookup` in `sim/laws.zig`, witnessed by the record of your answers; hostile test counting upstream packets |
| `DenyAlwaysWins` | safety | `src/helper/boundary/hold.zig` (new): decide again at release and again before forwarding a request that waited for its address; law `deny_at_dispatch_wins` in `sim/laws.zig`, searched by `sim/explore.zig` with a deny added between a release and its upstream answer |
| `ApprovalBindsExactBody` | safety | `src/helper/boundary/hold.zig`: answers and late yeses carry `(computer, host, method, path, body hash)`; a client request id only joins copies with an equal key. Law `yes_forwards_its_exact_body` in `sim/laws.zig`; `sim/explore.zig` and `sim/gen.zig` send copies with the same request id and different bodies around each answer; hostile test with the same `amz-sdk-invocation-id` |
| `YesSpentOnce` | safety | `hold.zig` writes the spent list durably before forwarding; law `yes_spent_once` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the helper between the spent write and the forward, and after the forward |
| `AnswerVersionFence` | safety | `hold.zig` applies an answer only when the policy epoch in force (`policy.zig` `Registry`) is at least its version; law `answer_applied_under_its_version`; `sim/explore.zig` delivers answers and versions out of order |
| `AlwaysDenyNoUpstream` | safety | `dns.zig` refuses a denied name before any upstream call; `hold.zig` raises no ask for a denied host; law `denied_host_never_asked_or_looked_up` |
| `EveryHoldEnds` | liveness | `hold.zig` timers on every held request and every wait for an address; liveness law `every_wait_ends` in `sim/laws.zig` (`liveness-has-a-number`), with `sim/loop_sim.zig` firing both timers |
| `RulesConverge` | liveness | `policy.zig` monotone epochs; liveness law `policy_converges` after the last fault in `sim/loop_sim.zig` |
| `YesNeverLost` | liveness | `hold.zig` keeps an unspent yes when a wait for an address ends (decision 3); the engine resends unconfirmed answers on reconnect; liveness law `yes_never_lost` in `sim/laws.zig`, with `sim/explore.zig` cancelling, timing out and failing lookups of released requests |
| `NoFaultProgress` | liveness | `sim/loop_sim.zig` fault-free run with an upstream that answers: Allow & add on an unlisted host resolves upstream and forwards, and Allow once forwards; end-to-end test in `src/helper/runner.zig` (`helper_runner`) with a fake upstream resolver |
| `TimerFires`, `HoldLimit` | timeout (fault) | `hold.zig` hold timer; `sim/loop_sim.zig` and `sim/explore.zig` let the hold limit pass at any point, including between your answer and its arrival |
| `ResolveTimerFires`, `ResolveLimit` | timeout (fault) | `hold.zig` timer on the wait for an upstream address; `sim/explore.zig` lets it pass while a released request waits |
| `UpstreamFail` | fault | `dns.zig` `exchange` failure or timeout; the world's fake upstream in `sim/world.zig` fails or drops lookups; `sim/loop_sim.zig` checks the yes is kept |
| `HCrash` | fault | `sim/loop_sim.zig` helper crash and restart; `src/helper/runner.zig` keeps lease (version, placeholder map) and spent list across restart |
| `ECrash`, `LinkDrop`, `Reconnect` | fault | the engine-helper transport of the world in `sim/world.zig`, driven by `sim/actions.zig`: drop the connection, resend on reconnect |
| `GuestLookup`, `GuestSend`, `GuestCancel` | hostile input | `sim/gen.zig` lookups, bodies and request ids; hostile test with root inside the computer |

## Not checked

- `MaxV = 2`: at most one rule change per run, so Allow & add or Always deny never races a second,
  later rule change.
- The switch between asking and immediate refusal, as behaviours. Its rule (`AskRule`) and the "no
  rule means deny" verdict are in `Decide` and checked by `StrictestWinsOrderFree`.
- The ask-level parts of `asks-for-a-burst`: the 2-second gathering window, the number of each
  version of the list, the 120-second window for joining a repeat, and "a yes lets pass only its
  newest copy" (the model releases any one parked copy, `\E x \in M`).
- Hold rules on a listed host and answers on such a host's lines: their precedence is checked by
  the assumption only.
- More than two requests, more than one fault, a raw IP with no lookup, and the ask's own limit.

## Final run

`tools/tla/tlc research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla`, exit 0:
1,422,984 states generated, 346,807 distinct states, graph depth 28, no error, in 2 min 29 s
(17 temporal branches over 5,895,719 product states). The coverage report lists `Init` and the 24
actions of `Next`; each of the 24 fired, and the zero-dead-actions gate passed. `HoldLimit`,
`ResolveLimit`, `LinkDrop` and `Settled` fired only into states already found (0 distinct states,
thousands of transitions each; the exact counts vary a little between runs with 16 workers).
