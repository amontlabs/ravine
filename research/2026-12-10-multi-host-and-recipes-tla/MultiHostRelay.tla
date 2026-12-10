--------------------------- MODULE MultiHostRelay ---------------------------
EXTENDS Naturals, Sequences

CONSTANTS MaxFaults, ExternalChanges

VARIABLES
    link, control, stream, call, engine, record, external, local, faults

vars == <<link, control, stream, call, engine, record, external, local, faults>>
BlankView == [power |-> "stopped", ssh |-> FALSE]
Views == [power : {"stopped", "running"}, ssh : BOOLEAN]
LastSeq == Len(record)
Shown == stream.view
Live == link.label = "live"
RemoteUsable == Live
Synced == Live /\ stream.follow /\ stream.cursor = LastSeq /\ Shown = record[LastSeq]

Change(view) ==
    IF view.power = "stopped"
    THEN [power |-> "running", ssh |-> TRUE]
    ELSE BlankView

Init ==
    /\ link = [wire |-> "closed", stage |-> "idle", label |-> "connecting",
               unavailable |-> FALSE]
    /\ control = [frame |-> "none", seq |-> 0, view |-> BlankView]
    /\ stream = [cursor |-> 0, view |-> BlankView, follow |-> FALSE,
                 frame |-> "none", seq |-> 0, viewOnWire |-> BlankView]
    /\ call = [status |-> "idle", sends |-> 0, request |-> FALSE,
               server |-> "fresh", answer |-> "none", evidence |-> "none",
               executions |-> 0]
    /\ engine = "up"
    /\ record = <<BlankView>>
    /\ external = 0
    /\ local = "ready"
    /\ faults = 0

\* The relay forwards ordered bytes on a single SSH channel. Stage tracks what
\* the Mac has heard; wire tracks the transport before the Mac detects its loss.
Dial ==
    /\ link.stage = "idle"
    /\ link' = [link EXCEPT !.wire = "dialing", !.stage = "dialing"]
    /\ UNCHANGED <<control, stream, call, engine, record, external, local, faults>>

OpenSsh ==
    /\ link.wire = "dialing"
    /\ engine = "up"
    /\ link' = [link EXCEPT !.wire = "open", !.stage = "hello"]
    /\ UNCHANGED <<control, stream, call, engine, record, external, local, faults>>

SendHello ==
    /\ link.wire = "open"
    /\ link.stage = "hello"
    /\ link' = [link EXCEPT !.stage = "awaitWelcome"]
    /\ control' = [control EXCEPT !.frame = "hello"]
    /\ UNCHANGED <<stream, call, engine, record, external, local, faults>>

AcceptVersion ==
    /\ link.wire = "open"
    /\ control.frame = "hello"
    /\ control' = [control EXCEPT !.frame = "welcome"]
    /\ UNCHANGED <<link, stream, call, engine, record, external, local, faults>>

RejectVersion ==
    /\ link.wire = "open"
    /\ control.frame = "hello"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ control' = [control EXCEPT !.frame = "versionUnsupported"]
    /\ UNCHANGED <<link, stream, call, engine, record, external, local>>

ReceiveWelcome ==
    /\ link.wire = "open"
    /\ control.frame = "welcome"
    /\ link' = [link EXCEPT !.stage = "snapshot"]
    /\ control' = [control EXCEPT !.frame = "none"]
    /\ UNCHANGED <<stream, call, engine, record, external, local, faults>>

Offline(label) ==
    /\ link' = [wire |-> "closed", stage |-> "backoff", label |-> label,
                unavailable |-> TRUE]
    /\ control' = [frame |-> "none", seq |-> 0, view |-> BlankView]
    /\ stream' = [stream EXCEPT !.follow = FALSE, !.frame = "none",
                  !.seq = 0, !.viewOnWire = BlankView]
    /\ call' = [call EXCEPT !.request = FALSE, !.answer = "none",
                !.status = IF call.status # "sent" THEN call.status
                           ELSE IF call.sends = 1 THEN "retry" ELSE "outcomeUnknown"]

ReceiveVersionRejection ==
    /\ link.wire = "open"
    /\ control.frame = "versionUnsupported"
    /\ Offline("versionUnsupported")
    /\ UNCHANGED <<engine, record, external, local, faults>>

BackoffElapsed ==
    /\ link.stage = "backoff"
    /\ link' = [link EXCEPT !.stage = "idle"]
    /\ UNCHANGED <<control, stream, call, engine, record, external, local, faults>>

SendSnapshot ==
    /\ link.wire = "open"
    /\ link.stage = "snapshot"
    /\ link' = [link EXCEPT !.stage = "awaitSnapshot"]
    /\ control' = [control EXCEPT !.frame = "snapshot"]
    /\ UNCHANGED <<stream, call, engine, record, external, local, faults>>

AnswerSnapshot ==
    /\ link.wire = "open"
    /\ control.frame = "snapshot"
    /\ control' = [frame |-> "state", seq |-> LastSeq, view |-> record[LastSeq]]
    /\ UNCHANGED <<link, stream, call, engine, record, external, local, faults>>

ReceiveSnapshot ==
    /\ link.wire = "open"
    /\ control.frame = "state"
    /\ link' = [link EXCEPT !.stage = "subscribe", !.label = "live",
                 !.unavailable = FALSE]
    /\ stream' = [stream EXCEPT !.cursor = control.seq, !.view = control.view]
    /\ control' = [frame |-> "none", seq |-> 0, view |-> BlankView]
    /\ UNCHANGED <<call, engine, record, external, local, faults>>

SendFollow ==
    /\ link.wire = "open"
    /\ link.stage = "subscribe"
    /\ link' = [link EXCEPT !.stage = "following"]
    /\ stream' = [stream EXCEPT !.frame = "follow", !.seq = stream.cursor]
    /\ UNCHANGED <<control, call, engine, record, external, local, faults>>

AcceptFollow ==
    /\ link.wire = "open"
    /\ stream.frame = "follow"
    /\ stream' = [stream EXCEPT !.follow = TRUE, !.frame = "none"]
    /\ UNCHANGED <<link, control, call, engine, record, external, local, faults>>

\* A one-event ring is enough to exercise both replay and a gap. The next
\* request is implicit while following; seq is also the engine's send cursor.
SendEvent ==
    /\ link.wire = "open"
    /\ stream.follow
    /\ stream.frame = "none"
    /\ LastSeq = stream.seq + 1
    /\ stream' = [stream EXCEPT !.frame = "event", !.seq = LastSeq,
                  !.viewOnWire = record[LastSeq]]
    /\ UNCHANGED <<link, control, call, engine, record, external, local, faults>>

ReceiveEvent ==
    /\ link.wire = "open"
    /\ stream.frame = "event"
    /\ stream.seq = stream.cursor + 1
    /\ stream' = [stream EXCEPT !.frame = "none", !.cursor = stream.seq,
                  !.view = stream.viewOnWire, !.viewOnWire = BlankView]
    /\ UNCHANGED <<link, control, call, engine, record, external, local, faults>>

SendResync ==
    /\ link.wire = "open"
    /\ stream.follow
    /\ stream.frame = "none"
    /\ LastSeq > stream.seq + 1
    /\ stream' = [stream EXCEPT !.frame = "resync", !.follow = FALSE]
    /\ UNCHANGED <<link, control, call, engine, record, external, local, faults>>

ReceiveResync ==
    /\ link.wire = "open"
    /\ stream.frame = "resync"
    /\ link' = [link EXCEPT !.stage = "snapshot", !.label = "resyncing"]
    /\ stream' = [stream EXCEPT !.frame = "none", !.seq = 0]
    /\ UNCHANGED <<control, call, engine, record, external, local, faults>>

\* Both sends carry the same (session, number, content). A duplicate while the
\* call is running attaches to the pending result through the request slot.
SendCall ==
    /\ link.wire = "open"
    /\ RemoteUsable
    /\ call.status = "idle"
    /\ call' = [call EXCEPT !.status = "sent", !.sends = 1, !.request = TRUE]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local, faults>>

RetryCall ==
    /\ link.wire = "open"
    /\ RemoteUsable
    /\ call.status = "retry"
    /\ call' = [call EXCEPT !.status = "sent", !.sends = 2, !.request = TRUE]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local, faults>>

AcceptCall ==
    /\ link.wire = "open"
    /\ call.request
    /\ call.server = "fresh"
    /\ call' = [call EXCEPT !.server = "accepted"]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local, faults>>

CommitCall ==
    /\ engine = "up"
    /\ call.server = "accepted"
    /\ record' = Append(record, Change(record[LastSeq]))
    /\ call' = [call EXCEPT !.server = "committed", !.executions = @ + 1]
    /\ UNCHANGED <<link, control, stream, engine, external, local, faults>>

ForgetReply ==
    /\ call.server = "committed"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ call' = [call EXCEPT !.server = "tooOld"]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local>>

SendCallReply ==
    /\ link.wire = "open"
    /\ call.request
    /\ call.server \in {"committed", "tooOld"}
    /\ call' = [call EXCEPT !.request = FALSE,
                  !.answer = IF call.server = "committed" THEN "result" ELSE "tooOld"]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local, faults>>

ReceiveCallReply ==
    /\ link.wire = "open"
    /\ call.status = "sent"
    /\ call.answer # "none"
    /\ call' = [call EXCEPT !.evidence = call.answer, !.answer = "none",
                  !.status = IF call.answer = "result" THEN "done" ELSE "outcomeUnknown"]
    /\ UNCHANGED <<link, control, stream, engine, record, external, local, faults>>

AdvanceDevbox ==
    /\ engine = "up"
    /\ external < ExternalChanges
    /\ external' = external + 1
    /\ record' = Append(record, Change(record[LastSeq]))
    /\ UNCHANGED <<link, control, stream, call, engine, local, faults>>

UseLocalEngine ==
    /\ local = "ready"
    /\ local' = "used"
    /\ UNCHANGED <<link, control, stream, call, engine, record, external, faults>>

CutWire ==
    /\ link' = [link EXCEPT !.wire = "broken"]
    /\ control' = [frame |-> "none", seq |-> 0, view |-> BlankView]
    /\ stream' = [stream EXCEPT !.follow = FALSE, !.frame = "none",
                  !.seq = 0, !.viewOnWire = BlankView]

DropSsh ==
    /\ link.wire \in {"dialing", "open"}
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ CutWire
    /\ call' = [call EXCEPT !.request = FALSE, !.answer = "none"]
    /\ UNCHANGED <<engine, record, external, local>>

ObserveEof ==
    /\ link.wire = "broken"
    /\ Offline("unreachable")
    /\ UNCHANGED <<engine, record, external, local, faults>>

\* A silent stall is observed by the connection or I/O deadline.
ExpireDeadline ==
    /\ link.wire \in {"dialing", "open"}
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ Offline("unreachable")
    /\ UNCHANGED <<engine, record, external, local>>

CrashEngine ==
    /\ engine = "up"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ engine' = "down"
    /\ IF link.wire \in {"dialing", "open"}
       THEN CutWire
       ELSE UNCHANGED <<link, control, stream>>
    /\ call' = [call EXCEPT !.request = FALSE, !.answer = "none",
                  !.server = IF call.server = "accepted" THEN "fresh" ELSE call.server]
    /\ UNCHANGED <<record, external, local>>

RestartEngine ==
    /\ engine = "down"
    /\ engine' = "up"
    /\ UNCHANGED <<link, control, stream, call, record, external, local, faults>>

WaitForEvents ==
    /\ Synced
    /\ UNCHANGED vars

Next ==
    \/ Dial \/ OpenSsh \/ SendHello \/ AcceptVersion \/ RejectVersion
    \/ ReceiveWelcome \/ ReceiveVersionRejection \/ BackoffElapsed
    \/ SendSnapshot \/ AnswerSnapshot \/ ReceiveSnapshot \/ SendFollow
    \/ AcceptFollow \/ SendEvent \/ ReceiveEvent \/ SendResync \/ ReceiveResync
    \/ SendCall \/ RetryCall \/ AcceptCall \/ CommitCall \/ ForgetReply
    \/ SendCallReply \/ ReceiveCallReply \/ AdvanceDevbox \/ UseLocalEngine
    \/ DropSsh \/ ObserveEof \/ ExpireDeadline \/ CrashEngine \/ RestartEngine
    \/ WaitForEvents

Fairness ==
    /\ WF_vars(Dial) /\ WF_vars(OpenSsh) /\ WF_vars(SendHello)
    /\ WF_vars(AcceptVersion) /\ WF_vars(ReceiveWelcome)
    /\ WF_vars(ReceiveVersionRejection) /\ WF_vars(BackoffElapsed)
    /\ WF_vars(SendSnapshot) /\ WF_vars(AnswerSnapshot) /\ WF_vars(ReceiveSnapshot)
    /\ WF_vars(SendFollow) /\ WF_vars(AcceptFollow)
    /\ WF_vars(SendEvent) /\ WF_vars(ReceiveEvent) /\ WF_vars(SendResync)
    /\ WF_vars(ReceiveResync) /\ WF_vars(ObserveEof) /\ WF_vars(RestartEngine)
    /\ WF_vars(SendCall) /\ WF_vars(RetryCall) /\ WF_vars(AcceptCall)
    /\ WF_vars(CommitCall) /\ WF_vars(SendCallReply) /\ WF_vars(ReceiveCallReply)
    /\ WF_vars(UseLocalEngine)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ link.wire \in {"closed", "dialing", "open", "broken"}
    /\ link.stage \in {"idle", "dialing", "hello", "awaitWelcome", "backoff",
                        "snapshot", "awaitSnapshot", "subscribe", "following"}
    /\ link.label \in {"connecting", "live", "resyncing", "unreachable", "versionUnsupported"}
    /\ link.unavailable \in BOOLEAN
    /\ control.frame \in {"none", "hello", "welcome", "versionUnsupported", "snapshot", "state"}
    /\ stream.frame \in {"none", "follow", "event", "resync"}
    /\ control.seq \in 0..LastSeq
    /\ stream.cursor \in 0..LastSeq
    /\ stream.seq \in 0..LastSeq
    /\ stream.follow \in BOOLEAN
    /\ control.view \in Views
    /\ Shown \in Views
    /\ stream.viewOnWire \in Views
    /\ call.status \in {"idle", "sent", "retry", "done", "outcomeUnknown"}
    /\ call.sends \in 0..2
    /\ call.request \in BOOLEAN
    /\ call.server \in {"fresh", "accepted", "committed", "tooOld"}
    /\ call.answer \in {"none", "result", "tooOld"}
    /\ call.evidence \in {"none", "result", "tooOld"}
    /\ call.executions \in 0..2
    /\ engine \in {"up", "down"}
    /\ LastSeq \in 1..(ExternalChanges + 3)
    /\ \A i \in 1..LastSeq : record[i] \in Views
    /\ external \in 0..ExternalChanges
    /\ local \in {"ready", "used"}
    /\ faults \in 0..MaxFaults

AppShowsOnlyRealStates ==
    /\ Live => stream.cursor > 0
    /\ stream.cursor > 0 => Shown = record[stream.cursor]

NoDuplicateCallExecution == call.executions <= 1

UnreachableHostExplicit ==
    /\ link.unavailable => /\ link.label \in {"unreachable", "versionUnsupported"}
                           /\ ~RemoteUsable
    /\ link.stage = "backoff" => link.unavailable
    /\ link.wire = "closed" /\ link.stage = "idle" /\ stream.cursor > 0 =>
           link.unavailable /\ ~RemoteUsable

OutcomeHonest ==
    /\ (call.status = "done") = (call.evidence = "result")
    /\ call.status = "done" => call.executions = 1
    /\ call.status = "outcomeUnknown" => call.sends > 0 /\ call.evidence # "result"
    /\ call.evidence = "tooOld" => call.status = "outcomeUnknown"
    /\ call.status \in {"done", "outcomeUnknown"} => ~call.request

EventuallyResynced == <>[]Synced
EventuallyCallSettled == (call.sends > 0) ~> (call.status \in {"done", "outcomeUnknown"})
EventuallyLocalUse == <>(local = "used")
NoFaultProgress == [](faults = 0) => <>(Synced /\ call.status = "done")

=============================================================================
