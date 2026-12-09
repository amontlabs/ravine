# Held requests and asks

## The choice

An agent's part, 22 November 2026. A rule on main holds every push to github.com. An agent pushes
three commits to the main branch of your site. Only the push waits, the agent's other work goes on,
and you get an ask in Ravine that shows the repository, the branch and the three commits.

The options:

- Build it (recommended). Your yes lets that one push pass. With no answer before the hold's limit,
  the push is refused as held and not answered. It costs your attention: each rule that holds is a
  source of interruptions, and people who are asked often click yes. It is also the largest feature
  of this part, with two questions still open: how long a hold lasts, and how a held request is
  refused on each kind of connection.
- Leave it out. A rule allows or denies and nothing in between. It costs you the middle case: what
  you want to see first is denied, you change the rule by hand, and the agent tries again.

Recommended: build it. A push, a publish or a payment is where a person wants one look, and a hold
that always ends is the way to give it without stopping the computer.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It is large: it needs 15 decisions. Cutting it would leave a hold with no limit, which `hold-limit` rules out.

## Audit notes (December 2026)

An agent's part, 2 December 2026. A TLA+ trial of rules, holds and answers
(`research/2026-12-01-rules-precautions-extensions-tla-audit`) and a counter-trial
(`research/2026-12-02-wave4e-counter-and-recipes-security-audit`) found that deciding one request
from a set of rules holds, and that what travels around it does not yet. TLC prints a counterexample with any of these off:

1. A yes, a copy joined to it and a late yes match on computer, host, method, path and body hash. A
   client's request id only links copies that already have the same hash. Case: you allow a held
   charge of 40.00 after its hold ended; the agent sends 9,900.00 with the same
   `amz-sdk-invocation-id`, and it passes as "the next copy of that same request".
2. When your yes or a late yes releases a request, the rules the helper holds at that moment decide
   it again, and a deny rule among them denies it. Case: a push to `main` is held at 23:00, you add a
   rule that denies pushes to `main`, then tap yes on the ask still on your phone.
3. Each answer carries the rule version you gave it under, and the helper applies it only once it
   holds that version.
4. The helper writes that a yes is spent before it forwards the request, keeps that list across its
   own restarts, and confirms a yes when it spends it; the engine sends every unconfirmed yes again.
   Case: the helper forwards a charge and crashes before the engine hears; the client resends it
   and one yes passes two charges.
5. The spent list and late yeses are kept outside everything a checkpoint holds. Case: you say yes
   to a charge at 15:00, restore to 14:59 at 15:00:01, and the charge goes through twice with no
   fault.
6. A fork starts with no ask, no answer and no late yes of its parent. Case: main and its fork each
   forward a push on one yes.
7. A late yes is used by the next copy of the same request, whatever decides that copy. A yes that a
   deny rule refuses when it arrives is used up. Case: a yes kept under a deny lets a copy pass days
   later, once you remove the deny.
8. A yes forwards one copy; the other copies parked with it end.

Open for polarzero: you remove the rule that holds pushes while an ask about a push is open, then
say yes. The model lets the push pass, since your yes is the grant `kinds-of-action` names and only
a deny rule beats it. No entry says so (`which-rule-wins`).

## Protocol model

An agent's part, 8 December 2026. All four triggers in [`guides/engineering.md`](../../../guides/engineering.md)
apply (engine/helper/upstream-DNS cross-process protocol, crash recovery of durable spent yeses,
racing guest cancels / retries / rule changes / answers, and bounded-hold & progress liveness).

- **Evidence:** [`research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla),
  [`HoldsAndUnlistedHosts.cfg`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.cfg), and
  [`README.md`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/README.md) (1,422,984 states generated,
  346,807 distinct, depth 28, zero TLC relaxations, all 24 actions fired, 8/8 planted faults caught).
- **Key protocol findings enforced in Zig:** `ApprovalBindsExactBody`, `YesSpentOnce` (durable spent
  write before forward, confirm on spend, outside checkpoints and forks), `DenyAlwaysWins` (recheck
  at release and again before forwarding after upstream DNS), `AnswerVersionFence`, `EveryHoldEnds`,
  `YesNeverLost` (including returning an unspent yes when a resolving request cancels, times out, or
  fails lookup), `NoFaultProgress`, and fencing stale ask messages via `asks-for-a-burst` list
  numbering. See the full Zig check mapping table in the trial's `README.md`.

## Ask inspection and anti-truncation contract (9 December 2026)

An agent's part, 9 December 2026. Every ask shows its summary first and offers full structured inspection of the held request — decoded URL and query parameters, formatted JSON or command arguments, and visibly escaped control bytes — together with its explicit byte length. Nothing is silently truncated; when a request body exceeds the boundary inspection limit, the ask states the exact total byte length versus the inspected prefix bytes so prefix padding cannot conceal a payload tail (`what-an-ask-shows`, `holds-when-known`, `yours-to-know`).

## Follow-up rulings (9 December 2026)

**polarzero's rulings (9 December 2026):**

- **Stale ask revision:** Split an `ask_revision` mismatch out of `expired` into its own error code as a later cleanup, so clients can tell "refresh the ask" apart from "the held request is gone".
- **Approval fingerprint port:** Include `port` in the "Allow once" fingerprint alongside host, method, path, and body hash so an approval on one port cannot match another (follow-up implementation item). Skip custom operation-selecting headers unless a real host requires them.
