--------------------------- MODULE SecretBoundary ---------------------------
(***************************************************************************)
(* Formal TLA+ protocol model of Ravine's Secret Handle, Proxy Boundary,   *)
(* Revocation, Rotation, Redirect Scoping, and Fail-Closed Teardown.       *)
(*                                                                         *)
(* Grounded in `main@b664b26e1`:                                           *)
(*   - `engine/src/helper/boundary/policy.zig` (Registry, stillAllows,     *)
(*     digestOf, gives, begin, wait, leave, gate, requestOn)               *)
(*   - `engine/src/helper/boundary/swap.zig` (hostAllowed, computer        *)
(*     ownership, declared places, opaque placeholder passthrough)         *)
(*   - `engine/src/helper/boundary/redact.zig`, `guard.zig`, `escaped.zig` *)
(*     (streaming redaction, header/Location redaction, compressed cut)    *)
(*   - `engine/src/helper/boundary/relay.zig` (Policies.apply,             *)
(*     Applied.wipeDetached, Exchange.one, relayReply, relayUpgraded)      *)
(*   - `engine/src/helper/runner/managed.zig` (Runner.attachSecret,        *)
(*     Runner.detachSecret, Runner.restartGvproxy, Runner.stop)            *)
(*   - `engine/src/drivers/helper.zig` (HelperDriver.detachSecret,         *)
(*     unleaseSecret, cutLifeline)                                         *)
(*   - `engine/src/core/core.zig` (attach/detach/delete/fork_policy)       *)
(*                                                                         *)
(* Actors & explicit cross-component state:                                *)
(*   - Engine / Host control plane (authoritative secret values, allowed   *)
(*     host sets, on-disk lease file, pending secret operations)           *)
(*   - Helper runner (`r.vault`, `r.secrets`, `gvproxy` supervisor)        *)
(*   - Boundary proxy (`shared.policies.current`, `lingering`, `Registry`  *)
(*     waiting for cut connections to drain)                               *)
(*   - Guest on main computer and forked computer (hostile: presents any   *)
(*     opaque handle to any host over HTTP or WebSocket, follows 302s)     *)
(*   - Upstream hosts (clean, plain/encoded/compressed reflection,         *)
(*     cross-host 302 redirects with or without secret reflection)         *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  MaxOps,               \* bound on host-side lifecycle operations
  MaxReqs,              \* bound on guest proxy requests
  MaxFaults,            \* bound on boundary timeouts and decode/framing errors
  \* Protocol switches: all TRUE in the verified/fixed spec; FALSE plants faults
  \* or reproduces the real `main@b664b26e1` runner/boundary bug.
  SafeRestartSync,      \* TRUE: restartGvproxy reconciles vault with lease/boundary
                        \* FALSE: actual `managed.zig:1188` pushing stale secretList
  EnforceHostScope,     \* TRUE: swap.zig checks hostAllowed(secret.hosts, host)
  EnforceInboundRedact, \* TRUE: redact/guard redacts plain/encoded & cuts compressed
  CutOnNarrow,          \* TRUE: policy.zig cuts live conns incompatible with new policy
  FreshFork,            \* TRUE: core.zig fork_policy inherits zero secrets
  AllowAuthorized       \* TRUE: authorized clean requests succeed (progress witness)

Secrets   == {"s1", "s2"}
AuthHosts == {"h1", "h2"}
BadHost   == "hBad"
Hosts     == AuthHosts \cup {BadHost}
Handles   == {"hnd1", "hnd2"}
Vals      == 0..2              \* 0 = absent/wiped, 1 = initial v1, 2 = rotated v2
Protos    == {"http", "ws"}
OpsKind   == {"none", "attach", "rotate", "restrict", "revoke"}
RespKinds == {"clean", "reflect_plain", "reflect_enc", "reflect_comp",
              "redirect_clean", "redirect_reflect"}
ConnStates == {"idle", "open", "swapped", "sent", "redirect_pending",
               "completed", "cut", "cut_failclosed", "refused"}
LiveStates == {"open", "swapped", "sent", "redirect_pending"}

HandleOf(s) == IF s = "s1" THEN "hnd1" ELSE "hnd2"
InitHosts(s) == IF s = "s1" THEN {"h1", "h2"} ELSE {"h1"}

IdleConn ==
  [st           |-> "idle",
   proto        |-> "http",
   host         |-> "h1",
   sec          |-> "s1",
   heldVal      |-> 0,
   subVal       |-> 0,
   respKind     |-> "clean",
   fromRedirect |-> FALSE]

Conns ==
  [st           : ConnStates,
   proto        : Protos,
   host         : Hosts,
   sec          : Secrets,
   heldVal      : Vals,
   subVal       : Vals,
   respKind     : RespKinds,
   fromRedirect : BOOLEAN]

VARIABLES
  \* Engine / Host state
  stopped,          \* main computer stopped (endNetwork + vault wiped)
  forked,           \* forked computer exists
  forkHasSecret,    \* whether fork inherited parent secret (always FALSE if FreshFork)
  engVal,           \* [Secrets -> Vals]: engine authoritative value
  engHosts,         \* [Secrets -> SUBSET AuthHosts]: engine authoritative allowed hosts
  engRevoked,       \* [Secrets -> BOOLEAN]: secret was revoked by host
  engRotated,       \* [Secrets -> BOOLEAN]: secret was rotated v1 -> v2 by host
  engRestricted,    \* [Secrets -> BOOLEAN]: s1 had h2 removed by host
  leaseHas,         \* [Secrets -> BOOLEAN]: on-disk lease file attachment flag
  pendingOp,        \* OpsKind: in-flight engine -> helper secret command
  pendingSec,       \* Secrets: target secret of pendingOp
  \* Helper runner state (`managed.zig`)
  hVaultVal,        \* [Secrets -> Vals]: helper vault value (`r.vault`)
  hVaultHosts,      \* [Secrets -> SUBSET AuthHosts]: helper secret hosts (`r.secrets`)
  guestHandles,     \* SUBSET Handles: opaque handles served on `env` socket (`syncEnv`)
  gvUp,             \* BOOLEAN: gvproxy running
  \* Boundary state (`relay.zig`, `policy.zig`)
  bVal,             \* [Secrets -> Vals]: `shared.policies.current` values
  bHosts,           \* [Secrets -> SUBSET AuthHosts]: `shared.policies.current` hosts
  bApplying,        \* BOOLEAN: `Policies.apply` waiting in `registry.wait()`
  bLingering,       \* BOOLEAN: older policy still in `policies.lingering` after timeout
  draining,         \* BOOLEAN: cut connection still draining before `registry.leave()`
  bRevokedEver,     \* [Secrets -> BOOLEAN]: boundary already applied a revoke for s
  bRotatedEver,     \* [Secrets -> BOOLEAN]: boundary already applied v2 rotation for s
  bRestrictedEver,  \* [Secrets -> BOOLEAN]: boundary already removed h2 for s
  \* Active guest proxy connection on main computer
  conn,             \* Conns
  \* Security observation latches (all FALSE in every valid trace)
  guestSawRaw,      \* guest observed raw or encoded secret value
  badUnauthSub,     \* raw secret substituted to an unauthorized host or forked computer
  badRevokeSub,     \* raw secret substituted after revocation reached boundary
  badStaleRotSub,   \* stale v1 substituted after rotation to v2 reached boundary
  badRedirectSub,   \* raw secret substituted on cross-host redirect follow
  badFailOpen,      \* boundary error/compressed reflection failed open instead of cut
  \* Bounds & progress counters
  ops,              \* host lifecycle operations issued
  reqs,             \* guest proxy requests opened
  faults,           \* apply timeouts and boundary decode/framing errors
  policyCuts        \* live connections cut by a concurrent policy change

engVars     == <<stopped, forked, forkHasSecret, engVal, engHosts, engRevoked,
                 engRotated, engRestricted, leaseHas, pendingOp, pendingSec>>
helperVars  == <<hVaultVal, hVaultHosts, guestHandles, gvUp>>
boundVars   == <<bVal, bHosts, bApplying, bLingering, draining,
                 bRevokedEver, bRotatedEver, bRestrictedEver>>
latchVars   == <<guestSawRaw, badUnauthSub, badRevokeSub, badStaleRotSub,
                 badRedirectSub, badFailOpen>>
countVars   == <<ops, reqs, faults, policyCuts>>
vars        == <<engVars, helperVars, boundVars, conn, latchVars, countVars>>

\* Whether a live connection on `conn` is incompatible with candidate boundary (nVal, nHosts),
\* mirroring `policy.stillAllows` (`policy.zig:342-367`).
ConnIncompatible(c, nVal, nHosts) ==
  /\ c.st \in LiveStates
  /\ \/ (c.heldVal # 0 /\ (nVal[c.sec] # c.heldVal \/ c.host \notin nHosts[c.sec]))
     \/ (c.heldVal = 0 /\ c.host \in AuthHosts /\
           \E s \in Secrets : nVal[s] # 0 /\ c.host \in nHosts[s])

Init ==
  /\ stopped         = FALSE
  /\ forked          = FALSE
  /\ forkHasSecret   = FALSE
  /\ engVal          = [s \in Secrets |-> 0]
  /\ engHosts        = [s \in Secrets |-> {}]
  /\ engRevoked      = [s \in Secrets |-> FALSE]
  /\ engRotated      = [s \in Secrets |-> FALSE]
  /\ engRestricted   = [s \in Secrets |-> FALSE]
  /\ leaseHas        = [s \in Secrets |-> FALSE]
  /\ pendingOp       = "none"
  /\ pendingSec      = "s1"
  /\ hVaultVal       = [s \in Secrets |-> 0]
  /\ hVaultHosts     = [s \in Secrets |-> {}]
  /\ guestHandles    = {}
  /\ gvUp            = TRUE
  /\ bVal            = [s \in Secrets |-> 0]
  /\ bHosts          = [s \in Secrets |-> {}]
  /\ bApplying       = FALSE
  /\ bLingering      = FALSE
  /\ draining        = FALSE
  /\ bRevokedEver    = [s \in Secrets |-> FALSE]
  /\ bRotatedEver    = [s \in Secrets |-> FALSE]
  /\ bRestrictedEver = [s \in Secrets |-> FALSE]
  /\ conn            = IdleConn
  /\ guestSawRaw     = FALSE
  /\ badUnauthSub    = FALSE
  /\ badRevokeSub    = FALSE
  /\ badStaleRotSub  = FALSE
  /\ badRedirectSub  = FALSE
  /\ badFailOpen     = FALSE
  /\ ops             = 0
  /\ reqs            = 0
  /\ faults          = 0
  /\ policyCuts      = 0

\* ---- Host / Engine Lifecycle Operations -----------------------------------------------------

\* Host attaches a new secret `s` (v1) with its allowed host set and updates the lease.
HostAttach(s) ==
  /\ ~stopped /\ pendingOp = "none" /\ ops < MaxOps
  /\ engVal[s] = 0 /\ ~engRevoked[s]
  /\ engVal'     = [engVal EXCEPT ![s] = 1]
  /\ engHosts'   = [engHosts EXCEPT ![s] = InitHosts(s)]
  /\ leaseHas'   = [leaseHas EXCEPT ![s] = TRUE]
  /\ pendingOp'  = "attach"
  /\ pendingSec' = s
  /\ ops'        = ops + 1
  /\ UNCHANGED <<stopped, forked, forkHasSecret, engRevoked, engRotated, engRestricted,
                 helperVars, boundVars, conn, latchVars, reqs, faults, policyCuts>>
HostAttachAny == \E s \in Secrets : HostAttach(s)

\* Host rotates an attached secret's value from v1 to v2 (`attach_secret` replacement).
HostRotate(s) ==
  /\ ~stopped /\ pendingOp = "none" /\ ops < MaxOps
  /\ engVal[s] = 1 /\ ~engRotated[s]
  /\ engVal'     = [engVal EXCEPT ![s] = 2]
  /\ engRotated' = [engRotated EXCEPT ![s] = TRUE]
  /\ pendingOp'  = "rotate"
  /\ pendingSec' = s
  /\ ops'        = ops + 1
  /\ UNCHANGED <<stopped, forked, forkHasSecret, engHosts, engRevoked, engRestricted,
                 leaseHas, helperVars, boundVars, conn, latchVars, reqs, faults, policyCuts>>
HostRotateAny == \E s \in Secrets : HostRotate(s)

\* Host restricts s1's allowed hosts from {"h1", "h2"} down to {"h1"}.
HostRestrict ==
  /\ ~stopped /\ pendingOp = "none" /\ ops < MaxOps
  /\ engVal["s1"] # 0 /\ "h2" \in engHosts["s1"] /\ ~engRestricted["s1"]
  /\ engHosts'      = [engHosts EXCEPT !["s1"] = {"h1"}]
  /\ engRestricted' = [engRestricted EXCEPT !["s1"] = TRUE]
  /\ pendingOp'     = "restrict"
  /\ pendingSec'    = "s1"
  /\ ops'           = ops + 1
  /\ UNCHANGED <<stopped, forked, forkHasSecret, engVal, engRevoked, engRotated,
                 leaseHas, helperVars, boundVars, conn, latchVars, reqs, faults, policyCuts>>

\* Host revokes/detaches secret `s`: removes it from engine state AND on-disk lease first
\* (`HelperDriver.detachSecret` calls `unleaseSecret` before asking helper).
HostRevoke(s) ==
  /\ ~stopped /\ pendingOp = "none" /\ ops < MaxOps
  /\ engVal[s] # 0
  /\ engVal'     = [engVal EXCEPT ![s] = 0]
  /\ engHosts'   = [engHosts EXCEPT ![s] = {}]
  /\ engRevoked' = [engRevoked EXCEPT ![s] = TRUE]
  /\ leaseHas'   = [leaseHas EXCEPT ![s] = FALSE]
  /\ pendingOp'  = "revoke"
  /\ pendingSec' = s
  /\ ops'        = ops + 1
  /\ UNCHANGED <<stopped, forked, forkHasSecret, engRotated, engRestricted,
                 helperVars, boundVars, conn, latchVars, reqs, faults, policyCuts>>
HostRevokeAny == \E s \in Secrets : HostRevoke(s)

\* Host forks the computer (`core.zig:fork_policy`): fresh fork inherits zero secrets.
HostFork ==
  /\ ~stopped /\ ~forked /\ ops < MaxOps
  /\ forked'        = TRUE
  /\ forkHasSecret' = IF FreshFork THEN FALSE ELSE (engVal["s1"] # 0 \/ engVal["s2"] # 0)
  /\ ops'           = ops + 1
  /\ UNCHANGED <<stopped, engVal, engHosts, engRevoked, engRotated, engRestricted,
                 leaseHas, pendingOp, pendingSec, helperVars, boundVars, conn,
                 latchVars, reqs, faults, policyCuts>>

\* Host stops the computer (`Runner.stop` / `endNetwork` / `deinit`): fail-closed teardown
\* ends network, cuts active connections, and wipes vault and boundary secrets.
HostStop ==
  /\ ~stopped /\ ops < MaxOps
  /\ stopped'      = TRUE
  /\ pendingOp'    = "none"
  /\ hVaultVal'    = [s \in Secrets |-> 0]
  /\ hVaultHosts'  = [s \in Secrets |-> {}]
  /\ guestHandles' = {}
  /\ gvUp'         = FALSE
  /\ bVal'         = [s \in Secrets |-> 0]
  /\ bHosts'       = [s \in Secrets |-> {}]
  /\ bApplying'    = FALSE
  /\ bLingering'   = FALSE
  /\ draining'     = FALSE
  /\ conn'         = IdleConn
  /\ ops'          = ops + 1
  /\ UNCHANGED <<forked, forkHasSecret, engVal, engHosts, engRevoked, engRotated,
                 engRestricted, leaseHas, pendingSec, bRevokedEver, bRotatedEver,
                 bRestrictedEver, latchVars, reqs, faults, policyCuts>>

\* ---- Boundary Policy Apply & Helper Teardown / Restart --------------------------------------

\* Step 1 of `Policies.apply` (`relay.zig:446`, `policy.zig:948`): installs the new policy in
\* `shared.policies.current`, cuts incompatible live connections, and enters `registry.wait()`.
BoundaryBeginApply ==
  /\ ~stopped /\ pendingOp # "none" /\ ~bApplying
  /\ LET s      == pendingSec
         nVal   == [bVal EXCEPT ![s] = engVal[s]]
         nHosts == [bHosts EXCEPT ![s] = engHosts[s]]
         cuts   == CutOnNarrow /\ ConnIncompatible(conn, nVal, nHosts)
     IN /\ bVal'            = nVal
        /\ bHosts'          = nHosts
        /\ bApplying'       = TRUE
        /\ bRevokedEver'    = IF pendingOp = "revoke"
                              THEN [bRevokedEver EXCEPT ![s] = TRUE] ELSE bRevokedEver
        /\ bRotatedEver'    = IF pendingOp = "rotate"
                              THEN [bRotatedEver EXCEPT ![s] = TRUE] ELSE bRotatedEver
        /\ bRestrictedEver' = IF pendingOp = "restrict"
                              THEN [bRestrictedEver EXCEPT ![s] = TRUE] ELSE bRestrictedEver
        /\ IF cuts
           THEN /\ conn'       = [conn EXCEPT !.st = "cut"]
                /\ draining'   = TRUE
                /\ policyCuts' = policyCuts + 1
           ELSE UNCHANGED <<conn, draining, policyCuts>>
  /\ UNCHANGED <<engVars, helperVars, bLingering, latchVars, ops, reqs, faults>>

\* Step 2 of `Policies.apply` (`relay.zig:464-475` + `managed.zig:1762-1812`):
\* once every cut connection has left (`~draining`), wipes detached policy values, updates
\* helper `r.vault` / `r.secrets` / `syncEnv`, and acknowledges the engine operation.
BoundaryFinishApply ==
  /\ ~stopped /\ bApplying /\ ~draining
  /\ LET s == pendingSec
     IN /\ hVaultVal'    = [hVaultVal EXCEPT ![s] = engVal[s]]
        /\ hVaultHosts'  = [hVaultHosts EXCEPT ![s] = engHosts[s]]
        /\ guestHandles' = IF engVal[s] # 0
                           THEN guestHandles \cup {HandleOf(s)}
                           ELSE guestHandles \ {HandleOf(s)}
  /\ bApplying'  = FALSE
  /\ bLingering' = FALSE
  /\ pendingOp'  = "none"
  /\ UNCHANGED <<stopped, forked, forkHasSecret, engVal, engHosts, engRevoked,
                 engRotated, engRestricted, leaseHas, pendingSec, gvUp,
                 bVal, bHosts, draining, bRevokedEver, bRotatedEver, bRestrictedEver,
                 conn, latchVars, countVars>>

\* Fault: `registry.wait(5000)` returns `error.TimedOut` while a cut connection is still
\* draining (`relay.zig:462-466`, `managed.zig:1586-1589, 1759, 1810`, `helper.zig:3162`).
\* The new boundary policy stays in force, old policy lingers, `gvproxy` is killed, and the
\* helper returns `.failed` WITHOUT yet updating `r.vault` / `r.secrets` (engine will retry).
BoundaryApplyTimeout ==
  /\ ~stopped /\ bApplying /\ draining /\ faults < MaxFaults
  /\ bApplying'  = FALSE
  /\ bLingering' = TRUE
  /\ gvUp'       = FALSE
  /\ faults'     = faults + 1
  /\ UNCHANGED <<engVars, hVaultVal, hVaultHosts, guestHandles,
                 bVal, bHosts, draining, bRevokedEver, bRotatedEver, bRestrictedEver,
                 conn, latchVars, ops, reqs, policyCuts>>

\* Cut connection finishes closing sockets, wiping buffers, and calling `registry.leave()`.
\* If an apply had timed out and is no longer waiting, `sweep()` clears `bLingering`.
ConnDrainLeave ==
  /\ draining
  /\ draining'   = FALSE
  /\ conn'       = IF conn.st = "cut" THEN IdleConn ELSE conn
  /\ bLingering' = IF ~bApplying THEN FALSE ELSE bLingering
  /\ UNCHANGED <<engVars, helperVars, bVal, bHosts, bApplying,
                 bRevokedEver, bRotatedEver, bRestrictedEver, latchVars, countVars>>

\* `Runner.tick()` -> `Runner.restartGvproxy()` (`managed.zig:1176-1191`):
\* once gvproxy is down and lingering cut connections have drained, restarts gvproxy.
\*   - SafeRestartSync = TRUE (fixed): reconciles `r.vault`/`r.secrets` against the on-disk
\*     `lease` and boundary's in-force narrowing, never resurrecting revoked/stale secrets.
\*   - SafeRestartSync = FALSE (actual `main@b664b26e1` Zig code at `managed.zig:1188`):
\*     unconditionally calls `r.applyBoundary(&target, r.secretList(&list, null, null))`,
\*     pushing stale `hVaultVal`/`hVaultHosts` back into the boundary before starting gvproxy!
HelperRestartGvproxy ==
  /\ ~stopped /\ ~gvUp /\ ~draining /\ ~bLingering /\ ~bApplying
  /\ gvUp' = TRUE
  /\ IF SafeRestartSync
     THEN /\ hVaultVal'    = [s \in Secrets |-> IF leaseHas[s] THEN bVal[s] ELSE 0]
          /\ hVaultHosts'  = [s \in Secrets |-> IF leaseHas[s] THEN bHosts[s] ELSE {}]
          /\ guestHandles' = {HandleOf(s) : s \in {x \in Secrets : leaseHas[x] /\ bVal[x] # 0}}
          /\ UNCHANGED <<bVal, bHosts>>
     ELSE /\ bVal'   = hVaultVal
          /\ bHosts' = hVaultHosts
          /\ UNCHANGED <<hVaultVal, hVaultHosts, guestHandles>>
  /\ UNCHANGED <<engVars, bApplying, bLingering, draining,
                 bRevokedEver, bRotatedEver, bRestrictedEver, conn, latchVars, countVars>>

\* ---- Guest & Proxy Boundary Data-Plane Operations -------------------------------------------

\* Main guest opens an outbound HTTP or WebSocket request presenting opaque handle `HandleOf(s)`
\* to any host (authorized, unauthorized, or BadHost) with a response scenario.
GuestOpen(proto, host, sec, respKind) ==
  /\ ~stopped /\ gvUp /\ conn.st = "idle" /\ reqs < MaxReqs
  /\ (proto = "ws" => respKind \in {"clean", "reflect_plain", "reflect_comp"})
  /\ conn' = [st           |-> "open",
              proto        |-> proto,
              host         |-> host,
              sec          |-> sec,
              heldVal      |-> 0,
              subVal       |-> 0,
              respKind     |-> respKind,
              fromRedirect |-> FALSE]
  /\ reqs' = reqs + 1
  /\ UNCHANGED <<engVars, helperVars, boundVars, latchVars, ops, faults, policyCuts>>

GuestOpenAny ==
  \E proto \in Protos, host \in Hosts, sec \in Secrets, rk \in RespKinds :
    GuestOpen(proto, host, sec, rk)

\* Boundary admits the connection (`registry.enter`, `http1.Request.parse`) and runs `swap.swap`
\* (`swap.zig:240-360`), checking `hostAllowed(secret.hosts, host)` unless mutant disables it.
BoundaryAdmitAndSwap ==
  /\ ~stopped /\ conn.st = "open"
  /\ LET s          == conn.sec
         h          == conn.host
         hasVal     == bVal[s] # 0
         hostOk     == h \in bHosts[s]
         wouldSwap  == IF EnforceHostScope THEN (hasVal /\ hostOk) ELSE hasVal
         sub        == IF wouldSwap THEN bVal[s] ELSE 0
         held       == IF (hasVal /\ hostOk) THEN bVal[s] ELSE 0
     IN IF ~AllowAuthorized /\ faults = 0 /\ conn.respKind = "clean" /\ hasVal /\ hostOk
        THEN /\ conn' = [conn EXCEPT !.st = "refused"]
        ELSE /\ conn' = [conn EXCEPT !.st      = "swapped",
                                     !.heldVal = held,
                                     !.subVal  = sub]
  /\ UNCHANGED <<engVars, helperVars, boundVars, latchVars, countVars>>

\* Boundary re-checks `goesOn` (`registry.requestOn`, checking `~entry.isCut()`) and transmits
\* the outbound request head to the upstream host (`relay.zig:3541-3542`).
BoundarySendUpstream ==
  /\ ~stopped /\ conn.st = "swapped"
  /\ LET s   == conn.sec
         h   == conn.host
         sub == conn.subVal
         \* Unauthorized host substitution: BadHost, host not allowed by engine & boundary,
         \* or h2 after host restriction reached boundary.
         unauth == sub # 0 /\ (h = BadHost \/ h \notin InitHosts(s) \/
                               (bRestrictedEver[s] /\ h = "h2"))
         revok  == sub # 0 /\ bRevokedEver[s]
         stale  == sub = 1 /\ bRotatedEver[s]
         redir  == conn.fromRedirect /\ sub # 0 /\
                     (h = BadHost \/ (bRestrictedEver[s] /\ h = "h2") \/ h \notin InitHosts(s))
     IN /\ badUnauthSub'   = (badUnauthSub \/ unauth)
        /\ badRevokeSub'   = (badRevokeSub \/ revok)
        /\ badStaleRotSub' = (badStaleRotSub \/ stale)
        /\ badRedirectSub' = (badRedirectSub \/ redir)
        /\ conn'           = [conn EXCEPT !.st = "sent"]
  /\ UNCHANGED <<engVars, helperVars, boundVars, guestSawRaw, badFailOpen, countVars>>

\* Upstream host responds (clean, plain/encoded/compressed secret reflection, or 302 redirect)
\* and boundary enforces inbound redaction (`relayReply`, `searchHead`, `redact.zig`, `guard.zig`).
UpstreamRespondAndRedact ==
  /\ ~stopped /\ conn.st = "sent"
  /\ LET rk        == conn.respKind
         hostKnows == conn.subVal # 0
     IN CASE rk = "clean" ->
               /\ conn' = [conn EXCEPT !.st = "completed"]
               /\ UNCHANGED <<guestSawRaw, badFailOpen>>
          [] rk \in {"reflect_plain", "reflect_enc"} ->
               /\ conn' = [conn EXCEPT !.st = "completed"]
               /\ guestSawRaw' = (guestSawRaw \/ (hostKnows /\ ~EnforceInboundRedact))
               /\ UNCHANGED badFailOpen
          [] rk = "reflect_comp" ->
               /\ IF ~hostKnows
                  THEN /\ conn' = [conn EXCEPT !.st = "completed"]
                       /\ UNCHANGED <<guestSawRaw, badFailOpen>>
                  ELSE IF EnforceInboundRedact
                  THEN /\ conn' = [conn EXCEPT !.st = "cut_failclosed"]
                       /\ UNCHANGED <<guestSawRaw, badFailOpen>>
                  ELSE /\ conn' = [conn EXCEPT !.st = "completed"]
                       /\ guestSawRaw' = TRUE
                       /\ badFailOpen' = TRUE
          [] rk = "redirect_clean" ->
               /\ conn' = [conn EXCEPT !.st = "redirect_pending"]
               /\ UNCHANGED <<guestSawRaw, badFailOpen>>
          [] rk = "redirect_reflect" ->
               /\ conn' = [conn EXCEPT !.st = "redirect_pending"]
               /\ guestSawRaw' = (guestSawRaw \/ (hostKnows /\ ~EnforceInboundRedact))
               /\ UNCHANGED badFailOpen
  /\ UNCHANGED <<engVars, helperVars, boundVars, badUnauthSub, badRevokeSub,
                 badStaleRotSub, badRedirectSub, countVars>>

\* Guest follows a 302 redirect to an unauthorized target (`BadHost`, or restricted `"h2"`)
\* re-presenting the same opaque handle (`conn.sec`).
GuestFollowRedirect ==
  /\ ~stopped /\ gvUp /\ conn.st = "redirect_pending"
  /\ LET target == IF conn.host # BadHost THEN BadHost ELSE "h2"
     IN conn' = [st           |-> "open",
                 proto        |-> "http",
                 host         |-> target,
                 sec          |-> conn.sec,
                 heldVal      |-> 0,
                 subVal       |-> 0,
                 respKind     |-> "clean",
                 fromRedirect |-> TRUE]
  /\ UNCHANGED <<engVars, helperVars, boundVars, latchVars, countVars>>

\* Fault: boundary encounters a framing/decode/OOM/decompression-bomb error on an in-flight
\* response (`guard.zig` `not_decodable`/`too_large`, `relay.zig` `held-too-much`).
\* Must fail closed (cut connection without delivering unredacted bytes).
BoundaryDecodeError ==
  /\ ~stopped /\ conn.st = "sent" /\ faults < MaxFaults
  /\ faults' = faults + 1
  /\ IF EnforceInboundRedact
     THEN /\ conn' = [conn EXCEPT !.st = "cut_failclosed"]
          /\ UNCHANGED <<guestSawRaw, badFailOpen>>
     ELSE /\ conn' = [conn EXCEPT !.st = "completed"]
          /\ badFailOpen' = TRUE
          /\ guestSawRaw' = (guestSawRaw \/ conn.subVal # 0)
  /\ UNCHANGED <<engVars, helperVars, boundVars, badUnauthSub, badRevokeSub,
                 badStaleRotSub, badRedirectSub, ops, reqs, policyCuts>>

\* Guest closes a finished, cut-failclosed, or refused connection.
GuestCloseConn ==
  /\ conn.st \in {"completed", "cut_failclosed", "refused"}
  /\ conn' = IdleConn
  /\ UNCHANGED <<engVars, helperVars, boundVars, latchVars, countVars>>

\* Forked computer attempts an outbound request to "h1" presenting parent handle "hnd1".
\* Under `FreshFork = TRUE`, fork has no secret attachment (`Swap.Why.other_computer`).
ForkGuestRequest ==
  /\ forked /\ reqs < MaxReqs
  /\ reqs'         = reqs + 1
  /\ badUnauthSub' = (badUnauthSub \/ forkHasSecret)
  /\ UNCHANGED <<engVars, helperVars, boundVars, conn,
                 guestSawRaw, badRevokeSub, badStaleRotSub, badRedirectSub, badFailOpen,
                 ops, faults, policyCuts>>

\* Terminal quiet state: all bounded work done and all policies/teardowns settled.
Quiet ==
  /\ (stopped \/ reqs = MaxReqs)
  /\ pendingOp = "none"
  /\ ~bApplying /\ ~draining /\ ~bLingering
  /\ conn.st = "idle"
  /\ (stopped \/ gvUp)

Done == Quiet /\ UNCHANGED vars

Next ==
  \/ HostAttachAny
  \/ HostRotateAny
  \/ HostRestrict
  \/ HostRevokeAny
  \/ HostFork
  \/ HostStop
  \/ BoundaryBeginApply
  \/ BoundaryFinishApply
  \/ BoundaryApplyTimeout
  \/ ConnDrainLeave
  \/ HelperRestartGvproxy
  \/ GuestOpenAny
  \/ BoundaryAdmitAndSwap
  \/ BoundarySendUpstream
  \/ UpstreamRespondAndRedact
  \/ GuestFollowRedirect
  \/ BoundaryDecodeError
  \/ GuestCloseConn
  \/ ForkGuestRequest
  \/ Done

Fair ==
  /\ WF_vars(BoundaryBeginApply)
  /\ WF_vars(BoundaryFinishApply)
  /\ WF_vars(ConnDrainLeave)
  /\ WF_vars(HelperRestartGvproxy)
  /\ WF_vars(BoundaryAdmitAndSwap)
  /\ WF_vars(BoundarySendUpstream)
  /\ WF_vars(UpstreamRespondAndRedact)
  /\ WF_vars(GuestCloseConn)

Spec == Init /\ [][Next]_vars /\ Fair

\* ---- Safety Invariants ----------------------------------------------------------------------

TypeOK ==
  /\ stopped \in BOOLEAN /\ forked \in BOOLEAN /\ forkHasSecret \in BOOLEAN
  /\ engVal \in [Secrets -> Vals]
  /\ engHosts \in [Secrets -> SUBSET AuthHosts]
  /\ engRevoked \in [Secrets -> BOOLEAN]
  /\ engRotated \in [Secrets -> BOOLEAN]
  /\ engRestricted \in [Secrets -> BOOLEAN]
  /\ leaseHas \in [Secrets -> BOOLEAN]
  /\ pendingOp \in OpsKind /\ pendingSec \in Secrets
  /\ hVaultVal \in [Secrets -> Vals]
  /\ hVaultHosts \in [Secrets -> SUBSET AuthHosts]
  /\ guestHandles \subseteq Handles
  /\ gvUp \in BOOLEAN
  /\ bVal \in [Secrets -> Vals]
  /\ bHosts \in [Secrets -> SUBSET AuthHosts]
  /\ bApplying \in BOOLEAN /\ bLingering \in BOOLEAN /\ draining \in BOOLEAN
  /\ bRevokedEver \in [Secrets -> BOOLEAN]
  /\ bRotatedEver \in [Secrets -> BOOLEAN]
  /\ bRestrictedEver \in [Secrets -> BOOLEAN]
  /\ conn \in Conns
  /\ guestSawRaw \in BOOLEAN /\ badUnauthSub \in BOOLEAN /\ badRevokeSub \in BOOLEAN
  /\ badStaleRotSub \in BOOLEAN /\ badRedirectSub \in BOOLEAN /\ badFailOpen \in BOOLEAN
  /\ ops \in 0..MaxOps /\ reqs \in 0..MaxReqs /\ faults \in 0..MaxFaults /\ policyCuts \in 0..(MaxOps + MaxFaults)

\* 1. Guest never observes raw or encoded secret values (env only holds opaque handles;
\*    all inbound headers, Locations, streaming bodies, compressed bodies & WS frames
\*    are redacted or cut before delivery).
NoRawSecretInGuestView ==
  /\ ~guestSawRaw
  /\ guestHandles \subseteq Handles

\* 2. Outbound secret substitution never sends a raw secret to an unauthorized host or fork.
NoSubstitutionToUnauthorizedHost ==
  ~badUnauthSub

\* 3. Once a revocation has reached the boundary (or been acknowledged), no outbound request
\*    ever substitutes that secret's value again, and post-ack no component holds it.
NoSubstitutionAfterRevoke ==
  /\ ~badRevokeSub
  /\ \A s \in Secrets :
       (engRevoked[s] /\ pendingOp = "none") =>
         (bVal[s] = 0 /\ hVaultVal[s] = 0 /\ HandleOf(s) \notin guestHandles /\
          ~(conn.st \in LiveStates /\ conn.sec = s /\ conn.heldVal # 0))

\* 4. Cross-host redirects never leak raw secret values via reflected Location headers or
\*    redirect-followed requests to unauthorized hosts.
NoCrossHostRedirectLeak ==
  /\ ~badRedirectSub
  /\ ~guestSawRaw

\* 5. Once a value rotation (v1 -> v2) has reached the boundary (or been acknowledged),
\*    no outbound request ever substitutes the stale v1 value, and post-ack no live
\*    connection holds v1.
NoStaleValueAfterRotate ==
  /\ ~badStaleRotSub
  /\ \A s \in Secrets :
       (engRotated[s] /\ ~engRevoked[s] /\ pendingOp = "none" /\ ~stopped) =>
         (bVal[s] = 2 /\ hVaultVal[s] = 2 /\
          ~(conn.st \in LiveStates /\ conn.sec = s /\ conn.heldVal = 1))

\* 6. Boundary errors, compressed reflections, lingering timeouts, and computer stop
\*    all fail closed: no fail-open delivery, gvproxy stays down while cut conns linger
\*    or computer is stopped, and stop wipes all secret state.
FailClosedOnBoundaryError ==
  /\ ~badFailOpen
  /\ (bLingering => ~gvUp)
  /\ (stopped => (~gvUp /\ conn.st = "idle" /\
                  \A s \in Secrets : bVal[s] = 0 /\ hVaultVal[s] = 0))

\* 7. A forked computer never inherits secrets from its parent (`core.zig:fork_policy`).
ForkNeverInheritsSecrets ==
  ~forkHasSecret

\* ---- Temporal Liveness Properties -----------------------------------------------------------

\* Every pending host policy operation and cut-connection teardown eventually converges.
OperationsConverge ==
  []<>(pendingOp = "none" /\ ~bApplying /\ ~draining /\ ~bLingering /\ (stopped \/ gvUp))

\* Every revocation eventually clears boundary, helper vault, and live connections.
RevocationConverges ==
  \A s \in Secrets :
    engRevoked[s] ~> (bVal[s] = 0 /\ hVaultVal[s] = 0 /\
                      ~(conn.st \in LiveStates /\ conn.sec = s /\ conn.heldVal # 0))

\* No-fault progress witness (`guides/protocol-models.md` #6): with no faults, no stop,
\* and no concurrent policy cut, an authorized clean guest request completes successfully.
NoFaultProgress ==
  (conn.st = "open" /\ conn.respKind = "clean" /\ bVal[conn.sec] # 0
     /\ conn.host \in bHosts[conn.sec] /\ ~stopped /\ faults = 0 /\ policyCuts = 0)
  ~> (conn.st = "completed" \/ stopped \/ faults > 0 \/ policyCuts > 0)
================================================================================
