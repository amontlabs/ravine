# Limited mode: ask on unlisted hosts

## The choice

An agent's part, 8 December 2026, drawing on `research/2026-11-24-gap-fixes/8-holds-and-new-hosts.md`
(section G1) and polarzero's direction.

The case: an agent in a `limited` computer runs `npm install`. The registry is allowed, so packages
download, then Prisma's postinstall script tries to reach `binaries.prisma.sh` and Playwright tries
`cdn.playwright.dev`. With immediate refusal only, the install fails, you have to notice, add one
host, rerun, and fail again on the next host.

The options:

- Add an opt-in **Ask on unlisted hosts** switch under `Limited` (recommended). Unlisted hosts
  wait at the boundary and group into one open ask per computer with four choices: **Allow once**
  (this one connection on unread hosts, or this one HTTP request on read hosts), **Allow & add**
  (adds the host to this computer's allowlist), **Deny** (refuses this attempt), and **Always deny**
  (adds a persistent deny rule so noisy telemetry hosts like `ab.chatgpt.com` stop asking). While
  held, Ravine's DNS hands the computer a local placeholder IP mapped to the queried name so
  unlisted domain names never leave the Mac before you say yes. Strict immediate refusal stays one
  click away for unattended runs. It costs interactive attention while switched on, and short CLI
  timeouts still require a retry if you answer late (covered by asks outliving holds).
- Keep `limited` as immediate refusal only, with `proposed-rules` after an `open` run. It forces
  users to run untrusted work `open` first or repeatedly fail and retry whenever dependencies shift.

Recommended: build it on top of `allow-hold-or-deny` and `held-requests-and-asks`, keeping strict
immediate refusal available for unattended work.

## Protocol model

An agent's part, 8 December 2026. All four triggers in [`guides/engineering.md`](../../../guides/engineering.md)
apply (engine/helper/upstream-DNS three-process protocol with local placeholder IPs, crash recovery
of placeholder map and spent yeses, concurrent guest lookups/cancels/rule changes/answers, and
liveness without forcing upstream DNS).

- **Evidence:** [`research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.tla),
  [`HoldsAndUnlistedHosts.cfg`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/HoldsAndUnlistedHosts.cfg), and
  [`README.md`](../../../research/2026-12-08-holds-and-unlisted-hosts-tla/README.md) (1,422,984 states generated,
  346,807 distinct, depth 28, zero TLC relaxations, all 24 actions fired, 8/8 planted faults caught).
- **Invariants & Zig enforcement:** `NoUnlistedUpstreamDns` (`dns.zig` placeholder IP + `sim/laws.zig`),
  `AlwaysDenyNoUpstream` (`dns.zig` + `hold.zig`), `DenyAlwaysWins` (recheck at release and before
  forward after upstream reply), `YesSpentOnce`, `YesNeverLost` (unspent yes returned when a
  resolving request ends without forwarding), `EveryHoldEnds`, and `NoFaultProgress`; see the full
  Zig mapping table in the trial's `README.md`.
