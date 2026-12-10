-------------------------- MODULE RecipeBuildCache --------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Hosts, Callers, MaxFaults

VARIABLES host, power, callers, holders, guest, stage, cache, identities, faults

vars == <<host, power, callers, holders, guest, stage, cache, identities, faults>>
EmptyDisk == [bytes |-> "absent", pure |-> FALSE, identity |-> FALSE]
EmptyId == [machine |-> 0, ssh |-> 0, seed |-> 0]
FreshId(w) == [machine |-> w, ssh |-> w, seed |-> w]
EmptyClone == [step |-> "idle", privateId |-> EmptyId]
DownGuest == [step |-> "down", isolated |-> TRUE, secrets |-> FALSE,
              hostMount |-> FALSE, egress |-> "pinned"]
DiskStages == {"absent", "partial", "built", "stripped", "flushed", "abandoned"}
DiskType == [bytes : DiskStages, pure : BOOLEAN, identity : BOOLEAN]
OwnerStages == {"inspect", "build", "publish"}
CallerStages == OwnerStages \cup
    {"idle", "waiting", "clone", "copied", "identified", "killed", "done"}
IdType == [machine : Callers \cup {0}, ssh : Callers \cup {0}, seed : Callers \cup {0}]

Init ==
    /\ host \in Hosts
    /\ power = "up"
    /\ callers = [w \in Callers |-> EmptyClone]
    /\ holders = {}
    /\ guest = DownGuest
    /\ stage = EmptyDisk
    /\ cache = [disk |-> EmptyDisk, durable |-> FALSE]
    /\ identities = [w \in Callers |-> EmptyId]
    /\ faults = 0

\* Both callers carry the same approved TOML recipe and version lock. The
\* engine on the selected host owns this cache key and its exclusive lock.
RequestCreate(w) ==
    /\ power = "up"
    /\ callers[w].step = "idle"
    /\ callers' = [callers EXCEPT ![w].step = "waiting"]
    /\ UNCHANGED <<host, power, holders, guest, stage, cache, identities, faults>>

AcquireLock(w) ==
    /\ callers[w].step = "waiting"
    /\ holders = {}
    /\ holders' = holders \cup {w}
    /\ callers' = [callers EXCEPT ![w].step = "inspect"]
    /\ UNCHANGED <<host, power, guest, stage, cache, identities, faults>>

\* A replacement owner reaps the previous guest before discarding its disk.
StopOrphan(w) ==
    /\ holders = {w}
    /\ callers[w].step = "inspect"
    /\ guest.step \notin {"down", "reap"}
    /\ guest' = [guest EXCEPT !.step = "reap"]
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities, faults>>

OrphanExit ==
    /\ guest.step = "reap"
    /\ guest' = DownGuest
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities, faults>>

DiscardStage(w) ==
    /\ holders = {w}
    /\ callers[w].step = "inspect"
    /\ guest.step = "down"
    /\ stage.bytes # "absent"
    /\ stage' = EmptyDisk
    /\ UNCHANGED <<host, power, callers, holders, guest, cache, identities, faults>>

RequestBuildGuest(w) ==
    /\ holders = {w}
    /\ callers[w].step = "inspect"
    /\ guest.step = "down"
    /\ stage.bytes = "absent"
    /\ cache.disk.bytes = "absent"
    /\ callers' = [callers EXCEPT ![w].step = "build"]
    /\ guest' = [DownGuest EXCEPT !.step = "bootRequested"]
    /\ stage' = [EmptyDisk EXCEPT !.bytes = "partial", !.identity = TRUE]
    /\ UNCHANGED <<host, power, holders, cache, identities, faults>>

BootBlankGuest ==
    /\ guest.step = "bootRequested"
    /\ guest' = [guest EXCEPT !.step = "blank"]
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities, faults>>

EvaluatePureNix ==
    /\ guest.step = "blank"
    /\ guest' = [guest EXCEPT !.step = "evaluated"]
    /\ stage' = [stage EXCEPT !.pure = TRUE]
    /\ UNCHANGED <<host, power, callers, holders, cache, identities, faults>>

BuildPinnedOutputs ==
    /\ guest.step = "evaluated"
    /\ guest' = [guest EXCEPT !.step = "buildReady"]
    /\ stage' = [stage EXCEPT !.bytes = "built"]
    /\ UNCHANGED <<host, power, callers, holders, cache, identities, faults>>

RequestGuestShutdown(w) ==
    /\ holders = {w}
    /\ callers[w].step = "build"
    /\ guest.step = "buildReady"
    /\ guest' = [guest EXCEPT !.step = "shutdownRequested"]
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities, faults>>

GuestCleanExit ==
    /\ guest.step = "shutdownRequested"
    /\ guest' = [guest EXCEPT !.step = "exited"]
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities, faults>>

StripIdentity(w) ==
    /\ holders = {w}
    /\ callers[w].step = "build"
    /\ guest.step = "exited"
    /\ stage.bytes = "built"
    /\ guest' = DownGuest
    /\ stage' = [stage EXCEPT !.bytes = "stripped", !.identity = FALSE]
    /\ callers' = [callers EXCEPT ![w].step = "publish"]
    /\ UNCHANGED <<host, power, holders, cache, identities, faults>>

FlushStage(w) ==
    /\ holders = {w}
    /\ callers[w].step = "publish"
    /\ stage.bytes = "stripped"
    /\ stage' = [stage EXCEPT !.bytes = "flushed"]
    /\ UNCHANGED <<host, power, callers, holders, guest, cache, identities, faults>>

PublishCache(w) ==
    /\ holders = {w}
    /\ callers[w].step = "publish"
    /\ stage.bytes = "flushed"
    /\ cache.disk.bytes = "absent"
    /\ cache' = [disk |-> stage, durable |-> FALSE]
    /\ stage' = EmptyDisk
    /\ UNCHANGED <<host, power, callers, holders, guest, identities, faults>>

\* Once rename makes the complete file visible, either this owner or a
\* replacement can sync the directory. A cache reader needs that sync.
SyncCacheDirectory(w) ==
    /\ holders = {w}
    /\ callers[w].step \in {"inspect", "publish"}
    /\ cache.disk.bytes # "absent"
    /\ ~cache.durable
    /\ cache' = [cache EXCEPT !.durable = TRUE]
    /\ UNCHANGED <<host, power, callers, holders, guest, stage, identities, faults>>

UseCacheAndUnlock(w) ==
    /\ holders = {w}
    /\ callers[w].step \in {"inspect", "publish"}
    /\ cache.durable
    /\ callers' = [callers EXCEPT ![w].step = "clone"]
    /\ holders' = {}
    /\ UNCHANGED <<host, power, guest, stage, cache, identities, faults>>

ClonePrivately(w) ==
    /\ callers[w].step = "clone"
    /\ callers' = [callers EXCEPT ![w].step = "copied"]
    /\ UNCHANGED <<host, power, holders, guest, stage, cache, identities, faults>>

AssignIdentity(w) ==
    /\ callers[w].step = "copied"
    /\ callers' = [callers EXCEPT ![w].step = "identified", ![w].privateId = FreshId(w)]
    /\ UNCHANGED <<host, power, holders, guest, stage, cache, identities, faults>>

CommitComputer(w) ==
    /\ callers[w].step = "identified"
    /\ callers' = [callers EXCEPT ![w] = [EmptyClone EXCEPT !.step = "done"]]
    /\ identities' = [identities EXCEPT ![w] = callers[w].privateId]
    /\ UNCHANGED <<host, power, holders, guest, stage, cache, faults>>

KillGuest ==
    /\ guest.step \in {"bootRequested", "blank", "evaluated", "buildReady", "shutdownRequested"}
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ guest' = [guest EXCEPT !.step = "failed"]
    /\ UNCHANGED <<host, power, callers, holders, stage, cache, identities>>

RecoverGuestFailure(w) ==
    /\ holders = {w}
    /\ callers[w].step = "build"
    /\ guest.step = "failed"
    /\ guest' = DownGuest
    /\ callers' = [callers EXCEPT ![w].step = "inspect"]
    /\ UNCHANGED <<host, power, holders, stage, cache, identities, faults>>

KillCaller(w) ==
    /\ callers[w].step \notin {"idle", "killed", "done"}
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ holders' = holders \ {w}
    /\ callers' = [callers EXCEPT ![w] = [EmptyClone EXCEPT !.step = "killed"]]
    /\ UNCHANGED <<host, power, guest, stage, cache, identities>>

\* A reboot may keep or lose the directory entry for a rename that had not
\* been synced. The flushed bytes of any surviving entry remain complete.
PowerLoss(keepRename) ==
    /\ power = "up"
    /\ power' = "down"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ holders' = {}
    /\ guest' = DownGuest
    /\ callers' = [w \in Callers |->
           IF callers[w].step \in {"idle", "done"} THEN callers[w]
           ELSE [EmptyClone EXCEPT !.step = "killed"]]
    /\ cache' = IF cache.durable \/ keepRename THEN cache
                ELSE [disk |-> EmptyDisk, durable |-> FALSE]
    /\ stage' = IF stage.bytes = "absent" THEN stage
                ELSE [stage EXCEPT !.bytes = "abandoned"]
    /\ UNCHANGED <<host, identities>>

RestartHost ==
    /\ power = "down"
    /\ power' = "up"
    /\ UNCHANGED <<host, callers, holders, guest, stage, cache, identities, faults>>

RetryCaller(w) ==
    /\ power = "up"
    /\ callers[w].step = "killed"
    /\ callers' = [callers EXCEPT ![w].step = "waiting"]
    /\ UNCHANGED <<host, power, holders, guest, stage, cache, identities, faults>>

EachCallerStamps == \A w \in Callers : callers[w].step = "done"

AllDone ==
    /\ power = "up"
    /\ EachCallerStamps
    /\ UNCHANGED vars

RequestCreateAny == \E w \in Callers : RequestCreate(w)
AcquireLockAny == \E w \in Callers : AcquireLock(w)
StopOrphanAny == \E w \in Callers : StopOrphan(w)
DiscardStageAny == \E w \in Callers : DiscardStage(w)
RequestBuildGuestAny == \E w \in Callers : RequestBuildGuest(w)
RequestGuestShutdownAny == \E w \in Callers : RequestGuestShutdown(w)
StripIdentityAny == \E w \in Callers : StripIdentity(w)
FlushStageAny == \E w \in Callers : FlushStage(w)
PublishCacheAny == \E w \in Callers : PublishCache(w)
SyncCacheDirectoryAny == \E w \in Callers : SyncCacheDirectory(w)
UseCacheAndUnlockAny == \E w \in Callers : UseCacheAndUnlock(w)
ClonePrivatelyAny == \E w \in Callers : ClonePrivately(w)
AssignIdentityAny == \E w \in Callers : AssignIdentity(w)
CommitComputerAny == \E w \in Callers : CommitComputer(w)
RecoverGuestFailureAny == \E w \in Callers : RecoverGuestFailure(w)
KillCallerAny == \E w \in Callers : KillCaller(w)
PowerLossAny == \E keepRename \in BOOLEAN : PowerLoss(keepRename)
RetryCallerAny == \E w \in Callers : RetryCaller(w)

Next ==
    \/ RequestCreateAny \/ AcquireLockAny \/ StopOrphanAny \/ OrphanExit
    \/ DiscardStageAny \/ RequestBuildGuestAny \/ BootBlankGuest \/ EvaluatePureNix
    \/ BuildPinnedOutputs \/ RequestGuestShutdownAny \/ GuestCleanExit
    \/ StripIdentityAny \/ FlushStageAny \/ PublishCacheAny \/ SyncCacheDirectoryAny
    \/ UseCacheAndUnlockAny \/ ClonePrivatelyAny \/ AssignIdentityAny \/ CommitComputerAny
    \/ KillGuest \/ RecoverGuestFailureAny \/ KillCallerAny \/ PowerLossAny
    \/ RestartHost \/ RetryCallerAny \/ AllDone

Fairness ==
    /\ WF_vars(BootBlankGuest) /\ WF_vars(EvaluatePureNix) /\ WF_vars(BuildPinnedOutputs)
    /\ WF_vars(GuestCleanExit) /\ WF_vars(OrphanExit) /\ WF_vars(RestartHost)
    /\ \A w \in Callers :
           /\ WF_vars(RequestCreate(w)) /\ WF_vars(AcquireLock(w))
           /\ WF_vars(StopOrphan(w)) /\ WF_vars(DiscardStage(w))
           /\ WF_vars(RequestBuildGuest(w)) /\ WF_vars(RequestGuestShutdown(w))
           /\ WF_vars(StripIdentity(w)) /\ WF_vars(FlushStage(w)) /\ WF_vars(PublishCache(w))
           /\ WF_vars(SyncCacheDirectory(w)) /\ WF_vars(UseCacheAndUnlock(w))
           /\ WF_vars(ClonePrivately(w)) /\ WF_vars(AssignIdentity(w))
           /\ WF_vars(CommitComputer(w)) /\ WF_vars(RecoverGuestFailure(w))
           /\ WF_vars(RetryCaller(w))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ host \in Hosts
    /\ power \in {"up", "down"}
    /\ callers \in [Callers -> [step : CallerStages, privateId : IdType]]
    /\ holders \subseteq Callers
    /\ guest \in [step : {"down", "bootRequested", "blank", "evaluated", "buildReady",
                           "shutdownRequested", "exited", "failed", "reap"},
                  isolated : BOOLEAN, secrets : BOOLEAN, hostMount : BOOLEAN,
                  egress : {"pinned", "unrestricted"}]
    /\ stage \in DiskType
    /\ cache \in [disk : DiskType, durable : BOOLEAN]
    /\ identities \in [Callers -> IdType]
    /\ faults \in 0..MaxFaults

NoPartialCacheVisible ==
    cache.disk.bytes = "absent" \/ (cache.disk.bytes = "flushed" /\ cache.disk.pure /\ ~cache.disk.identity)

NoSecretsInBuildComputer ==
    guest.step # "down" =>
        guest.isolated /\ ~guest.secrets /\ ~guest.hostMount /\ guest.egress = "pinned"

UniqueIdentityPerStampedComputer ==
    /\ \A w \in Callers :
           IF callers[w].step = "done"
           THEN /\ identities[w].machine # 0
                /\ identities[w].ssh # 0
                /\ identities[w].seed # 0
           ELSE identities[w] = EmptyId
    /\ \A w, v \in Callers :
           w # v /\ callers[w].step = "done" /\ callers[v].step = "done" =>
               /\ identities[w].machine # identities[v].machine
               /\ identities[w].ssh # identities[v].ssh
               /\ identities[w].seed # identities[v].seed

MutualExclusionOnBuildLock ==
    /\ Cardinality(holders) <= 1
    /\ holders = {w \in Callers : callers[w].step \in OwnerStages}

NoCorruptCacheOnRecovery ==
    /\ cache.durable => cache.disk.bytes = "flushed" /\ cache.disk.pure /\ ~cache.disk.identity
    /\ \A w \in Callers :
           callers[w].step \in {"clone", "copied", "identified", "done"} => cache.durable

DurableCacheImmutable ==
    [][cache.durable => cache' = cache]_vars

EveryCreateEventuallyStamps ==
    \A w \in Callers : (callers[w].step # "idle") ~> (callers[w].step = "done")

NoFaultProgress == [](faults = 0) => <>(cache.durable /\ EachCallerStamps)

=============================================================================
