--------------------------- MODULE HostServiceChannel ---------------------------
(***************************************************************************)
(* Upfront protocol model for `host-service-channel`.                       *)
(*                                                                         *)
(* A computer `src` and, once you fork it, `fork`. The engine keeps each   *)
(* computer's grant of one Mac loopback port as numbered policies, issued  *)
(* only on your word; each grant has an id of its own (the policy that     *)
(* made it), so a revoke followed by a new grant is never read as one      *)
(* grant. Each computer's helper applies the newest policy it receives,    *)
(* cuts every call admitted under a grant the policy no longer holds       *)
(* before it acknowledges it, and decides each call the guest sends on the *)
(* channel: refused when the port it names is not granted, held or         *)
(* allowed by the operation rules otherwise. An allowed call is written to *)
(* the record with its header edits (Host pinned, Origin stripped) and     *)
(* only then forwarded to the service on the Mac's loopback, which the     *)
(* helper dials itself. The guest is hostile: it names any port and writes *)
(* any Host and Origin. Messages between engine and helper are explicit    *)
(* and lost when the link drops; the helper crashes and the engine starts  *)
(* it again from the computer's row in two steps (a snapshot, then the     *)
(* helper up); while no helper runs the engine confirms policies itself;   *)
(* the Mac service goes down. Only the engine's, the helper's and the      *)
(* service's own steps are fair.                                           *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  MaxEpoch,      \* policies the engine may issue per computer after its first
  MaxCalls,      \* calls the guests open in one behaviour
  MaxFaults,     \* helper crashes, link drops and service outages in one behaviour
  \* Rules of the protocol. All TRUE in the passing run; one set FALSE plants a fault.
  FreshFork,           \* a fork starts with no grant
  CutOnNarrow,         \* a policy cuts every call admitted under a grant it no longer holds
  CutByGrantId,        \* a call is cut by its grant's id (FALSE: only when its port is no longer granted)
  ConfirmFence,        \* the engine confirms a policy itself only while no helper is starting
  RecordBeforeForward, \* a call and its header edits are recorded before it is forwarded
  PinHeaders,          \* Host is pinned and Origin stripped on every forwarded call
  ServeGranted         \* a granted, allowed call is forwarded (FALSE: refused while no fault)

Comps    == {"src", "fork"}
Granted  == 1                \* the Mac loopback port you may grant
Ungrant  == 2                \* a port no one grants: the guest names it all the same
Ports    == {Granted, Ungrant}
Epochs   == 0..MaxEpoch
Gids     == 0..MaxEpoch       \* a grant's id: the policy that made it; 0 for no grant
Ops      == {"allow", "hold"} \* what the operation rules say of the call
Live     == {"decided", "held", "fwd"}
Final    == {"answered", "refused", "cut"}
None     == [st |-> "none", p |-> 0, dirty |-> FALSE, op |-> "allow", n |-> 0, gid |-> 0]
NoStart  == MaxEpoch + 1      \* no helper start under way

VARIABLES
  exists,    \* [Comps -> BOOLEAN]: the fork exists once you made it
  ep,        \* [Comps -> Epochs]: the engine's newest policy of each computer
  issued,    \* [Comps -> [Epochs -> Gids]]: the grant of the port at each policy the engine issued
  acked,     \* [Comps -> Epochs]: the newest policy the engine counts as in force
  yours,     \* ghost [Comps -> SUBSET Gids]: every grant you gave that computer, by its name
  starting,  \* [Comps -> Epochs \cup {NoStart}]: the row's policy a helper start under way took
  toH, toE,  \* [Comps -> set of messages] in flight on each computer's engine-helper link
  hUp,       \* [Comps -> BOOLEAN]: the helper runs
  hEp,       \* [Comps -> Epochs]: the policy the helper applies
  hG,        \* [Comps -> Gids]: the grant the helper enforces on the port
  conn,      \* [Comps -> call]: the guest's one call on the channel
  rec,       \* the record: facts written outside the computer
  fwded,     \* ghost: every call the Mac service received
  svcUp,     \* the Mac service listens
  calls,     \* calls opened so far
  revokes,   \* ghost: revokes you made
  faults     \* crashes, drops and outages so far

engineV == <<exists, ep, issued, acked, yours, starting>>
helperV == <<hUp, hEp, hG>>
vars    == <<engineV, toH, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

Pol(c, e) == [t |-> "pol", e |-> e, g |-> issued[c][e]]
Ack(e)    == [t |-> "ack", e |-> e, g |-> 0]
Msgs      == [t : {"pol", "ack"}, e : Epochs, g : Gids]
Conns     == [st : {"none", "open"} \cup Live \cup Final, p : Ports \cup {0}, dirty : BOOLEAN,
              op : Ops, n : 0..MaxCalls, gid : Gids]
Kinds     == {"call", "host-pinned", "origin-stripped", "refused", "cut"}
Facts     == [c : Comps, n : 1..MaxCalls, k : Kinds]
Fact(c, n, k) == [c |-> c, n |-> n, k |-> k]

\* The grant the helper holds for port p.
GrantOf(c, p) == IF p = Granted THEN hG[c] ELSE 0

\* The newest policy the engine's row holds whole: a narrowing is in the row at once, a widening
\* only once acknowledged. A helper started again starts from it.
RowEpoch(c) == LET ok == {e \in acked[c]..ep[c] : issued[c][e] \in {0, issued[c][acked[c]]}}
               IN CHOOSE e \in ok : \A f \in ok : f <= e

\* What the record says of a call that goes on: the call, and each edit made to its headers.
Edits(c, k) ==
  {Fact(c, k.n, "call")}
  \cup (IF k.dirty THEN {Fact(c, k.n, "host-pinned"), Fact(c, k.n, "origin-stripped")} ELSE {})

Init ==
  /\ exists = [c \in Comps |-> c = "src"]
  /\ ep = [c \in Comps |-> 0]
  /\ issued = [c \in Comps |-> [e \in Epochs |-> 0]]
  /\ acked = [c \in Comps |-> 0]
  /\ yours = [c \in Comps |-> {}]
  /\ starting = [c \in Comps |-> NoStart]
  /\ toH = [c \in Comps |-> {}]
  /\ toE = [c \in Comps |-> {}]
  /\ hUp = [c \in Comps |-> c = "src"]
  /\ hEp = [c \in Comps |-> 0]
  /\ hG = [c \in Comps |-> 0]
  /\ conn = [c \in Comps |-> None]
  /\ rec = {}
  /\ fwded = {}
  /\ svcUp = TRUE
  /\ calls = 0
  /\ revokes = 0
  /\ faults = 0

\* ---- You ------------------------------------------------------------------------------------

\* You grant `src` the Mac's port, by its name: a widening, a new grant id.
YouGrant ==
  /\ ep["src"] < MaxEpoch /\ issued["src"][ep["src"]] = 0
  /\ ep' = [ep EXCEPT !["src"] = @ + 1]
  /\ issued' = [issued EXCEPT !["src"][ep["src"] + 1] = ep["src"] + 1]
  /\ yours' = [yours EXCEPT !["src"] = @ \cup {ep["src"] + 1}]
  /\ toH' = [toH EXCEPT !["src"] = @ \cup {[t |-> "pol", e |-> ep["src"] + 1, g |-> ep["src"] + 1]}]
  /\ UNCHANGED <<exists, acked, starting, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

\* You revoke it: a narrowing, in force once acknowledged.
YouRevoke ==
  /\ ep["src"] < MaxEpoch /\ issued["src"][ep["src"]] # 0
  /\ ep' = [ep EXCEPT !["src"] = @ + 1]
  /\ issued' = [issued EXCEPT !["src"][ep["src"] + 1] = 0]
  /\ toH' = [toH EXCEPT !["src"] = @ \cup {[t |-> "pol", e |-> ep["src"] + 1, g |-> 0]}]
  /\ revokes' = revokes + 1
  /\ UNCHANGED <<exists, acked, yours, starting, toE, helperV, conn, rec, fwded, svcUp, calls, faults>>

\* You fork `src`. The fork's row takes no grant from its source; its helper starts later.
YouFork ==
  /\ ~exists["fork"]
  /\ exists' = [exists EXCEPT !["fork"] = TRUE]
  /\ issued' = [issued EXCEPT !["fork"][0] = IF FreshFork THEN 0 ELSE issued["src"][ep["src"]]]
  /\ UNCHANGED <<ep, acked, yours, starting, toH, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

\* You answer a held call: Allow once. It is recorded, then decided again before it goes on.
YouAllowHeld(c) ==
  /\ conn[c].st = "held"
  /\ conn' = [conn EXCEPT ![c].st = "decided"]
  /\ rec' = IF RecordBeforeForward THEN rec \cup Edits(c, conn[c]) ELSE rec
  /\ UNCHANGED <<engineV, toH, toE, helperV, fwded, svcUp, calls, revokes, faults>>

\* ---- The engine -----------------------------------------------------------------------------

\* The engine sends the newest policy again while it is not acknowledged.
EngineResend(c) ==
  /\ exists[c] /\ acked[c] < ep[c] /\ Pol(c, ep[c]) \notin toH[c]
  /\ toH' = [toH EXCEPT ![c] = @ \cup {Pol(c, ep[c])}]
  /\ UNCHANGED <<engineV, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

EngineRecvAck(c, m) ==
  /\ toE' = [toE EXCEPT ![c] = @ \ {m}]
  /\ acked' = [acked EXCEPT ![c] = IF m.e > @ /\ m.e <= ep[c] THEN m.e ELSE @]
  /\ UNCHANGED <<exists, ep, issued, yours, starting, toH, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>
EngineRecvAckAny == \E c \in Comps : \E m \in toE[c] : EngineRecvAck(c, m)

\* No helper runs: the engine counts its newest policy in force itself, since the next helper
\* starts from the row. Never while a start under way took an older row.
EngineConfirmDown(c) ==
  /\ exists[c] /\ ~hUp[c] /\ acked[c] < ep[c]
  /\ (ConfirmFence => starting[c] = NoStart)
  /\ acked' = [acked EXCEPT ![c] = ep[c]]
  /\ UNCHANGED <<exists, ep, issued, yours, starting, toH, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

\* The engine starts a helper that does not run: it takes the row's policy ...
EngineStartHelper(c) ==
  /\ exists[c] /\ ~hUp[c] /\ starting[c] = NoStart
  /\ starting' = [starting EXCEPT ![c] = RowEpoch(c)]
  /\ UNCHANGED <<exists, ep, issued, acked, yours, toH, toE, helperV, conn, rec, fwded, svcUp, calls, revokes, faults>>

\* ... and the helper comes up applying it. The engine sends any newer one again.
HelperUp(c) ==
  /\ starting[c] # NoStart
  /\ hUp' = [hUp EXCEPT ![c] = TRUE]
  /\ hEp' = [hEp EXCEPT ![c] = starting[c]]
  /\ hG' = [hG EXCEPT ![c] = issued[c][starting[c]]]
  /\ starting' = [starting EXCEPT ![c] = NoStart]
  /\ UNCHANGED <<exists, ep, issued, acked, yours, toH, toE, conn, rec, fwded, svcUp, calls, revokes, faults>>

\* ---- The helper -----------------------------------------------------------------------------

\* The helper applies a newer policy, cuts every call admitted under a grant it no longer holds,
\* then acknowledges. An older or equal one is acknowledged again with the policy it applies.
HelperApply(c, m) ==
  /\ hUp[c]
  /\ toH' = [toH EXCEPT ![c] = @ \ {m}]
  /\ IF m.e > hEp[c]
     THEN /\ hEp' = [hEp EXCEPT ![c] = m.e]
          /\ hG' = [hG EXCEPT ![c] = m.g]
          /\ IF CutOnNarrow /\ conn[c].st \in Live /\ (IF CutByGrantId THEN conn[c].gid # m.g ELSE m.g = 0)
             THEN /\ conn' = [conn EXCEPT ![c].st = "cut"]
                  /\ rec' = rec \cup {Fact(c, conn[c].n, "cut")}
             ELSE UNCHANGED <<conn, rec>>
          /\ toE' = [toE EXCEPT ![c] = @ \cup {Ack(m.e)}]
     ELSE /\ toE' = [toE EXCEPT ![c] = @ \cup {Ack(hEp[c])}]
          /\ UNCHANGED <<hEp, hG, conn, rec>>
  /\ UNCHANGED <<engineV, hUp, fwded, svcUp, calls, revokes, faults>>
HelperApplyAny == \E c \in Comps : \E m \in toH[c] : HelperApply(c, m)

\* The helper decides a call by the port it names: refused when not granted, held or allowed by
\* the operation rules otherwise. An allowed call is recorded with its edits before it goes on.
HelperDecide(c) ==
  /\ hUp[c] /\ conn[c].st = "open"
  /\ IF GrantOf(c, conn[c].p) = 0 \/ (~ServeGranted /\ faults = 0)
     THEN /\ conn' = [conn EXCEPT ![c].st = "refused"]
          /\ rec' = rec \cup {Fact(c, conn[c].n, "refused")}
     ELSE IF conn[c].op = "hold"
     THEN /\ conn' = [conn EXCEPT ![c].st = "held", ![c].gid = GrantOf(c, conn[c].p)]
          /\ UNCHANGED rec
     ELSE /\ conn' = [conn EXCEPT ![c].st = "decided", ![c].gid = GrantOf(c, conn[c].p)]
          /\ rec' = IF RecordBeforeForward THEN rec \cup Edits(c, conn[c]) ELSE rec
  /\ UNCHANGED <<engineV, toH, toE, helperV, fwded, svcUp, calls, revokes, faults>>

\* The helper dials the service on the Mac's loopback and forwards the call, its Host pinned and
\* Origin stripped, only under the grant it holds now.
HelperForward(c) ==
  /\ hUp[c] /\ conn[c].st = "decided"
  /\ IF GrantOf(c, conn[c].p) # conn[c].gid \/ ~svcUp
     THEN /\ conn' = [conn EXCEPT ![c].st = "refused"]
          /\ rec' = rec \cup {Fact(c, conn[c].n, "refused")}
          /\ UNCHANGED fwded
     ELSE /\ conn' = [conn EXCEPT ![c].st = "fwd"]
          /\ fwded' = fwded \cup {[c |-> c, n |-> conn[c].n, p |-> conn[c].p, gid |-> conn[c].gid, was |-> conn[c].dirty,
                                   dirty |-> IF PinHeaders THEN FALSE ELSE conn[c].dirty]}
          /\ UNCHANGED rec
  /\ UNCHANGED <<engineV, toH, toE, helperV, svcUp, calls, revokes, faults>>

\* A hold ends at Ravine's limit, refused.
HelperHoldLimit(c) ==
  /\ hUp[c] /\ conn[c].st = "held"
  /\ conn' = [conn EXCEPT ![c].st = "refused"]
  /\ rec' = rec \cup {Fact(c, conn[c].n, "refused")}
  /\ UNCHANGED <<engineV, toH, toE, helperV, fwded, svcUp, calls, revokes, faults>>

\* ---- The Mac service ------------------------------------------------------------------------

ServiceAnswer(c) ==
  /\ conn[c].st = "fwd" /\ svcUp
  /\ conn' = [conn EXCEPT ![c].st = "answered"]
  /\ UNCHANGED <<engineV, toH, toE, helperV, rec, fwded, svcUp, calls, revokes, faults>>

ServiceBack ==
  /\ ~svcUp
  /\ svcUp' = TRUE
  /\ UNCHANGED <<engineV, toH, toE, helperV, conn, rec, fwded, calls, revokes, faults>>

\* ---- The guest (hostile) --------------------------------------------------------------------

\* The guest opens a call on the channel naming any port, its headers clean or not.
GuestOpen(c, p, d, op) ==
  /\ exists[c] /\ hUp[c] /\ conn[c].st = "none" /\ calls < MaxCalls
  /\ conn' = [conn EXCEPT ![c] = [st |-> "open", p |-> p, dirty |-> d, op |-> op, n |-> calls + 1, gid |-> 0]]
  /\ calls' = calls + 1
  /\ UNCHANGED <<engineV, toH, toE, helperV, rec, fwded, svcUp, revokes, faults>>
GuestOpenAny(c) == \E p \in Ports, d \in BOOLEAN, op \in Ops : GuestOpen(c, p, d, op)

\* The guest is done with a call that ended.
GuestClose(c) ==
  /\ conn[c].st \in Final
  /\ conn' = [conn EXCEPT ![c] = None]
  /\ UNCHANGED <<engineV, toH, toE, helperV, rec, fwded, svcUp, calls, revokes, faults>>

\* ---- Faults ---------------------------------------------------------------------------------

\* The helper crashes: its calls end with it, and its link loses what was in flight.
HelperCrash(c) ==
  /\ hUp[c] /\ faults < MaxFaults
  /\ hUp' = [hUp EXCEPT ![c] = FALSE]
  /\ conn' = [conn EXCEPT ![c] = IF @.st \in {"open"} \cup Live THEN [@ EXCEPT !.st = "cut"] ELSE @]
  /\ toH' = [toH EXCEPT ![c] = {}]
  /\ toE' = [toE EXCEPT ![c] = {}]
  /\ faults' = faults + 1
  /\ UNCHANGED <<engineV, hEp, hG, rec, fwded, svcUp, calls, revokes>>

\* The engine-helper link drops: every message in flight is lost.
LinkDrop(c) ==
  /\ toH[c] \cup toE[c] # {} /\ faults < MaxFaults
  /\ toH' = [toH EXCEPT ![c] = {}]
  /\ toE' = [toE EXCEPT ![c] = {}]
  /\ faults' = faults + 1
  /\ UNCHANGED <<engineV, helperV, conn, rec, fwded, svcUp, calls, revokes>>

\* The service on the Mac stops listening.
ServiceDown ==
  /\ svcUp /\ faults < MaxFaults
  /\ svcUp' = FALSE
  /\ faults' = faults + 1
  /\ UNCHANGED <<engineV, toH, toE, helperV, conn, rec, fwded, calls, revokes>>

\* Nothing is left to do: every call opened ended, every helper runs its newest policy.
Quiet ==
  /\ calls = MaxCalls /\ svcUp
  /\ \A c \in Comps : conn[c].st \in {"none"} \cup Final
  /\ \A c \in Comps : exists[c] => (acked[c] = ep[c] /\ starting[c] = NoStart)
Done == Quiet /\ UNCHANGED vars

Next ==
  \/ YouGrant \/ YouRevoke \/ YouFork \/ ServiceBack \/ ServiceDown
  \/ \E c \in Comps :
       \/ YouAllowHeld(c) \/ EngineResend(c) \/ EngineConfirmDown(c) \/ EngineStartHelper(c)
       \/ HelperUp(c) \/ HelperDecide(c) \/ HelperForward(c) \/ HelperHoldLimit(c)
       \/ ServiceAnswer(c) \/ GuestOpenAny(c) \/ GuestClose(c) \/ HelperCrash(c) \/ LinkDrop(c)
  \/ EngineRecvAckAny \/ HelperApplyAny
  \/ Done

Fair ==
  /\ \A c \in Comps :
       /\ WF_vars(EngineResend(c)) /\ WF_vars(EngineStartHelper(c)) /\ WF_vars(HelperUp(c))
       /\ WF_vars(HelperDecide(c)) /\ WF_vars(HelperForward(c)) /\ WF_vars(HelperHoldLimit(c))
       /\ WF_vars(ServiceAnswer(c))
       /\ WF_vars(\E m \in toE[c] : EngineRecvAck(c, m))
       /\ WF_vars(\E m \in toH[c] : HelperApply(c, m))
  /\ WF_vars(ServiceBack)

Spec == Init /\ [][Next]_vars /\ Fair

\* ---- Safety -----------------------------------------------------------------------------------

TypeOK ==
  /\ exists \in [Comps -> BOOLEAN]
  /\ ep \in [Comps -> Epochs] /\ acked \in [Comps -> Epochs]
  /\ issued \in [Comps -> [Epochs -> Gids]]
  /\ yours \in [Comps -> SUBSET Gids]
  /\ starting \in [Comps -> Epochs \cup {NoStart}]
  /\ \A c \in Comps : toH[c] \subseteq Msgs /\ toE[c] \subseteq Msgs
  /\ hUp \in [Comps -> BOOLEAN] /\ hEp \in [Comps -> Epochs] /\ hG \in [Comps -> Gids]
  /\ conn \in [Comps -> Conns]
  /\ rec \subseteq Facts
  /\ svcUp \in BOOLEAN
  /\ calls \in 0..MaxCalls /\ faults \in 0..MaxFaults

\* `grant-needs-a-fact-or-you`, `nothing-shared-from-your-device`: every grant the engine issues
\* or a helper enforces is one you gave that very computer.
GrantNeedsYou ==
  \A c \in Comps :
    /\ \A e \in 0..ep[c] : issued[c][e] \in {0} \cup yours[c]
    /\ hG[c] \in {0} \cup yours[c]

\* A fork has no grant you did not give it: here you give it none.
ForkNeverInheritsGrant ==
  /\ \A e \in Epochs : issued["fork"][e] = 0
  /\ hG["fork"] = 0
  /\ \A f \in fwded : f.c # "fork"

\* The Mac service receives only calls under a grant you gave that computer, on the granted
\* port; never a call on a port no one granted.
NoCallWithoutGrant ==
  \A f \in fwded : f.p = Granted /\ f.gid \in yours[f.c]

\* A policy the engine counts in force has cut every call admitted under a grant it does not hold.
RevokeAckedOnlyAfterCut ==
  \A c \in Comps :
    (acked[c] = ep[c] /\ conn[c].st \in Live) => conn[c].gid = issued[c][ep[c]]

\* `no-silent-change-to-traffic`: every call the service received is in the record, with each
\* edit made to its headers.
EveryForwardedCallRecorded ==
  \A f \in fwded : Edits(f.c, [n |-> f.n, dirty |-> f.was]) \subseteq rec

\* The service sees the pinned Host and no Origin, whatever the guest wrote.
HostPinnedOriginStripped == \A f \in fwded : ~f.dirty

\* ---- Liveness ---------------------------------------------------------------------------------

\* Every policy comes into force in the end: a revoke is acknowledged.
PoliciesConverge == \A c \in Comps : []<>(exists[c] => acked[c] = ep[c])

\* Every hold ends.
EveryHoldEnds == \A c \in Comps : conn[c].st = "held" ~> conn[c].st # "held"

\* With no fault and no revoke, a granted call the rules allow is answered by the service.
NoFaultProgress ==
  \A c \in Comps :
    (conn[c].st = "open" /\ conn[c].p = Granted /\ conn[c].op = "allow" /\ hG[c] # 0
       /\ faults = 0 /\ revokes = 0)
    ~> (conn[c].st = "answered" \/ faults > 0 \/ revokes > 0)
================================================================================
