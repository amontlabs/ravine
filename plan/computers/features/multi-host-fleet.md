# Several personal hosts in one app and command

## The choice

An agent's part, 9 December 2026. You run everyday computers locally on your laptop and keep an
always-on Linux server or spare Mac on your private network (Tailscale, WireGuard, or an
SSH-forwarded engine socket under `reaching-a-host`) for heavy builds and parallel forks. Today
managing more than one host waits for multi-user `teams` infrastructure, even though one person
owns every host.

The options:

- Client-side multiplexing in the app and CLI, staying in `later` behind `linux-server-host`
  (recommended). One Mac app, one `ravine` command, one SSH config file and one queue of asks talk
  to all registered personal hosts, showing which host runs each computer. Engine core stays 100%
  single-node (`who-can-call-the-engine-v2`): each host runs an unchanged, independent single-owner
  engine with its own boundary, secrets and record, with zero Kubernetes, zero cloud control plane,
  no cross-host forks, no pooled budget ledger and no secret syncing between hosts. It costs
  per-host secret and budget setup plus handling unreachable hosts cleanly in the app and CLI
  (`host-out-of-reach`).
- Keep solo multi-host scaling bundled inside `teams` (shared hosts, managed rule sets and
  `pooled-budget-ledger`). It costs forcing a solo developer with two machines to wait for
  multi-user host sharing and team billing features.
- Add distributed cluster state or secret replication to the engine core. It costs consensus,
  cross-host failure modes and replication complexity inside the single-node core
  (`who-can-call-the-engine-v2`).

Recommended: take it, staying in `later` behind `linux-server-host` and `reaching-a-host`. It gives
one person several hosts in one app and command while keeping the engine core strictly single-node.

## Protocol model

An agent's part, 10 December 2026. Client-side multiplexing across local and remote SSH-relayed
engines, transport drops, reconnect/resync, idempotent call retries, and explicit offline-host
reporting without degrading local operations are modeled in
`research/2026-12-10-multi-host-and-recipes-tla/` (`MultiHostRelay.tla`: 35,638 generated / 10,786
distinct states, graph depth 42, 32/32 actions covered, 2 planted faults caught, TLC exit 0).
