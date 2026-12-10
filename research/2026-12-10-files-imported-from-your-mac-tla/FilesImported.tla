---------------------------- MODULE FilesImported ----------------------------
(***************************************************************************)
(* Files imported from your Mac: a one-time copy of a Mac file or folder   *)
(* into a computer, asked for at setup (a copy-in) or later (an import).   *)
(*                                                                         *)
(* Actors, each able to crash or lag on its own:                           *)
(*  - the core, whose state is the engine's log (durable);                 *)
(*  - the engine's driver worker, which walks the Mac source and runs ssh  *)
(*    (volatile: lost on an engine crash);                                 *)
(*  - the Mac journal of staged imports (durable, written by the driver);  *)
(*  - the guest: its disk (durable) and the stage and commit scripts ssh   *)
(*    runs there (volatile: lost when the computer stops);                 *)
(*  - the ssh session between them, which can drop;                        *)
(*  - an agent inside the computer, which may create the destination.      *)
(*                                                                         *)
(* The protocol: the core holds the computer while an import is under way  *)
(* (no stop, pause, drop, restore or checkpoint starts on it). The driver  *)
(* walks the source pinned to its root, sends only what the filter keeps   *)
(* into a stage named by the import and a fresh attempt nonce, writes a    *)
(* Mac journal once the guest says the stage is whole, then asks the guest *)
(* to commit: mark "committing", rename the stage onto the destination     *)
(* with no replace, mark "done". A retry after an engine crash goes        *)
(* straight to the commit when the journal holds the import.               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Ids, MaxFaults

Attempts == 1..(MaxFaults + 1)
Keys == Ids \X Attempts
NoKey == <<0, 0>>

\* What a source holds: files the filter keeps, env files, Git-ignored files and a symlink whose
\* target is outside the chosen root.
Items == {"clean", "env", "ignored", "outside"}
\* What leaves the Mac by default.
Allowed == {"clean"}
\* What the walker sends.
Walk == Allowed

VARIABLES
    \* the core (durable, in the engine's log)
    cstate,     \* the computer's state as the core shows it
    op,         \* the operation under way on the computer
    pending,    \* a copy-in asked at setup, not yet started (an import id, or 0)
    cur,        \* the import under way (an id, or 0)
    nextId,     \* the next import id
    rec,        \* the record's line for each import
    recSent,    \* what that line says was sent
    exited,     \* the helper exited while the import held the computer
    \* the engine process
    engine,     \* "up" | "down"
    job,        \* the driver's job for the import under way (volatile)
    jobKey,     \* <<import, attempt>> the job streams or commits
    out,        \* the outcome the job reports
    tries,      \* attempts used per import (model bookkeeping for fresh nonces)
    \* the Mac journal (durable)
    jstaged,    \* imports whose stage the guest said is whole
    jkey,       \* the stage each names
    jitems,     \* what was sent into it
    \* the computer
    vm,         \* "up" | "down"
    conn,       \* the ssh session the driver waits on: "none" | "A" (stage) | "B" (commit)
    reply,      \* the answer on that session
    stage,      \* the guest's stage directories, by key
    stageItems, \* what each holds
    gA,         \* the stage script running in the guest (its key, or NoKey)
    gB,         \* the commit script running in the guest
    gBpc,       \* where the commit script is
    committing, \* the guest's committing markers, by key
    done,       \* the guest's done markers, by import
    dest,       \* each import's destination path: "absent" | "agent" | "imported"
    destItems,  \* what an imported destination holds
    \* faults
    faults,
    hadFault

core == <<cstate, op, pending, cur, nextId, rec, recSent, exited>>
drv == <<engine, job, jobKey, out, tries>>
jrn == <<jstaged, jkey, jitems>>
guest == <<vm, conn, reply, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>
vars == <<core, drv, jrn, guest, faults, hadFault>>

TypeOK ==
    /\ cstate \in {"none", "settingup", "stopped", "starting", "running", "stopping"}
    /\ op \in {"none", "setup", "start", "stop", "import"}
    /\ pending \in {0} \cup Ids
    /\ cur \in {0} \cup Ids
    /\ nextId \in 1..(Cardinality(Ids) + 1)
    /\ rec \in [Ids -> {"none", "done", "failed", "unknown"}]
    /\ recSent \in [Ids -> SUBSET Items]
    /\ exited \in BOOLEAN
    /\ engine \in {"up", "down"}
    /\ job \in {"idle", "A", "journal", "B", "reply"}
    /\ jobKey \in Keys \cup {NoKey}
    /\ out \in {"", "done", "failed", "unknown"}
    /\ tries \in [Ids -> 0..(MaxFaults + 1)]
    /\ jstaged \subseteq Ids
    /\ jkey \in [Ids -> Keys \cup {NoKey}]
    /\ jitems \in [Ids -> SUBSET Items]
    /\ vm \in {"up", "down"}
    /\ conn \in {"none", "A", "B"}
    /\ reply \in {"none", "ok", "destexists", "full", "nostage"}
    /\ stage \in [Keys -> {"none", "partial", "complete"}]
    /\ stageItems \in [Keys -> SUBSET Items]
    /\ gA \in Keys \cup {NoKey}
    /\ gB \in Keys \cup {NoKey}
    /\ gBpc \in {"check", "rename", "mark"}
    /\ committing \subseteq Keys
    /\ done \subseteq Ids
    /\ dest \in [Ids -> {"absent", "agent", "imported"}]
    /\ destItems \in [Ids -> SUBSET Items]
    /\ faults \in 0..MaxFaults
    /\ hadFault \in BOOLEAN

Init ==
    /\ cstate = "none" /\ op = "none" /\ pending = 0 /\ cur = 0 /\ nextId = 1
    /\ rec = [i \in Ids |-> "none"] /\ recSent = [i \in Ids |-> {}] /\ exited = FALSE
    /\ engine = "up" /\ job = "idle" /\ jobKey = NoKey /\ out = ""
    /\ tries = [i \in Ids |-> 0]
    /\ jstaged = {} /\ jkey = [i \in Ids |-> NoKey] /\ jitems = [i \in Ids |-> {}]
    /\ vm = "down" /\ conn = "none" /\ reply = "none"
    /\ stage = [k \in Keys |-> "none"] /\ stageItems = [k \in Keys |-> {}]
    /\ gA = NoKey /\ gB = NoKey /\ gBpc = "check"
    /\ committing = {} /\ done = {}
    /\ dest = [i \in Ids |-> "absent"] /\ destItems = [i \in Ids |-> {}]
    /\ faults = 0 /\ hadFault = FALSE

Fault == faults < MaxFaults /\ faults' = faults + 1 /\ hadFault' = TRUE

(***************************************************************************)
(* The core. It applies inputs only while the engine runs.                 *)
(***************************************************************************)

SetupPlain ==
    /\ engine = "up" /\ cstate = "none" /\ op = "none"
    /\ cstate' = "settingup" /\ op' = "setup"
    /\ UNCHANGED <<pending, cur, nextId, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

\* A setup that carries a copy-in reserves its import id at once: the copy-in is part of the call.
SetupWithCopyIn ==
    /\ engine = "up" /\ cstate = "none" /\ op = "none" /\ nextId \in Ids
    /\ cstate' = "settingup" /\ op' = "setup"
    /\ pending' = nextId /\ nextId' = nextId + 1
    /\ UNCHANGED <<cur, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

\* A setup done with a copy-in goes on with a start, in the same chain: no call fits between.
SetupOk ==
    /\ engine = "up" /\ op = "setup"
    /\ IF pending # 0
          THEN cstate' = "starting" /\ op' = "start"
          ELSE cstate' = "stopped" /\ op' = "none"
    /\ UNCHANGED <<pending, cur, nextId, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

SetupFail ==
    /\ engine = "up" /\ op = "setup" /\ Fault
    /\ cstate' = "none" /\ op' = "none" /\ pending' = 0
    /\ rec' = IF pending # 0 THEN [rec EXCEPT ![pending] = "failed"] ELSE rec
    /\ UNCHANGED <<cur, nextId, recSent, exited, drv, jrn, guest>>

UserStart ==
    /\ engine = "up" /\ cstate = "stopped" /\ op = "none"
    /\ cstate' = "starting" /\ op' = "start"
    /\ UNCHANGED <<pending, cur, nextId, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

\* A start done with a copy-in pending goes on with the import, in the same chain.
StartOk ==
    /\ engine = "up" /\ op = "start"
    /\ vm' = "up" /\ cstate' = "running"
    /\ IF pending # 0
          THEN op' = "import" /\ cur' = pending /\ pending' = 0
          ELSE op' = "none" /\ UNCHANGED <<cur, pending>>
    /\ UNCHANGED <<nextId, rec, recSent, exited, drv, jrn, faults, hadFault>>
    /\ UNCHANGED <<conn, reply, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

\* A start that fails ends its copy-in as failed: the record says the files were not imported.
StartFail ==
    /\ engine = "up" /\ op = "start" /\ Fault
    /\ cstate' = "stopped" /\ op' = "none" /\ pending' = 0
    /\ rec' = IF pending # 0 THEN [rec EXCEPT ![pending] = "failed"] ELSE rec
    /\ UNCHANGED <<cur, nextId, recSent, exited, drv, jrn, guest>>

\* An import is asked only of a running computer with nothing else under way on it.
UserImport ==
    /\ engine = "up" /\ cstate = "running" /\ op = "none" /\ nextId \in Ids
    /\ op' = "import" /\ cur' = nextId /\ nextId' = nextId + 1
    /\ UNCHANGED <<cstate, pending, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

\* The import holds the computer: a stop (and a pause, a drop, a restore) is refused while it is
\* under way.
UserStop ==
    /\ engine = "up" /\ cstate = "running" /\ op = "none"
    /\ cstate' = "stopping" /\ op' = "stop"
    /\ UNCHANGED <<pending, cur, nextId, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

StopOk ==
    /\ engine = "up" /\ op = "stop"
    /\ cstate' = "stopped" /\ op' = "none" /\ vm' = "down"
    /\ gA' = NoKey /\ gB' = NoKey /\ gBpc' = "check"
    /\ UNCHANGED <<pending, cur, nextId, rec, recSent, exited, drv, jrn, faults, hadFault>>
    /\ UNCHANGED <<conn, reply, stage, stageItems, committing, done, dest, destItems>>

\* The helper's exit, seen with nothing holding the computer.
HelperExitSeen ==
    /\ engine = "up" /\ vm = "down" /\ cstate = "running" /\ op = "none"
    /\ cstate' = "stopped"
    /\ UNCHANGED <<op, pending, cur, nextId, rec, recSent, exited, drv, jrn, guest, faults, hadFault>>

\* The helper's exit, seen while the import holds the computer: kept for the import's end.
HelperExitMarked ==
    /\ engine = "up" /\ vm = "down" /\ op = "import" /\ ~exited
    /\ exited' = TRUE
    /\ UNCHANGED <<cstate, op, pending, cur, nextId, rec, recSent, drv, jrn, guest, faults, hadFault>>

\* The driver's result: the record's line, written once, from the Mac's facts.
DriverResult ==
    /\ engine = "up" /\ op = "import" /\ job = "reply"
    /\ rec' = [rec EXCEPT ![cur] = out]
    /\ recSent' = [recSent EXCEPT ![cur] = IF out = "done" THEN jitems[cur] ELSE {}]
    /\ op' = "none" /\ cur' = 0
    /\ cstate' = IF exited THEN "stopped" ELSE cstate
    /\ exited' = FALSE
    /\ job' = "idle" /\ jobKey' = NoKey /\ out' = ""
    /\ UNCHANGED <<pending, nextId, engine, tries, jrn, guest, faults, hadFault>>

(***************************************************************************)
(* The driver, in the engine process.                                      *)
(***************************************************************************)

\* The core's effect for an import under way, issued again after every engine start. A journaled
\* import goes straight to its commit, on the stage the journal names; any other starts a stage
\* of its own under a fresh nonce.
Issue ==
    /\ engine = "up" /\ op = "import" /\ job = "idle"
    /\ IF cur \in jstaged
          THEN /\ job' = "B" /\ jobKey' = jkey[cur] /\ conn' = "B"
               /\ UNCHANGED tries
          ELSE /\ tries[cur] < MaxFaults + 1
               /\ tries' = [tries EXCEPT ![cur] = tries[cur] + 1]
               /\ job' = "A" /\ jobKey' = <<cur, tries[cur] + 1>> /\ conn' = "A"
    /\ reply' = "none"
    /\ UNCHANGED <<core, engine, out, jrn, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

MacGotA ==
    /\ engine = "up" /\ job = "A" /\ conn = "A" /\ reply = "ok"
    /\ job' = "journal" /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, out, tries, jrn, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

MacGotAFail ==
    /\ engine = "up" /\ job = "A" /\ conn = "A" /\ reply \in {"destexists", "full"}
    /\ job' = "reply" /\ out' = "failed" /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, tries, jrn, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

\* The journal is written (and flushed) before the commit is asked.
Journal ==
    /\ engine = "up" /\ job = "journal"
    /\ jstaged' = jstaged \cup {cur}
    /\ jkey' = [jkey EXCEPT ![cur] = jobKey]
    /\ jitems' = [jitems EXCEPT ![cur] = Walk]
    /\ job' = "B" /\ conn' = "B" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, out, tries, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

MacGotB ==
    /\ engine = "up" /\ job = "B" /\ conn = "B" /\ reply = "ok"
    /\ job' = "reply" /\ out' = "done" /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, tries, jrn, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

MacGotBFail ==
    /\ engine = "up" /\ job = "B" /\ conn = "B" /\ reply \in {"destexists", "nostage"}
    /\ job' = "reply" /\ out' = "failed" /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, tries, jrn, faults, hadFault>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

\* A file changed while it was read: the driver ends the stream, and nothing is committed.
SourceChanged ==
    /\ engine = "up" /\ job = "A" /\ conn = "A" /\ reply = "none" /\ Fault
    /\ job' = "reply" /\ out' = "failed" /\ conn' = "none"
    /\ UNCHANGED <<core, engine, jobKey, tries, jrn, reply>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

\* The session ends with no answer: dropped, or timed out by ssh's keepalive once the computer
\* stopped. A stage that ends so failed; a commit that ends so may have taken place.
LostSessionEnds ==
    /\ job' = "reply" /\ out' = IF job = "A" THEN "failed" ELSE "unknown"
    /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, engine, jobKey, tries, jrn>>
    /\ UNCHANGED <<vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

SessionDropped ==
    /\ engine = "up" /\ job \in {"A", "B"} /\ conn # "none" /\ Fault
    /\ LostSessionEnds

SessionTimedOut ==
    /\ engine = "up" /\ job \in {"A", "B"} /\ conn # "none" /\ vm = "down"
    /\ LostSessionEnds
    /\ UNCHANGED <<faults, hadFault>>

(***************************************************************************)
(* The guest's scripts. A reply reaches the driver only while the session  *)
(* that asked is still open.                                               *)
(***************************************************************************)

Answer(k, r) == IF conn # "none" /\ jobKey = k THEN reply' = r ELSE UNCHANGED reply

\* The stage script starts: it refuses a destination that exists, and clears stale stages of
\* imports no longer under way before it extracts into its own.
GuestBeginA ==
    /\ vm = "up" /\ conn = "A" /\ reply = "none" /\ gA = NoKey /\ stage[jobKey] = "none"
    /\ IF dest[jobKey[1]] # "absent"
          THEN /\ reply' = "destexists"
               /\ UNCHANGED <<gA, stage, stageItems>>
          ELSE /\ gA' = jobKey
               /\ stage' = [k \in Keys |-> IF k = jobKey THEN "partial" ELSE "none"]
               /\ stageItems' = [k \in Keys |-> IF k = jobKey THEN {} ELSE stageItems[k]]
               /\ UNCHANGED reply
    /\ UNCHANGED <<core, drv, jrn, vm, conn, gB, gBpc, committing, done, dest, destItems, faults, hadFault>>

\* The archive ended whole while the driver still streams to this script.
GuestStreamDone ==
    /\ vm = "up" /\ gA # NoKey /\ conn = "A" /\ jobKey = gA
    /\ stage' = [stage EXCEPT ![gA] = "complete"]
    /\ stageItems' = [stageItems EXCEPT ![gA] = Walk]
    /\ reply' = "ok" /\ gA' = NoKey
    /\ UNCHANGED <<core, drv, jrn, vm, conn, gB, gBpc, committing, done, dest, destItems, faults, hadFault>>

\* The archive was cut short (the driver ended the stream, or the engine went down): the script
\* removes its own stage, and only its own.
GuestStreamCut ==
    /\ vm = "up" /\ gA # NoKey /\ ~(conn = "A" /\ jobKey = gA)
    /\ stage' = [stage EXCEPT ![gA] = "none"]
    /\ gA' = NoKey
    /\ UNCHANGED <<core, drv, jrn, vm, conn, reply, stageItems, gB, gBpc, committing, done, dest, destItems, faults, hadFault>>

GuestDiskFull ==
    /\ vm = "up" /\ gA # NoKey /\ Fault
    /\ stage' = [stage EXCEPT ![gA] = "none"]
    /\ Answer(gA, "full")
    /\ gA' = NoKey
    /\ UNCHANGED <<core, drv, jrn, vm, conn, stageItems, gB, gBpc, committing, done, dest, destItems>>

GuestBeginB ==
    /\ vm = "up" /\ conn = "B" /\ reply = "none" /\ gB = NoKey
    /\ gB' = jobKey /\ gBpc' = "check"
    /\ UNCHANGED <<core, drv, jrn, vm, conn, reply, stage, stageItems, gA, committing, done, dest, destItems, faults, hadFault>>

EndB(r) == Answer(gB, r) /\ gB' = NoKey /\ gBpc' = "check"

\* Done already, or renamed before a crash: the commit is said done again. A whole stage is
\* committed only onto an absent destination.
GuestCheckB ==
    /\ vm = "up" /\ gB # NoKey /\ gBpc = "check"
    /\ CASE gB[1] \in done ->
                EndB("ok") /\ UNCHANGED <<committing, done>>
         [] gB \in committing /\ stage[gB] = "none" ->
                gBpc' = "mark" /\ UNCHANGED <<gB, reply, committing, done>>
         [] stage[gB] = "complete" /\ dest[gB[1]] = "absent" ->
                gBpc' = "rename" /\ committing' = committing \cup {gB} /\ UNCHANGED <<gB, reply, done>>
         [] stage[gB] = "complete" /\ dest[gB[1]] # "absent" ->
                EndB("destexists") /\ UNCHANGED <<committing, done>>
         [] OTHER ->
                EndB("nostage") /\ UNCHANGED <<committing, done>>
    /\ UNCHANGED <<core, drv, jrn, vm, conn, stage, stageItems, gA, dest, destItems, faults, hadFault>>

\* A rename that never replaces: it fails when something took the destination meanwhile.
GuestRename ==
    /\ vm = "up" /\ gB # NoKey /\ gBpc = "rename"
    /\ IF dest[gB[1]] = "absent"
          THEN /\ dest' = [dest EXCEPT ![gB[1]] = "imported"]
               /\ destItems' = [destItems EXCEPT ![gB[1]] = stageItems[gB]]
               /\ stage' = [stage EXCEPT ![gB] = "none"]
               /\ gBpc' = "mark"
               /\ UNCHANGED <<gB, reply, committing>>
          ELSE /\ EndB("destexists")
               /\ committing' = committing \ {gB}
               /\ UNCHANGED <<dest, destItems, stage>>
    /\ UNCHANGED <<core, drv, jrn, vm, conn, stageItems, gA, done, faults, hadFault>>

GuestMark ==
    /\ vm = "up" /\ gB # NoKey /\ gBpc = "mark"
    /\ done' = done \cup {gB[1]}
    /\ committing' = committing \ {gB}
    /\ EndB("ok")
    /\ UNCHANGED <<core, drv, jrn, vm, conn, stage, stageItems, gA, dest, destItems, faults, hadFault>>

\* A script whose session is gone may be hung up and killed by sshd before it ends, with no clean
\* up: a stage script leaves its partial stage, a commit script stops between two of its steps.
GuestHangUpA ==
    /\ vm = "up" /\ gA # NoKey /\ ~(conn = "A" /\ jobKey = gA)
    /\ gA' = NoKey
    /\ UNCHANGED <<core, drv, jrn, vm, conn, reply, stage, stageItems, gB, gBpc, committing, done, dest, destItems, faults, hadFault>>

GuestHangUpB ==
    /\ vm = "up" /\ gB # NoKey /\ ~(conn = "B" /\ jobKey = gB)
    /\ gB' = NoKey /\ gBpc' = "check"
    /\ UNCHANGED <<core, drv, jrn, vm, conn, reply, stage, stageItems, gA, committing, done, dest, destItems, faults, hadFault>>

(***************************************************************************)
(* Faults and outside actors.                                              *)
(***************************************************************************)

EngineCrash ==
    /\ engine = "up" /\ Fault
    /\ engine' = "down" /\ job' = "idle" /\ jobKey' = NoKey /\ out' = ""
    /\ conn' = "none" /\ reply' = "none"
    /\ UNCHANGED <<core, tries, jrn, vm, stage, stageItems, gA, gB, gBpc, committing, done, dest, destItems>>

EngineRestart ==
    /\ engine = "down"
    /\ engine' = "up"
    /\ UNCHANGED <<core, job, jobKey, out, tries, jrn, guest, faults, hadFault>>

\* The computer stops by itself (its helper or the VM ends): the scripts in it end with it.
ComputerCrash ==
    /\ vm = "up" /\ Fault
    /\ vm' = "down" /\ gA' = NoKey /\ gB' = NoKey /\ gBpc' = "check"
    /\ UNCHANGED <<core, drv, jrn, conn, reply, stage, stageItems, committing, done, dest, destItems>>

\* An agent inside makes a file at an import's destination path.
AgentTakesDest ==
    /\ vm = "up" /\ \E i \in Ids : dest[i] = "absent" /\ i < nextId
    /\ hadFault' = TRUE
    /\ \E i \in Ids :
          /\ dest[i] = "absent" /\ i < nextId
          /\ dest' = [dest EXCEPT ![i] = "agent"]
    /\ UNCHANGED <<core, drv, jrn, vm, conn, reply, stage, stageItems, gA, gB, gBpc, committing, done, destItems, faults>>

Next ==
    \/ SetupPlain \/ SetupWithCopyIn \/ SetupOk \/ SetupFail
    \/ UserStart \/ StartOk \/ StartFail \/ UserImport \/ UserStop \/ StopOk
    \/ HelperExitSeen \/ HelperExitMarked \/ DriverResult
    \/ Issue \/ MacGotA \/ MacGotAFail \/ Journal \/ MacGotB \/ MacGotBFail
    \/ SourceChanged \/ SessionDropped \/ SessionTimedOut
    \/ GuestBeginA \/ GuestStreamDone \/ GuestStreamCut \/ GuestDiskFull
    \/ GuestBeginB \/ GuestCheckB \/ GuestRename \/ GuestMark \/ GuestHangUpA \/ GuestHangUpB
    \/ EngineCrash \/ EngineRestart \/ ComputerCrash \/ AgentTakesDest

Fair ==
    /\ WF_vars(SetupOk) /\ WF_vars(StartOk) /\ WF_vars(StopOk)
    /\ WF_vars(HelperExitSeen) /\ WF_vars(HelperExitMarked) /\ WF_vars(DriverResult)
    /\ WF_vars(Issue) /\ WF_vars(MacGotA) /\ WF_vars(MacGotAFail) /\ WF_vars(Journal)
    /\ WF_vars(MacGotB) /\ WF_vars(MacGotBFail) /\ WF_vars(SessionTimedOut)
    /\ WF_vars(GuestBeginA) /\ WF_vars(GuestStreamDone) /\ WF_vars(GuestStreamCut)
    /\ WF_vars(GuestBeginB) /\ WF_vars(GuestCheckB) /\ WF_vars(GuestRename) /\ WF_vars(GuestMark)
    /\ WF_vars(EngineRestart)

Spec == Init /\ [][Next]_vars /\ Fair

(***************************************************************************)
(* Safety.                                                                 *)
(***************************************************************************)

\* nothing-shared-from-your-device, files-cross-only-by-channel: no env file, no Git-ignored file and
\* no target outside the root ever reaches the computer, staged or placed.
NothingSharedBeyondChosen ==
    /\ \A k \in Keys : stageItems[k] \subseteq Allowed
    /\ \A i \in Ids : destItems[i] \subseteq Allowed

\* A destination holds a whole import or nothing of one: a partial stage is never renamed.
DestinationWhole ==
    \A i \in Ids : dest[i] = "imported" => destItems[i] = Walk

\* The record says done only of a stage the Mac journaled and the guest said it placed, and its
\* summary is the Mac's own fact of what was sent.
DoneIsFactAndPlaced ==
    \A i \in Ids : rec[i] = "done" =>
        /\ i \in jstaged /\ recSent[i] = jitems[i] /\ i \in done /\ dest[i] = "imported"

\* A failed import placed nothing.
FailedPlacedNothing ==
    \A i \in Ids : rec[i] = "failed" => dest[i] # "imported"

\* While an import is under way, its computer is held running: no stop, pause, drop, restore or
\* checkpoint starts on it.
ImportHoldsComputer ==
    op = "import" => cstate = "running"

\* An import exists only from your call.
ImportOnlyAsked ==
    /\ \A i \in Ids : i >= nextId => rec[i] = "none" /\ dest[i] # "imported" /\ i \notin jstaged
    /\ cur # 0 => cur < nextId

Safety ==
    /\ TypeOK /\ NothingSharedBeyondChosen /\ DestinationWhole /\ DoneIsFactAndPlaced
    /\ FailedPlacedNothing /\ ImportHoldsComputer /\ ImportOnlyAsked

\* A destination something already holds is never replaced: not one an agent made, nor one an
\* earlier import placed.
DestinationNeverReplaced ==
    [][\A i \in Ids : dest[i] # "absent" => dest'[i] = dest[i]]_vars

\* The record's line of an import is written once.
RecordedOnce ==
    [][\A i \in Ids : rec[i] # "none" => rec'[i] = rec[i]]_vars

(***************************************************************************)
(* Liveness.                                                               *)
(***************************************************************************)

\* Every import asked, at setup or later, ends in the record: done, failed or unknown.
EveryImportEnds ==
    \A i \in Ids : (i < nextId) ~> (rec[i] # "none")

\* With no fault, every import asked is done.
NoFaultProgress ==
    \A i \in Ids : (i < nextId /\ ~hadFault) ~> (rec[i] = "done" \/ hadFault)

=============================================================================
