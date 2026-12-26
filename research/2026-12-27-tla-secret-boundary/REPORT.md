# TLA+ Formal Verification: Secret Handle, Proxy Boundary, Revocation & Rotation Protocol

- **Date:** 2026-12-27
- **Target commit:** `main@b664b26e1`
- **Model checker:** TLC 2.19 (`tla2tools.jar` v1.7.4 via `tools/tla/tlc`, `-workers auto`, deadlock checking ON, coverage ON, zero-dead-actions gate ON)
- **Machine:** Apple Silicon macOS (16 cores, 14564 MB JVM heap)
- **Files:**
  - Passing (fixed) specification: [`SecretBoundary.tla`](SecretBoundary.tla), [`SecretBoundary.cfg`](SecretBoundary.cfg)
  - Real `main@b664b26e1` Zig bug witness: [`SecretBoundaryActualZigBug.tla`](SecretBoundaryActualZigBug.tla), [`SecretBoundaryActualZigBug.cfg`](SecretBoundaryActualZigBug.cfg)
  - Negative leak mutant (host-scoping + inbound redaction disabled): [`SecretBoundaryMutantLeak.tla`](SecretBoundaryMutantLeak.tla), [`SecretBoundaryMutantLeak.cfg`](SecretBoundaryMutantLeak.cfg)

---

## Executive Summary

Exhaustive TLC 2.19 model checking of Ravine's cross-component secret boundary protocol (engine control plane + on-disk lease + helper runner vault/gvproxy supervisor + boundary policy registry/swap/redactor/guard + guest HTTP/WebSocket proxy connections) uncovered a **real, high-severity concurrency & crash-recovery bug in `main@b664b26e1`**:

> **REAL ZIG BUG FOUND (`main@b664b26e1`):** After a boundary policy timeout (`error.TimedOut`) during secret revocation (`detach_secret`/`wipe_secret`), value rotation (`attach_secret` replacement), or host restriction, **`Runner.restartGvproxy()` (`engine/src/helper/runner/managed.zig:1176-1191`) unconditionally re-applies the stale `r.secretList(&list, null, null)` from `r.vault`/`r.secrets` to the boundary and restarts `gvproxy` — ignoring both the on-disk lease (`now.secrets`, where the engine already removed the secret) and the narrower policy already installed at the boundary.**
>
> The same resurrection also occurs if any `applyPolicy` (`managed.zig:1622`) or `attachSecret` for another secret (`managed.zig:1759`) executes before the engine's retry completes.
>
> TLC finds **14-state counterexamples** violating **`NoSubstitutionAfterRevoke`**, **`NoStaleValueAfterRotate`**, and **`NoSubstitutionToUnauthorizedHost`** in **1–2 seconds**.

After fixing the restart/reconciliation rule (`SafeRestartSync = TRUE`), TLC exhaustively verifies the complete finite state space (**1,206,155 states generated, 378,232 distinct states, 1,512,928 temporal-branch states, depth 26, 18s wall time**) with **zero safety violations, zero liveness violations, zero deadlocks, and zero dead actions** across all 20 actions of `Next`.

---

## Real Zig Bug Discovered in `main@b664b26e1`

### Root Cause (Verified Line-by-Line in Zig)

1. **Engine removes the revoked secret from the on-disk lease first**, then sends `detach_secret` / `wipe_secret` to the helper (`engine/src/drivers/helper.zig:3138-3189`):
   - `HelperDriver.detachSecret` calls `unleaseSecret(&l, secret)` + `writeLease(...)`, then calls `askOrGone(..., .{ .detach_secret = ... })`.
   - If the helper returns `.failed`, `HelperDriver` calls `self.cutLifeline(id)` (`GvKill`) to fail closed.
2. **Helper boundary installs the narrower/revoked policy, cuts live connections, and times out waiting for a slow connection to drain**:
   - `Runner.detachSecret` (`engine/src/helper/runner/managed.zig:1807-1812`):
     ```zig
     fn detachSecret(r: *Runner, id: u64) control.Reply {
         if (r.findSecret(id) == null and !r.boundaryHolds(id)) return .ok;
         var list: [lease.secrets_max]net_mod.Secret = undefined;
         r.applySecrets(r.secretList(&list, id, null)) catch |err| return r.boundaryFailed(err);
         _ = r.forget(id);
         return .ok;
     }
     ```
   - `Runner.attachSecret` for rotation / host restriction (`managed.zig:1758-1777`):
     ```zig
     r.applySecrets(r.secretList(&list, a.id, extra)) catch |err| return r.boundaryFailed(err);
     ...
     r.vault.put(&r.attached, a.id, a.value, ...) ...
     slot.wipe();
     slot.* = s;
     ```
   - Inside `Policies.apply` (`engine/src/helper/boundary/relay.zig:446-466`), `self.registry.begin(&next.cfg)` **has already installed `next` (without `s1`, or with rotated `v2`, or with restricted hosts `{"h1"}`) as `shared.policies.current`** and moved `before` into `self.lingering`. When `self.registry.wait(5000)` returns `error.TimedOut`, `applyBoundary` (`managed.zig:1700-1704`) records `r.noteBoundary(list)`, and `r.boundaryFailed(error.TimedOut)` (`managed.zig:1586-1589`) kills `gvproxy` and returns `.failed`.
   - **Crucial gap:** Because `detachSecret` returns early at line 1810 (before `r.forget(id)` at line 1811) and `attachSecret` returns early at line 1759 (before updating `r.vault`/`slot` at lines 1762–1776), **`r.vault` and `r.secrets` STILL hold the revoked secret `s1`, stale value `v1`, or old unrestricted host list `{"h1", "h2"}`!**
3. **Once the cut connection finishes draining, `tickLoop` runs `Runner.restartGvproxy()` (`managed.zig:1176-1191`)**:
   ```zig
   fn restartGvproxy(r: *Runner) void {
       r.net.sweep();
       if (!r.net.gvproxyEnded() or r.network_ended) return;
       if (r.net.lingering() > 0) return;
       const applied = r.helper.applied;
       const held = if (r.boundary_dirty) applied else r.net.in_force;
       const now = lease.read(r.dir()) catch lease.Lease{ .computer = r.opts.computer, .policy = held };
       const target = lease.newer(lease.newer(&applied, &now.policy), &held).*;
       var list: [lease.secrets_max]net_mod.Secret = undefined;
       r.applyBoundary(&target, r.secretList(&list, null, null)) catch return;
       if (r.helper.apply(&target)) r.before = null;
       r.net.startGvproxy(&r.helper.applied, &now.policy);
   }
   ```
   - `r.net.sweep()` clears `lingering` once the cut connection calls `conn.leave()`, so `r.net.lingering() == 0`.
   - `r.net.gvproxyEnded()` is `true` (it was killed on timeout / `cutLifeline`).
   - `restartGvproxy()` reads `now = lease.read(r.dir())` — which **no longer contains the detached secret `s1`** — yet **completely ignores `now.secrets`** and passes `r.secretList(&list, null, null)` (still holding revoked `s1` / stale `v1` / unrestricted `{"h1", "h2"}`) into `r.applyBoundary(&target, ...)`.
   - **`r.applyBoundary` overwrites `shared.policies.current` with the resurrected revoked secret (or stale `v1`, or unrestricted `{"h1", "h2"}`), and `r.net.startGvproxy` brings `gvproxy` back up on a fresh lifeline!**
   - The exact same resurrection also happens if `Runner.applyPolicy` (`managed.zig:1622`) or `Runner.attachSecret` for another secret `s2` (`managed.zig:1759`) executes before the retry of `s1`'s revoke/rotation completes.
   - Existing test `caseDetachBoundaryFailed` (`engine/src/helper/runner/runner_test.zig:1854-1884`) missed this because it neither runs `gvproxy` (`run.startIn`, not `run.startGvproxyIn`) nor triggers `restartGvproxy` / `applyPolicy` after `TimedOut`.

### Exact TLC Counterexamples (`SecretBoundaryActualZigBug.tla`, `SafeRestartSync = FALSE`)

#### 1. Stale Secret Value Resurrection (`NoStaleValueAfterRotate` violated — 14 states, 2s, 194,413 states generated / 68,533 distinct)

```text
State 1:  Init (no secrets attached, gvUp = TRUE)
State 2:  HostAttach("s1")            -> engVal[s1]=1, engHosts[s1]={"h1","h2"}, leaseHas[s1]=TRUE
State 3:  HostFork                    -> forked=TRUE (forkHasSecret=FALSE)
State 4:  BoundaryBeginApply          -> bVal[s1]=1, bHosts[s1]={"h1","h2"}, bApplying=TRUE
State 5:  BoundaryFinishApply         -> hVaultVal[s1]=1, guestHandles={"hnd1"}, pendingOp="none"
State 6:  HostRotate("s1")            -> engVal[s1]=2, engRotated[s1]=TRUE, pendingOp="rotate"
State 7:  GuestOpen(ws, h1, s1)       -> active WS connection on h1
State 8:  BoundaryBeginApply          -> bVal[s1]=2, bRotatedEver[s1]=TRUE, conn.st="cut", draining=TRUE
State 9:  BoundaryApplyTimeout        -> bApplying=FALSE, bLingering=TRUE, gvUp=FALSE (hVaultVal[s1] STILL 1!)
State 10: ConnDrainLeave              -> conn="idle", draining=FALSE, bLingering=FALSE
State 11: HelperRestartGvproxy        -> [managed.zig:1188] bVal[s1] ROLLED BACK 2 -> 1, gvUp=TRUE!
State 12: GuestOpen(http, h1, s1)     -> guest opens new HTTP request with handle "hnd1"
State 13: BoundaryAdmitAndSwap        -> conn.subVal = 1 (STALE v1!)
State 14: BoundarySendUpstream        -> badStaleRotSub = TRUE -> INVARIANT NoStaleValueAfterRotate VIOLATED!
```

#### 2. Revoked Secret Resurrection (`NoSubstitutionAfterRevoke` violated — 14 states, 1s, 264,465 states generated / 92,650 distinct)

```text
State 1..4:  Init -> HostAttach("s1") -> BoundaryBeginApply -> BoundaryFinishApply (s1=1 everywhere)
State 5:     HostRevoke("s1")         -> engVal[s1]=0, engRevoked[s1]=TRUE, leaseHas[s1]=FALSE (unleaseSecret)
State 6..7:  GuestOpen(s1) -> BoundaryAdmitAndSwap (conn holds s1=1)
State 8:     BoundaryBeginApply       -> bVal[s1]=0, bRevokedEver[s1]=TRUE, conn.st="cut", draining=TRUE
State 9:     BoundaryApplyTimeout     -> bLingering=TRUE, gvUp=FALSE (r.forget(s1) skipped -> hVaultVal[s1]=1!)
State 10:    ConnDrainLeave           -> draining=FALSE, bLingering=FALSE
State 11:    HelperRestartGvproxy     -> [managed.zig:1188] ignores leaseHas[s1]=FALSE, sets bVal[s1]=1, gvUp=TRUE!
State 12..14: GuestOpen(s1) -> BoundaryAdmitAndSwap -> BoundarySendUpstream -> badRevokeSub=TRUE -> VIOLATED!
```

#### 3. Restricted Host Resurrection (`NoSubstitutionToUnauthorizedHost` violated — 14 states, 0s, 197,344 states generated / 70,516 distinct)

Identical 14-state trace with `HostRestrict` (`{"h1", "h2"} -> {"h1"}`): after `BoundaryApplyTimeout` + `ConnDrainLeave`, `HelperRestartGvproxy` rolls `bHosts["s1"]` back to `{"h1", "h2"}` and restarts `gvproxy`; a subsequent guest request to `"h2"` substitutes `s1` to the revoked host `"h2"`.

### Recommended Zig Fix

1. In `Runner.detachSecret` (`managed.zig:1807-1812`), on `error.TimedOut` (where the boundary has **already** installed the configuration without `id` and only cut-connection drain timed out), immediately wipe the secret from `r.vault`/`r.secrets`/`r.attached` (`r.forget(id)`) while keeping a small `pending_detach_ids` set (or relying on `r.net.lingering() > 0`) so retries still wait for `lingering == 0` before returning `.ok` — ensuring `r.secretList` can **never** resurrect a detached secret.
2. In `Runner.attachSecret` (`managed.zig:1731-1777`), on `error.TimedOut` during an in-place replacement (value rotation or host restriction), update `r.vault` and `slot` to the already-installed boundary value/hosts (never leaving stale `v1` or old hosts in `r.secrets`/`r.vault`), while still returning `.failed` until `lingering` drains.
3. In `Runner.restartGvproxy` (`managed.zig:1176-1191`), reconcile `r.attached`/`r.vault`/`r.secrets` against `now` (`lease.read(r.dir())`) via `r.vault.retain(&now)` before calling `r.secretList`, matching how `now.policy` is already reconciled via `lease.newer(...)`.

### Secondary Zig Observation (`relay.zig:486-491`)

In `Policies.sweep()` (`engine/src/helper/boundary/relay.zig:486-491`):
- If `apply(P2)` (detaching `s1`) hits `error.TimedOut` because connection `C_a` (holding `s1`) is slow, and another connection `C_b` (to a different host holding only `s2`, **not** cut by `P2`) keeps `P1.refs > 1`, then after `C_a` drains, `sweep()` only releases policies with `refs == 1` (`publish`/`dropUnheld`) and **does not call `P1.wipeDetached(&current.cfg)`** once `registry.cutting == 0`. Thus `s1`'s bytes remain in `P1.cfg.secrets` / `P1.host_sets` until either `C_b` closes or a subsequent `Policies.apply()` succeeds. Calling `wipeDetached` in `sweep()` whenever `registry.counts().cut == 0` closes that lingering-RAM window.

### Scope Note on Cross-Host Server-Side Reflection

By explicit design (`engine/src/helper/boundary/boundary.zig:5`, `relay.zig:4627`), each host's inbound redactor (`HostSet`) searches replies from `host` for the secrets allowed to go to `host`. Cross-host 302 redirects from an authorized host `h1` to an unauthorized host `hBad` **are** protected on both vectors: (a) secrets reflected in `h1`'s `302 Location:` header (raw or URL/JSON/base64-encoded) are redacted in-place by `escaped.redactAll` (`relay.zig:4634`) before delivery to the guest, and (b) when the guest follows the redirect to `hBad` presenting the opaque handle, `swap.zig:254` (`hostAllowed`) refuses to substitute it (and `http1.zig:535` rejects mismatched `Host:` headers on the `h1` connection). Out-of-band server-to-server collusion where an authorized host forwards a secret to a separate, unassociated host that later echoes it to the guest is outside the per-host redaction boundary by design.

---

## Passing Verification Results (`SecretBoundary.tla`)

Command:
```bash
tools/tla/tlc research/2026-12-27-tla-secret-boundary/SecretBoundary.tla
```

| Metric | Result |
|---|---|
| Exit status | **0 (PASS — all TLC + zero-dead-actions gates passed)** |
| Constants | `MaxOps = 4, MaxReqs = 2, MaxFaults = 1`, all 6 protocol switches `TRUE` |
| States generated | **1,206,155** |
| Distinct states | **378,232** |
| Temporal-checking product states | **1,512,928** (4 branches) |
| Complete state graph depth | **26** |
| Wall time | **18s** (19s total wrapper duration, 16 workers) |
| Safety invariants (8/8 passed) | `TypeOK`, `NoRawSecretInGuestView`, `NoSubstitutionToUnauthorizedHost`, `NoSubstitutionAfterRevoke`, `NoCrossHostRedirectLeak`, `NoStaleValueAfterRotate`, `FailClosedOnBoundaryError`, `ForkNeverInheritsSecrets` |
| Temporal properties (3/3 passed) | `OperationsConverge`, `RevocationConverges`, `NoFaultProgress` |
| Deadlocks | **0** (deadlock checking enabled) |
| Dead actions | **0 / 20** (every action of `Next` fired) |

### Action Coverage (Zero Dead Actions Confirmed)

| Action | Distinct : Total | Action | Distinct : Total |
|---|---:|---|---:|
| `Init` | 1 : 1 | `HelperRestartGvproxy` | 347 : 638 |
| `HostAttach` | 2,182 : 29,632 | `GuestOpen` | 60,325 : 68,094 |
| `HostRotate` | 2,572 : 39,073 | `BoundaryAdmitAndSwap` | 65,921 : 69,485 |
| `HostRestrict` | 1,717 : 21,391 | `BoundarySendUpstream` | 67,307 : 69,136 |
| `HostRevoke` | 4,114 : 53,034 | `UpstreamRespondAndRedact` | 64,487 : 69,136 |
| `HostFork` | 4 : 128,022 | `GuestFollowRedirect` | 4,649 : 14,304 |
| `HostStop` | 502 : 173,886 | `BoundaryDecodeError` | 33,251 : 36,018 |
| `BoundaryBeginApply` | 31,595 : 133,877 | `GuestCloseConn` | 1,061 : 130,570 |
| `BoundaryFinishApply` | 13,566 : 124,081 | `ForkGuestRequest` | 18,169 : 26,929 |
| `BoundaryApplyTimeout` | 5,824 : 6,299 | `Done` | 0 : 1,296 |
| `ConnDrainLeave` | 638 : 24,902 | | |

---

## Negative Mutant & Planted-Fault Matrix

Every safety invariant and the no-fault temporal progress witness was confirmed non-vacuous by running TLC (`--fault-run`) with targeted faults:

| Mutant / Probe | Flag Disabled | Violation Caught by TLC | Depth | States Generated / Distinct | Time |
|---|---|---|---:|---:|---:|
| `SecretBoundaryActualZigBug.tla` *(real bug)* | `SafeRestartSync = FALSE` | `NoStaleValueAfterRotate` | 14 | 194,413 / 68,533 | 2s |
| Real bug (revoke check) | `SafeRestartSync = FALSE` | `NoSubstitutionAfterRevoke` | 14 | 264,465 / 92,650 | 1s |
| Real bug (restrict check) | `SafeRestartSync = FALSE` | `NoSubstitutionToUnauthorizedHost` | 14 | 197,344 / 70,516 | 0s |
| `SecretBoundaryMutantLeak.tla` | `EnforceHostScope = FALSE`, `EnforceInboundRedact = FALSE` | `FailClosedOnBoundaryError` | 7 | 5,106 / 2,742 | 0s |
| Host-scope mutant | `EnforceHostScope = FALSE` | `NoCrossHostRedirectLeak` | 11 | 121,715 / 46,468 | 0s |
| Inbound-redaction mutant | `EnforceInboundRedact = FALSE` | `NoRawSecretInGuestView` | 8 | 9,502 / 4,414 | 0s |
| No-cut-on-narrow mutant | `CutOnNarrow = FALSE` | `NoSubstitutionAfterRevoke` | 9 | 30,686 / 12,081 | 0s |
| Fork-inheritance mutant | `FreshFork = FALSE` | `ForkNeverInheritsSecrets` | 3 | 381 / 366 | 0s |
| Progress-witness fault (`guides/protocol-models.md` #6) | `AllowAuthorized = FALSE` | `NoFaultProgress` (temporal) | 13 | 481,480 / 166,792 | 3s |

---

## Protocol-to-Zig Mapping Table

| TLA+ Property / Fault | Zig Implementation | Zig Verification / Needed Check |
|---|---|---|
| `NoRawSecretInGuestView` | `engine/src/helper/boundary/redact.zig`, `escaped.zig`, `guard.zig`, `relay.zig:4634-4780`, `managed.zig:1780` (`syncEnv`) | `relay.zig` redaction & WS tests, `test/wave3d_test.zig`, `test/wave5f_test.zig`, `test/track5_ported_test.zig` |
| `NoSubstitutionToUnauthorizedHost` | `engine/src/helper/boundary/swap.zig:254` (`hostAllowed`), `http1.zig:535` (`checkHost`) | `swap.zig` tests + **new regression test needed** in `runner_test.zig` for `restartGvproxy` after host-restriction `TimedOut` |
| `NoSubstitutionAfterRevoke` | `policy.zig:313-367` (`gives`, `stillAllows`), `relay.zig:446-475` (`Policies.apply`), `managed.zig:1807`, `helper.zig:3138` | `policy.zig` `registryModel` + **new regression test needed** in `runner_test.zig` for `detachSecret` `TimedOut` + `restartGvproxy` / `applyPolicy` |
| `NoCrossHostRedirectLeak` | `relay.zig:4634` (`escaped.redactAll` on response head/Location), `swap.zig:254` (`hostAllowed`), `http1.zig:535,575` | `test/track5_ported_test.zig:223` + `swap.zig` unauthorized-host test |
| `NoStaleValueAfterRotate` | `policy.zig:285-309` (`digestOf` over value/placeholder/places), `managed.zig:1731` | `relay.zig` rotation cut test + **new regression test needed** in `runner_test.zig` for `attachSecret` rotation `TimedOut` + `restartGvproxy` |
| `FailClosedOnBoundaryError` | `guard.zig:259-340`, `relay.zig:4640-4890` (`HostFrames`, `relayCompressed`), `managed.zig:1179,1587` (`lingering > 0`, `killGvproxy`) | `guard.zig` tests, `runner_test.zig` timeout tests + `Policies.sweep()` `wipeDetached` improvement |
| `ForkNeverInheritsSecrets` | `engine/src/core/core.zig:2257-2375` (`fork_policy`), `swap.zig:253` (`secret.computer == ctx.computer`) | `engine/src/core/invariants.zig`, `swap.zig` `other_computer` test |
| `OperationsConverge`, `RevocationConverges`, `NoFaultProgress` | `engine/src/loop/`, `engine/src/drivers/helper.zig`, `managed.zig` retry & `tickLoop` | `loop_sim.zig`, `runner_test.zig` |
