------------------------ MODULE ClientKeysDelivery ------------------------
EXTENDS Naturals, FiniteSets

\* Upfront protocol model for `client-keys-delivered-by-the-host` and
\* `devices-let-in-and-revoked` (guides/protocol-models.md).
\*
\* Actors:
\*   - Two client devices (`k1` already let in when computers were made,
\*     `k2` let in later; `k1` later revoked) plus the host's own key (`host`).
\*   - The host's engine holding durable `authorized_clients.pub` with a
\*     monotonic durable generation (`durableKeys`, `durableGen`), reconciling
\*     each running computer over its own pinned, forward-free SSH session,
\*     one active delivery per computer.
\*   - Two computers: `c1` starts running (made from an older image holding
\*     `{host, k1}`, `guestGen = 0`), `c2` starts stopped (also made from an
\*     older image holding `{host, k1}`, `guestGen = 0`) and boots concurrently
\*     with key changes.
\*   - Image preparation contending for `prep.lock`.
\*   - Orphaned SSH deliveries left behind by an engine crash, fenced by
\*     comparing the delivery's generation against `guestGen[c]` under a
\*     per-guest lock before atomic replacement of `authorized_keys`.

CONSTANTS MaxFaults, MaxPrepOps

HostKey == "host"
ClientKeys == {"k1", "k2"}
AllKeys == {HostKey} \cup ClientKeys
Computers == {"c1", "c2"}
MaxGen == 3

IdleDelivery == [phase |-> "idle", gen |-> 0, keys |-> {}]
NoOrphan == [active |-> FALSE, gen |-> 0, keys |-> {}]

VARIABLES
    durableKeys,        \* SUBSET ClientKeys on disk in authorized_clients.pub
    durableGen,         \* 1..MaxGen, monotonic generation persisted with the list
    authorizedEver,     \* SUBSET ClientKeys ever authorized (bounds workload)
    revoked,            \* SUBSET ClientKeys revoked
    revokeGen,          \* [ClientKeys -> 0..MaxGen], 0 if never revoked
    snapshots,          \* SUBSET (SUBSET AllKeys): every whole valid set ever durable
    prepLock,           \* "free" | "image_prep"
    prepOps,            \* 0..MaxPrepOps
    busyObserved,       \* BOOLEAN: prep.lock refusal exercised
    engine,             \* "up" | "down"
    compState,          \* [Computers -> {"stopped", "starting", "running"}]
    c1StoppedOnce,      \* BOOLEAN: bounds optional stop/restart of c1
    guestKeys,          \* [Computers -> SUBSET AllKeys], committed authorized_keys
    guestGen,           \* [Computers -> 0..MaxGen], durable generation in guest
    appliedGen,         \* [Computers -> 0..MaxGen], last gen engine saw acked
    syncStatus,         \* [Computers -> {"idle", "pending", "syncing", "synced", "failed"}]
    inFlight,           \* [Computers -> delivery record]
    orphan,             \* [Computers -> orphaned delivery left by an engine crash]
    removedAfterRevoke, \* [Computers -> SUBSET ClientKeys]
    faults              \* 0..MaxFaults

vars == <<durableKeys, durableGen, authorizedEver, revoked, revokeGen, snapshots,
          prepLock, prepOps, busyObserved, engine, compState, c1StoppedOnce,
          guestKeys, guestGen, appliedGen, syncStatus, inFlight, orphan,
          removedAfterRevoke, faults>>

AllRunningConverged ==
    \A c \in Computers :
        /\ compState[c] = "running"
        /\ syncStatus[c] = "synced"
        /\ appliedGen[c] = durableGen
        /\ guestGen[c] = durableGen
        /\ guestKeys[c] = {HostKey} \cup durableKeys
        /\ inFlight[c].phase = "idle"
        /\ ~orphan[c].active

WorkloadDone ==
    /\ "k2" \in authorizedEver
    /\ "k1" \in revoked
    /\ prepLock = "free"
    /\ engine = "up"
    /\ AllRunningConverged

Init ==
    /\ durableKeys = {"k1"}
    /\ durableGen = 1
    /\ authorizedEver = {"k1"}
    /\ revoked = {}
    /\ revokeGen = [k \in ClientKeys |-> 0]
    /\ snapshots = {{HostKey, "k1"}}
    /\ prepLock = "free"
    /\ prepOps = 0
    /\ busyObserved = FALSE
    /\ engine = "up"
    /\ compState = [c \in Computers |-> IF c = "c1" THEN "running" ELSE "stopped"]
    /\ c1StoppedOnce = FALSE
    \* Both computers come from an older image prepared when k1 was let in (guestGen = 0).
    /\ guestKeys = [c \in Computers |-> {HostKey, "k1"}]
    /\ guestGen = [c \in Computers |-> 0]
    /\ appliedGen = [c \in Computers |-> 0]
    /\ syncStatus = [c \in Computers |-> IF c = "c1" THEN "pending" ELSE "idle"]
    /\ inFlight = [c \in Computers |-> IdleDelivery]
    /\ orphan = [c \in Computers |-> NoOrphan]
    /\ removedAfterRevoke = [c \in Computers |-> {}]
    /\ faults = 0

\* ---------------------------------------------------------------------------
\* Base image preparation (`prep.lock`)
\* ---------------------------------------------------------------------------

AcquirePrepLock ==
    /\ prepLock = "free"
    /\ prepOps < MaxPrepOps
    /\ prepLock' = "image_prep"
    /\ prepOps' = prepOps + 1
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, busyObserved, engine, compState, c1StoppedOnce,
                   guestKeys, guestGen, appliedGen, syncStatus, inFlight, orphan,
                   removedAfterRevoke, faults>>

ReleasePrepLock ==
    /\ prepLock = "image_prep"
    /\ prepLock' = "free"
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepOps, busyObserved, engine, compState, c1StoppedOnce,
                   guestKeys, guestGen, appliedGen, syncStatus, inFlight, orphan,
                   removedAfterRevoke, faults>>

\* Attempting authorize or revoke while image prep holds prep.lock returns Busy
\* and leaves authorized_clients.pub untouched.
MutationBusy ==
    /\ prepLock = "image_prep"
    /\ ~busyObserved
    /\ busyObserved' = TRUE
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, engine, compState, c1StoppedOnce,
                   guestKeys, guestGen, appliedGen, syncStatus, inFlight, orphan,
                   removedAfterRevoke, faults>>

\* ---------------------------------------------------------------------------
\* Host key-list mutations (atomic write under prep.lock; may run via CLI even
\* while the engine is restarting)
\* ---------------------------------------------------------------------------

AuthorizeK2 ==
    /\ prepLock = "free"
    /\ "k2" \notin authorizedEver
    /\ durableGen < MaxGen
    /\ LET nextKeys == durableKeys \cup {"k2"}
           nextGen == durableGen + 1
       IN /\ durableKeys' = nextKeys
          /\ durableGen' = nextGen
          /\ authorizedEver' = authorizedEver \cup {"k2"}
          /\ snapshots' = snapshots \cup {{HostKey} \cup nextKeys}
          /\ syncStatus' = [c \in Computers |->
                 IF engine = "up" /\ compState[c] = "running" /\ syncStatus[c] = "synced"
                 THEN "pending"
                 ELSE syncStatus[c]]
    /\ UNCHANGED <<revoked, revokeGen, prepLock, prepOps, busyObserved, engine,
                   compState, c1StoppedOnce, guestKeys, guestGen, appliedGen,
                   inFlight, orphan, removedAfterRevoke, faults>>

RevokeK1 ==
    /\ prepLock = "free"
    /\ "k1" \in durableKeys
    /\ "k1" \notin revoked
    /\ durableGen < MaxGen
    /\ LET nextKeys == durableKeys \ {"k1"}
           nextGen == durableGen + 1
       IN /\ durableKeys' = nextKeys
          /\ durableGen' = nextGen
          /\ revoked' = revoked \cup {"k1"}
          /\ revokeGen' = [revokeGen EXCEPT !["k1"] = nextGen]
          /\ snapshots' = snapshots \cup {{HostKey} \cup nextKeys}
          /\ syncStatus' = [c \in Computers |->
                 IF engine = "up" /\ compState[c] = "running" /\ syncStatus[c] = "synced"
                 THEN "pending"
                 ELSE syncStatus[c]]
    /\ UNCHANGED <<authorizedEver, prepLock, prepOps, busyObserved, engine,
                   compState, c1StoppedOnce, guestKeys, guestGen, appliedGen,
                   inFlight, orphan, removedAfterRevoke, faults>>

\* ---------------------------------------------------------------------------
\* Computer lifecycle (starts, boots during changes, optional stop/restart)
\* ---------------------------------------------------------------------------

StartComputer(c) ==
    /\ compState[c] = "stopped"
    /\ compState' = [compState EXCEPT ![c] = "starting"]
    /\ appliedGen' = [appliedGen EXCEPT ![c] = 0]
    /\ syncStatus' = [syncStatus EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine,
                   c1StoppedOnce, guestKeys, guestGen, inFlight, orphan,
                   removedAfterRevoke, faults>>

StartAnyComputer == \E c \in Computers : StartComputer(c)

FinishBoot(c) ==
    /\ compState[c] = "starting"
    /\ compState' = [compState EXCEPT ![c] = "running"]
    /\ syncStatus' = [syncStatus EXCEPT ![c] =
           IF engine = "up" THEN "pending" ELSE "idle"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, inFlight,
                   orphan, removedAfterRevoke, faults>>

FinishAnyBoot == \E c \in Computers : FinishBoot(c)

StopC1 ==
    /\ ~c1StoppedOnce
    /\ compState["c1"] = "running"
    /\ c1StoppedOnce' = TRUE
    /\ compState' = [compState EXCEPT !["c1"] = "stopped"]
    /\ appliedGen' = [appliedGen EXCEPT !["c1"] = 0]
    /\ syncStatus' = [syncStatus EXCEPT !["c1"] = "idle"]
    /\ inFlight' = [inFlight EXCEPT !["c1"] = IdleDelivery]
    /\ orphan' = [orphan EXCEPT !["c1"] = NoOrphan]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine,
                   guestKeys, guestGen, removedAfterRevoke, faults>>

\* ---------------------------------------------------------------------------
\* Engine -> guest delivery protocol (serialized per computer, atomic replace
\* with monotonic generation fence inside the guest)
\* ---------------------------------------------------------------------------

\* Engine snapshots durable authorized_clients.pub (atomic on disk; readable
\* even while prep.lock is held) and starts one SSH reconcile to computer c.
StartDelivery(c) ==
    /\ engine = "up"
    /\ compState[c] = "running"
    /\ inFlight[c].phase = "idle"
    /\ appliedGen[c] < durableGen
    /\ inFlight' = [inFlight EXCEPT ![c] =
           [phase |-> "sending", gen |-> durableGen, keys |-> {HostKey} \cup durableKeys]]
    /\ syncStatus' = [syncStatus EXCEPT ![c] = "syncing"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, orphan,
                   removedAfterRevoke, faults>>

StartAnyDelivery == \E c \in Computers : StartDelivery(c)

\* Guest receives the complete validated key list and stages authorized_keys.tmp.
StageOnGuest(c) ==
    /\ compState[c] = "running"
    /\ inFlight[c].phase = "sending"
    /\ inFlight' = [inFlight EXCEPT ![c].phase = "staged"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, syncStatus,
                   orphan, removedAfterRevoke, faults>>

StageAnyGuest == \E c \in Computers : StageOnGuest(c)

\* Under the guest lock, if incoming gen >= guestGen[c], atomically replace
\* authorized_keys and bump guestGen[c]; otherwise ignore as stale.
CommitOnGuest(c) ==
    /\ compState[c] = "running"
    /\ inFlight[c].phase = "staged"
    /\ IF inFlight[c].gen >= guestGen[c]
       THEN /\ guestKeys' = [guestKeys EXCEPT ![c] = inFlight[c].keys]
            /\ guestGen' = [guestGen EXCEPT ![c] = inFlight[c].gen]
            /\ removedAfterRevoke' = [removedAfterRevoke EXCEPT ![c] =
                   @ \cup {k \in revoked : inFlight[c].gen >= revokeGen[k] /\ k \notin inFlight[c].keys}]
       ELSE UNCHANGED <<guestKeys, guestGen, removedAfterRevoke>>
    /\ inFlight' = [inFlight EXCEPT ![c].phase = "acked"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, appliedGen, syncStatus, orphan, faults>>

CommitAnyGuest == \E c \in Computers : CommitOnGuest(c)

\* Engine receives exit status 0 from the SSH delivery. It marks `synced` only
\* if no newer mutation happened while this delivery was in flight.
ObserveDeliveryOk(c) ==
    /\ engine = "up"
    /\ inFlight[c].phase = "acked"
    /\ appliedGen' = [appliedGen EXCEPT ![c] = inFlight[c].gen]
    /\ syncStatus' = [syncStatus EXCEPT ![c] =
           IF compState[c] # "running" THEN "idle"
           ELSE IF inFlight[c].gen = durableGen THEN "synced"
           ELSE "pending"]
    /\ inFlight' = [inFlight EXCEPT ![c] = IdleDelivery]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, orphan, removedAfterRevoke, faults>>

ObserveAnyDeliveryOk == \E c \in Computers : ObserveDeliveryOk(c)

\* Delivery fails (SSH disconnect, timeout, or write failure before/after commit).
DropDelivery(c) ==
    /\ faults < MaxFaults
    /\ inFlight[c].phase \in {"sending", "staged", "acked"}
    /\ faults' = faults + 1
    /\ inFlight' = [inFlight EXCEPT ![c].phase = "failed"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, syncStatus,
                   orphan, removedAfterRevoke>>

DropAnyDelivery == \E c \in Computers : DropDelivery(c)

\* Engine sees the failed delivery, surfaces `failed` on the computer, and keeps
\* appliedGen unchanged so the reconciler retries.
ObserveDeliveryFail(c) ==
    /\ engine = "up"
    /\ inFlight[c].phase = "failed"
    /\ inFlight' = [inFlight EXCEPT ![c] = IdleDelivery]
    /\ syncStatus' = [syncStatus EXCEPT ![c] =
           IF compState[c] = "running" THEN "failed" ELSE "idle"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, orphan,
                   removedAfterRevoke, faults>>

ObserveAnyDeliveryFail == \E c \in Computers : ObserveDeliveryFail(c)

\* ---------------------------------------------------------------------------
\* Orphaned SSH delivery left behind by CrashEngine (fenced by guestGen)
\* ---------------------------------------------------------------------------

\* An orphaned delivery whose generation is still current (>= guestGen) commits.
CommitOrphan(c) ==
    /\ compState[c] = "running"
    /\ orphan[c].active
    /\ orphan[c].gen >= guestGen[c]
    /\ guestKeys' = [guestKeys EXCEPT ![c] = orphan[c].keys]
    /\ guestGen' = [guestGen EXCEPT ![c] = orphan[c].gen]
    /\ removedAfterRevoke' = [removedAfterRevoke EXCEPT ![c] =
           @ \cup {k \in revoked : orphan[c].gen >= revokeGen[k] /\ k \notin orphan[c].keys}]
    /\ orphan' = [orphan EXCEPT ![c] = NoOrphan]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, appliedGen, syncStatus, inFlight, faults>>

CommitAnyOrphan == \E c \in Computers : CommitOrphan(c)

\* A stale orphaned delivery (gen < guestGen) is fenced out by the guest lock
\* and generation check, leaving authorized_keys untouched.
FenceStaleOrphan(c) ==
    /\ compState[c] = "running"
    /\ orphan[c].active
    /\ orphan[c].gen < guestGen[c]
    /\ orphan' = [orphan EXCEPT ![c] = NoOrphan]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, engine, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, syncStatus,
                   inFlight, removedAfterRevoke, faults>>

FenceAnyStaleOrphan == \E c \in Computers : FenceStaleOrphan(c)

\* ---------------------------------------------------------------------------
\* Host engine crash and restart
\* ---------------------------------------------------------------------------

CrashEngine ==
    /\ engine = "up"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ engine' = "down"
    \* Volatile delivery state is lost; any SSH delivery already in flight may
    \* survive as an orphan child racing a restarted engine.
    /\ orphan' = [c \in Computers |->
           IF inFlight[c].phase \in {"sending", "staged"}
           THEN [active |-> TRUE, gen |-> inFlight[c].gen, keys |-> inFlight[c].keys]
           ELSE orphan[c]]
    /\ inFlight' = [c \in Computers |-> IdleDelivery]
    /\ appliedGen' = [c \in Computers |-> 0]
    /\ syncStatus' = [c \in Computers |-> "idle"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, compState,
                   c1StoppedOnce, guestKeys, guestGen, removedAfterRevoke>>

RestartEngine ==
    /\ engine = "down"
    /\ engine' = "up"
    /\ syncStatus' = [c \in Computers |->
           IF compState[c] = "running" THEN "pending" ELSE "idle"]
    /\ UNCHANGED <<durableKeys, durableGen, authorizedEver, revoked, revokeGen,
                   snapshots, prepLock, prepOps, busyObserved, compState,
                   c1StoppedOnce, guestKeys, guestGen, appliedGen, inFlight,
                   orphan, removedAfterRevoke, faults>>

Quiescent ==
    /\ WorkloadDone
    /\ UNCHANGED vars

Next ==
    \/ AcquirePrepLock
    \/ ReleasePrepLock
    \/ MutationBusy
    \/ AuthorizeK2
    \/ RevokeK1
    \/ StartAnyComputer
    \/ FinishAnyBoot
    \/ StopC1
    \/ StartAnyDelivery
    \/ StageAnyGuest
    \/ CommitAnyGuest
    \/ ObserveAnyDeliveryOk
    \/ DropAnyDelivery
    \/ ObserveAnyDeliveryFail
    \/ CommitAnyOrphan
    \/ FenceAnyStaleOrphan
    \/ CrashEngine
    \/ RestartEngine
    \/ Quiescent

Fairness ==
    /\ WF_vars(ReleasePrepLock)
    /\ WF_vars(AuthorizeK2)
    /\ WF_vars(RevokeK1)
    /\ WF_vars(RestartEngine)
    /\ \A c \in Computers :
           /\ WF_vars(StartComputer(c))
           /\ WF_vars(FinishBoot(c))
           /\ WF_vars(StartDelivery(c))
           /\ WF_vars(StageOnGuest(c))
           /\ WF_vars(CommitOnGuest(c))
           /\ WF_vars(ObserveDeliveryOk(c))
           /\ WF_vars(ObserveDeliveryFail(c))
           /\ WF_vars(CommitOrphan(c))
           /\ WF_vars(FenceStaleOrphan(c))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Safety invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ durableKeys \subseteq ClientKeys
    /\ durableGen \in 1..MaxGen
    /\ authorizedEver \subseteq ClientKeys
    /\ revoked \subseteq ClientKeys
    /\ \A k \in ClientKeys : revokeGen[k] \in 0..MaxGen
    /\ snapshots \subseteq (SUBSET AllKeys)
    /\ prepLock \in {"free", "image_prep"}
    /\ prepOps \in 0..MaxPrepOps
    /\ busyObserved \in BOOLEAN
    /\ engine \in {"up", "down"}
    /\ \A c \in Computers :
           /\ compState[c] \in {"stopped", "starting", "running"}
           /\ guestKeys[c] \subseteq AllKeys
           /\ guestGen[c] \in 0..durableGen
           /\ appliedGen[c] \in 0..durableGen
           /\ syncStatus[c] \in {"idle", "pending", "syncing", "synced", "failed"}
           /\ inFlight[c].phase \in {"idle", "sending", "staged", "acked", "failed"}
           /\ inFlight[c].gen \in 0..durableGen
           /\ inFlight[c].keys \subseteq AllKeys
           /\ orphan[c].active \in BOOLEAN
           /\ orphan[c].gen \in 0..durableGen
           /\ orphan[c].keys \subseteq AllKeys
           /\ removedAfterRevoke[c] \subseteq revoked
    /\ c1StoppedOnce \in BOOLEAN
    /\ faults \in 0..MaxFaults

\* The host's own key is never removed from any computer or any delivery payload.
HostKeyNeverRemoved ==
    \A c \in Computers :
        /\ HostKey \in guestKeys[c]
        /\ inFlight[c].phase # "idle" => HostKey \in inFlight[c].keys
        /\ orphan[c].active => HostKey \in orphan[c].keys

\* Every computer's authorized_keys is always a whole durable snapshot (never torn).
AtomicWholeListOnly ==
    \A c \in Computers : guestKeys[c] \in snapshots

\* No delivery created at or after a key's revocation ever carries that revoked key.
NoRevokedKeyStartedInDelivery ==
    \A c \in Computers, k \in revoked :
        (inFlight[c].phase # "idle" /\ inFlight[c].gen >= revokeGen[k]) =>
            k \notin inFlight[c].keys

\* Once a revoked key has been removed from a computer, it is never delivered again,
\* even across engine crashes, orphaned deliveries, restarts, or computer stop/starts.
RevokedNeverReintroduced ==
    \A c \in Computers : \A k \in removedAfterRevoke[c] :
        k \notin guestKeys[c]

\* A computer marked synced actually holds the exact current durable key list.
SyncedMatchesDurable ==
    \A c \in Computers :
        (engine = "up" /\ compState[c] = "running" /\ syncStatus[c] = "synced") =>
            /\ appliedGen[c] = durableGen
            /\ guestGen[c] = durableGen
            /\ guestKeys[c] = {HostKey} \cup durableKeys

\* When the engine is up and a running computer is behind durableGen, its status
\* is never silently synced or idle (pending, syncing, or failed is shown).
FailedOrPendingVisible ==
    \A c \in Computers :
        (engine = "up" /\ compState[c] = "running" /\ appliedGen[c] < durableGen) =>
            syncStatus[c] \in {"pending", "syncing", "failed"}

\* ---------------------------------------------------------------------------
\* Temporal liveness and no-fault progress witness
\* ---------------------------------------------------------------------------

\* Every running computer (including one that started during a change) ends up
\* synced to the exact post-change list, with k2 admitted and k1 refused.
EventuallyAllConverge ==
    <>[](\A c \in Computers :
             /\ compState[c] = "running"
             /\ syncStatus[c] = "synced"
             /\ guestKeys[c] = {HostKey, "k2"}
             /\ "k1" \notin guestKeys[c])

\* A failed delivery is never dropped: it always recovers to synced.
FailedDeliveryEventuallyRetried ==
    \A c \in Computers : ((syncStatus[c] = "failed") ~> (syncStatus[c] = "synced"))

\* No-fault progress witness: with zero faults, both devices' changes complete
\* and converge on both the pre-existing computer and the started computer.
NoFaultProgress ==
    [](faults = 0) =>
        <>(\A c \in Computers :
               /\ compState[c] = "running"
               /\ syncStatus[c] = "synced"
               /\ guestKeys[c] = {HostKey, "k2"}
               /\ "k1" \notin guestKeys[c])

=============================================================================
