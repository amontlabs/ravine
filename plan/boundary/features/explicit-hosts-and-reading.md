# Explicit hosts and traffic reading

## The choice

An agent's part, 8 December 2026. You create a computer in `limited` mode with no allowed hosts, or
attach an `ANTHROPIC_API_KEY` secret to a computer in `closed` or `limited` mode.

The options:

- Build it first (recommended). Fix `policy.zig` so `limited` checks the allowlist before anything
  else, remove the hardcoded `model_hosts` list from `managed_net.zig`, and give every host entry
  in the engine, CLI, and Mac app an explicit `Read traffic` toggle (off by default in every mode).
  When you attach a secret, the UI shows what that requires: reading traffic on its host (to swap
  the key), an option to allow that host if the computer is `limited`, or a warning if the network
  is `closed`. It costs updating existing boundary tests that assumed `model_hosts` were always
  read and reachable.
- Leave the MVP behavior as-is and build rules on top. It leaves an allowlist bypass in `limited`
  mode and bakes hardcoded vendor exceptions into the layer that rules and extensions sit on.

Recommended: build it first. Every later boundary feature (holds, presets, and reading maps) stands
on a single, honest host list with no hidden exceptions.

## Protocol model

An agent's part, 8 December 2026. None of the four binary triggers in `guides/engineering.md`
applies to a new TLA+ trial:

1. **Cross-process or cross-machine protocol:** Per-host traffic reading (`read_hosts`) rides inside
   the existing monotonic `policy_epoch`, lease, `control.ApplyPolicy`, and `policy.Registry`
   narrowing/confirmation protocol already verified in TLC (`RavineBoundary` in
   `plan/boundary/features/open-limited-or-closed.md`, 8,832,680 distinct states). No new process
   boundary, message flow, or fencing state is added: `read_host` uses the same non-narrowing epoch
   transition as `allow_host`, `unread_host` uses the same narrowing + `GvKill` transition as
   `revoke_host`, and `policy.Registry.begin` cuts any live connection whose `decide` outcome changes
   (`.pass` ↔ `.read` or → `.refuse`) before confirming the epoch.
2. **Multi-step crash recovery or reconciliation:** None added; crash recovery reuses the durable
   `lease` file carrying `read_hosts` beside `hosts`.
3. **Racing external actors on shared state:** No new racing actor beyond the policy-epoch races
   already verified by `RavineBoundary` and enforced in Zig (`core/invariants.zig`, `sim`,
   `sim-tiny`, `loop-sim`, `policy.zig` model test, and `driver_contract_test.zig`).
4. **Non-trivial temporal liveness:** None added; convergence reuses `Converges` and
   `ForwardsIfNoFault`.
