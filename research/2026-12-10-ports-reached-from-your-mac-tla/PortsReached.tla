----------------------------- MODULE PortsReached -----------------------------
(***************************************************************************)
(* Upfront protocol model for `ports-reached-from-your-mac`.               *)
(*                                                                         *)
(* One computer. The engine (core and durable state) keeps the port rows,  *)
(* the listeners its current helper last reported, the marks on them and   *)
(* your pre-grants, and gives each row a port of your Mac, the lowest      *)
(* free one. The helper (one process per run, of one generation) binds     *)
(* exactly the port it is asked for, releases it when asked, remembers     *)
(* every port id it closed or refused, and pushes what the guest agent     *)
(* says is listening. The guest is not trusted: its answer about a port    *)
(* flips at any time, whether a listener came or went or the agent lies.   *)
(* The driver sits in the engine's process: it sends each request on a     *)
(* connection of its own, hands the reply to the engine, and gives up on   *)
(* its deadline. Requests, replies, the latest report not yet read and     *)
(* the stop and start under way are explicit state. Crashes of the helper  *)
(* and of the engine, lost and late messages, refusals and deadlines are   *)
(* actions. Only the engine's, the driver's and the helper's own steps     *)
(* are fair; you, the guest and every fault are never forced.              *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  GuestPorts,   \* ports inside the computer, as numbers
  Reportable,   \* the guest ports the agent may report as listening
  HostPorts,    \* the ports of your Mac the engine gives, as numbers
  Ranges,       \* the ranges you may pre-grant, each a set of guest ports
  MaxId,        \* port ids the engine may hand out in one behaviour (stands for room in its tables)
  MaxGen,       \* helper generations: starts of the computer in one behaviour
  MaxFaults,    \* faults in one behaviour, engine crashes among them
  \* Rules of the protocol. All TRUE in the passing run; one set FALSE takes the rule away.
  CloseAtStop,  \* a stop asks the helper to close each open port (FALSE: their rows just go)
  GenFence,     \* a helper binds nothing for a request of another generation
  Tombstone,    \* a helper never binds a port id it closed or refused
  Level,        \* pre-grants are realised whenever a listener has no row (FALSE: only when first reported)
  KeepReports,  \* a report is taken while the run may go on (FALSE: only while the computer listens)
  MustClose,    \* a close you did not ask for is asked again until it holds (FALSE: the port is open again)
  CoveredOnly,  \* a report opens only a port a pre-grant covers (FALSE: any reported port)
  SendOpen      \* an open is sent to the helper (FALSE: the row is made and nothing is asked)

Ids == 1..MaxId

NoRow == [st |-> "none", gp |-> 0, hp |-> 0, by |-> "you", og |-> 0, must |-> FALSE, wait |-> FALSE, conf |-> FALSE]
NoRpt == [has |-> FALSE, g |-> 0, s |-> {}]

VARIABLES
  \* The engine's durable state.
  cs,        \* the computer's state
  before,    \* the state a stop under way started from
  gen,       \* the computer's helper generation
  rows,      \* port rows by id: st none|opening|open|closing, guest port, host port, who granted,
             \* and for a row being opened or closed its operation: the generation it was asked of,
             \* whether the close must hold, whether it waits to be asked again; and a ghost,
             \* `conf`: the helper answered ok to its open while the port was wanted
  nextId,    \* the next port id: ids are never handed out twice
  lst,       \* listeners: the guest ports the current helper last reported
  passed,    \* listeners passed over: not opened again until they go and come back, or you pre-grant them
  pg,        \* your pre-grants, a set of ranges
  \* In the engine's process, lost when it crashes.
  rep,       \* driver results not yet taken in
  rpt,       \* the latest report the driver holds that the engine has not read
  \* Between the processes.
  req,       \* requests sent to the helper and not yet read by it
  ctl,       \* the start or stop under way: none|start|started|stop|stop_ok|stop_failed|late
  exitPend,  \* the helper of the current generation exited and the engine has not been told
  \* The helper, and the guest behind it.
  hAlive,    \* a helper process runs; it is of the current generation
  bind,      \* its bindings: port id and port of your Mac
  tomb,      \* port ids it closed or refused
  hSync,     \* it pushed what the agent says on the connection it has (nothing, at its launch)
  agent,     \* the guest ports the guest agent says are listening
  \* Bookkeeping. `faults` bounds the faults of a behaviour; no action reads the other two.
  faults,    \* faults so far
  okOrigin,  \* per port id: created by you, or by a pre-grant of yours that covered it then
  shut       \* listeners whose port you closed, until they go, the run ends or you pre-grant them

engineVars == <<cs, before, gen, rows, nextId, lst, passed, pg>>
helperVars == <<hAlive, bind, tomb, hSync, agent>>
vars == <<cs, before, gen, rows, nextId, lst, passed, pg, rep, rpt, req, ctl, exitPend,
          hAlive, bind, tomb, hSync, agent, faults, okOrigin, shut>>

Listening(s) == s \in {"running", "paused"}             \* `moves.listens`
MayRunIn(s)  == s \notin {"stopped", "dropped"}          \* `mayRun`: a helper may run
Cov(G)       == UNION G
Lowest(S)    == CHOOSE h \in S : \A k \in S : h <= k
Live(rs)     == {i \in Ids : rs[i].st # "none"}
HasRowIn(rs, p) == \E i \in Live(rs) : rs[i].gp = p
FreeIn(rs)   == HostPorts \ {rs[i].hp : i \in Live(rs)}
Exists(i)    == rows[i].st # "none"
Bound(i)     == \E b \in bind : b.id = i
HelperMay(i) == rows[i].og = gen /\ MayRunIn(cs)         \* `helperMayHold`

OpenReq(i, rs)  == [k |-> "open", id |-> i, g |-> rs[i].og, hp |-> rs[i].hp]
CloseReq(i, rs) == [k |-> "close", id |-> i, g |-> rs[i].og, hp |-> 0]
NewRow(p, h, by) == [st |-> "opening", gp |-> p, hp |-> h, by |-> by, og |-> gen, must |-> FALSE, wait |-> FALSE, conf |-> FALSE]

\* The reply to request `m`. A request sent again is the same request: the helper may read it
\* once more, after the first copy was read.
Reply(m, out) == {[k |-> m.k, id |-> m.id, out |-> out]}

(***************************************************************************)
(* Realising pre-grants: every listener not passed over that a pre-grant   *)
(* covers and that has no row gets one, lowest guest port first, while     *)
(* the tables have room.                                                   *)
(***************************************************************************)
RECURSIVE Realise(_, _, _, _, _, _)
Realise(rs, nid, T, L, P, G) ==
  IF T = {} THEN [rows |-> rs, nid |-> nid, new |-> {}]
  ELSE LET p    == Lowest(T)
           want == /\ p \in L \ P
                   /\ (CoveredOnly => p \in Cov(G))
                   /\ ~HasRowIn(rs, p)
                   /\ FreeIn(rs) # {}
                   /\ nid <= MaxId
           rs2  == IF want THEN [rs EXCEPT ![nid] = NewRow(p, Lowest(FreeIn(rs)), "pre")] ELSE rs
           rest == Realise(rs2, IF want THEN nid + 1 ELSE nid, T \ {p}, L, P, G)
       IN [rows |-> rest.rows, nid |-> rest.nid, new |-> rest.new \cup (IF want THEN {nid} ELSE {})]

\* How an engine step ends: rows `rs`, listeners `L`, marks `P`, pre-grants `G`, the computer in
\* state `s`; `how` is "report", "grant" or "other"; `more` are the requests the step sends.
Commit(rs, L, P, G, s, how, more) ==
  LET go == Listening(s) /\ (Level \/ how # "other")
      r  == IF go THEN Realise(rs, nextId, GuestPorts, L, P, G) ELSE [rows |-> rs, nid |-> nextId, new |-> {}]
  IN /\ rows' = r.rows
     /\ nextId' = r.nid
     /\ lst' = L
     /\ passed' = IF Level \/ how = "other" THEN P ELSE L
     /\ pg' = G
     /\ okOrigin' = [i \in Ids |-> IF i \in r.new THEN r.rows[i].gp \in Cov(G) ELSE okOrigin[i]]
     /\ req' = req \cup more \cup (IF SendOpen THEN {OpenReq(i, r.rows) : i \in r.new} ELSE {})

Init ==
  /\ cs = "stopped" /\ before = "running" /\ gen = 0
  /\ rows = [i \in Ids |-> NoRow] /\ nextId = 1
  /\ lst = {} /\ passed = {} /\ pg = {}
  /\ rep = {} /\ rpt = NoRpt /\ req = {} /\ ctl = "none" /\ exitPend = FALSE
  /\ hAlive = FALSE /\ bind = {} /\ tomb = {} /\ hSync = FALSE /\ agent = {}
  /\ faults = 0 /\ okOrigin = [i \in Ids |-> TRUE] /\ shut = {}

(***************************************************************************)
(* You.                                                                    *)
(***************************************************************************)
\* `ports.open`: no listener is needed. The row takes the lowest free port of your Mac.
UOpen(p) ==
  /\ Listening(cs) /\ ~HasRowIn(rows, p) /\ FreeIn(rows) # {} /\ nextId <= MaxId
  /\ LET rs == [rows EXCEPT ![nextId] = NewRow(p, Lowest(FreeIn(rows)), "you")]
     IN /\ rows' = rs
        /\ req' = IF SendOpen THEN req \cup {OpenReq(nextId, rs)} ELSE req
  /\ nextId' = nextId + 1
  /\ UNCHANGED <<cs, before, gen, lst, passed, pg, rep, rpt, ctl, exitPend, helperVars,
                 faults, okOrigin, shut>>

\* `ports.close` of an open port. Its listener, if one is reported, is passed over.
UClose(i) ==
  /\ rows[i].st = "open"
  /\ LET rs == [rows EXCEPT ![i].st = "closing", ![i].og = gen]
         hit == {rows[i].gp} \cap lst
     IN /\ Commit(rs, lst, passed \cup hit, pg, cs, "other", {CloseReq(i, rs)})
        /\ shut' = shut \cup hit
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars, faults>>

\* `ports.grant`: refused when it overlaps a pre-grant. Its listeners are no longer passed over.
UGrant(R) ==
  /\ cs # "dropped" /\ R \cap Cov(pg) = {}
  /\ Commit(rows, lst, passed \ R, pg \cup {R}, cs, "grant", {})
  /\ shut' = shut \ R
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars, faults>>

\* `ports.revoke`: every open port the range opened is closed, and that close must hold. One
\* still being opened is closed when its open ends.
URevoke(R) ==
  /\ R \in pg
  /\ LET hit == {i \in Ids : rows[i].st = "open" /\ rows[i].by = "pre" /\ rows[i].gp \in R}
         rs  == [i \in Ids |-> IF i \in hit
                               THEN [rows[i] EXCEPT !.st = "closing", !.og = gen, !.must = TRUE]
                               ELSE rows[i]]
     IN Commit(rs, lst, passed, pg \ {R}, cs, "other", {CloseReq(i, rs) : i \in hit})
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars, faults, shut>>

\* Rows and bindings stay through a pause.
UPause ==
  /\ cs = "running" /\ cs' = "paused"
  /\ UNCHANGED <<before, gen, rows, nextId, lst, passed, pg, rep, rpt, req, ctl, exitPend,
                 helperVars, faults, okOrigin, shut>>

UResume ==
  /\ cs = "paused" /\ cs' = "running"
  /\ UNCHANGED <<before, gen, rows, nextId, lst, passed, pg, rep, rpt, req, ctl, exitPend,
                 helperVars, faults, okOrigin, shut>>

\* Each start launches the helper of the next generation.
UStart ==
  /\ cs = "stopped" /\ gen < MaxGen
  /\ cs' = "starting" /\ gen' = gen + 1 /\ ctl' = "start" /\ exitPend' = FALSE
  /\ UNCHANGED <<before, rows, nextId, lst, passed, pg, rep, rpt, req, helperVars,
                 faults, okOrigin, shut>>

\* The run ends for programs inside: the computer no longer listens. Its helper may outlive the
\* stop, so each open port is closed by an operation of its own.
UStop ==
  /\ cs \in {"running", "paused", "not_observed"}
  /\ before' = cs /\ cs' = "stopping" /\ ctl' = "stop"
  /\ LET open == {i \in Ids : rows[i].st = "open"}
         rs   == [i \in Ids |-> IF i \notin open THEN rows[i]
                                ELSE IF CloseAtStop
                                THEN [rows[i] EXCEPT !.st = "closing", !.og = gen, !.must = TRUE]
                                ELSE NoRow]
     IN /\ rows' = rs
        /\ req' = req \cup (IF CloseAtStop THEN {CloseReq(i, rs) : i \in open} ELSE {})
  /\ lst' = IF KeepReports THEN lst ELSE {}
  /\ passed' = IF KeepReports THEN passed ELSE {}
  /\ shut' = IF KeepReports THEN shut ELSE {}
  /\ UNCHANGED <<gen, nextId, pg, rep, rpt, exitPend, helperVars, faults, okOrigin>>

\* A stopped computer with nothing under way is dropped; its pre-grants go with it.
UDrop ==
  /\ cs = "stopped" /\ Live(rows) = {}
  /\ cs' = "dropped" /\ pg' = {} /\ ctl' = "none"
  /\ UNCHANGED <<before, gen, rows, nextId, lst, passed, rep, rpt, req, exitPend, helperVars,
                 faults, okOrigin, shut>>

(***************************************************************************)
(* The engine.                                                             *)
(***************************************************************************)
\* An open that did not leave its port open. One the helper may have bound, while that helper is
\* or may be the computer's, is closed by an operation of its own that must hold; the row of any
\* other goes. Its listener is passed over when the run goes on, so it is not tried again at once.
OpenNot(i, bound) ==
  LET cur     == rows[i].og = gen
      P2      == IF cur /\ Listening(cs) THEN passed \cup ({rows[i].gp} \cap lst) ELSE passed
      closeIt == bound /\ cur /\ MayRunIn(cs)
      rs      == IF closeIt THEN [rows EXCEPT ![i].st = "closing", ![i].must = TRUE]
                 ELSE [rows EXCEPT ![i] = NoRow]
  IN /\ Commit(rs, lst, P2, pg, cs, "other", IF closeIt THEN {CloseReq(i, rs)} ELSE {})
     /\ UNCHANGED shut

\* The helper answered ok: the port is open if the run that asked goes on and the port is still
\* wanted: yours, or one a pre-grant still covers.
OpenOk(i) ==
  IF /\ rows[i].og = gen /\ Listening(cs)
     /\ (rows[i].by = "you" \/ rows[i].gp \in Cov(pg))
  THEN /\ Commit([rows EXCEPT ![i].st = "open", ![i].og = 0, ![i].conf = TRUE], lst, passed, pg, cs, "other", {})
       /\ UNCHANGED shut
  ELSE OpenNot(i, TRUE)

CloseOk(i) ==
  /\ Commit([rows EXCEPT ![i] = NoRow], lst, passed, pg, cs, "other", {})
  /\ UNCHANGED shut

\* A close that failed or gave up. While its helper may hold the port it is asked again, when the
\* computer no longer listens or the close must hold: it was not you who asked, or no pre-grant
\* covers the port any more. A close you asked for of a port still wanted, which the helper still
\* holds, leaves it open. Any other row goes: its helper is gone.
CloseNot(i) ==
  LET must == MustClose /\ (rows[i].must \/ ~(rows[i].by = "you" \/ rows[i].gp \in Cov(pg)))
  IN /\ IF HelperMay(i) /\ (~Listening(cs) \/ must)
        THEN Commit([rows EXCEPT ![i].wait = TRUE], lst, passed, pg, cs, "other", {})
        ELSE IF HelperMay(i)
        THEN Commit([rows EXCEPT ![i].st = "open", ![i].og = 0, ![i].must = FALSE],
                    lst, passed, pg, cs, "other", {})
        ELSE Commit([rows EXCEPT ![i] = NoRow], lst, passed, pg, cs, "other", {})
     /\ UNCHANGED shut

Out(i)      == rows[i].st = "opening" \/ (rows[i].st = "closing" /\ ~rows[i].wait)
KindOf(i)   == IF rows[i].st = "opening" THEN "open" ELSE "close"
InFlight(i) == \/ \E m \in req : m.k = KindOf(i) /\ m.id = i
               \/ \E r \in rep : r.k = KindOf(i) /\ r.id = i
GaveUp(i)   == IF rows[i].st = "opening" THEN OpenNot(i, TRUE) ELSE CloseNot(i)

\* The engine takes a driver result in. One for an operation no longer under way changes nothing.
ERecv(r) ==
  /\ r \in rep /\ rep' = rep \ {r}
  /\ LET i == r.id
     IN IF (r.k = "open" /\ rows[i].st = "opening") \/ (r.k = "close" /\ rows[i].st = "closing")
        THEN IF r.k = "open"
             THEN IF r.out = "ok" THEN OpenOk(i) ELSE OpenNot(i, FALSE)
             ELSE IF r.out = "ok" THEN CloseOk(i) ELSE CloseNot(i)
        ELSE UNCHANGED <<rows, nextId, lst, passed, pg, okOrigin, req, shut>>
  /\ UNCHANGED <<cs, before, gen, rpt, ctl, exitPend, helperVars, faults>>
ERecvAny == \E r \in rep : ERecv(r)

\* The engine reads the latest report. One of another generation, or of a run that is over,
\* changes nothing. It replaces the listeners; marks of listeners that went go with them.
EReadReport ==
  /\ rpt.has /\ rpt' = NoRpt
  /\ IF rpt.g = gen /\ (IF KeepReports THEN MayRunIn(cs) ELSE Listening(cs))
     THEN /\ Commit(rows, rpt.s, passed \cap rpt.s, pg, cs, "report", {})
          /\ shut' = shut \cap rpt.s
     ELSE UNCHANGED <<rows, nextId, lst, passed, pg, okOrigin, req, shut>>
  /\ UNCHANGED <<cs, before, gen, rep, ctl, exitPend, helperVars, faults>>

\* Rows a run that is over leaves: open ports and closes waiting to be asked again go at once,
\* for the helper is gone; a port out with its driver is left to its operation.
RunOver(rs) ==
  [i \in Ids |-> IF rs[i].st = "open" \/ (rs[i].st = "closing" /\ rs[i].wait) THEN NoRow ELSE rs[i]]

\* `computer_exited` of the current generation, taken while no stop or start holds the computer.
EObserveExit ==
  /\ exitPend /\ cs \in {"running", "paused", "not_observed"}
  /\ cs' = "stopped" /\ exitPend' = FALSE
  /\ rows' = RunOver(rows) /\ lst' = {} /\ passed' = {} /\ shut' = {}
  /\ UNCHANGED <<before, gen, nextId, pg, rep, rpt, req, ctl, helperVars, faults, okOrigin>>

\* A close waiting to be asked again: asked again while its helper may hold the port, else ended.
ERetry(i) ==
  /\ rows[i].st = "closing" /\ rows[i].wait
  /\ IF HelperMay(i)
     THEN Commit([rows EXCEPT ![i].wait = FALSE], lst, passed, pg, cs, "other", {CloseReq(i, rows)})
     ELSE Commit([rows EXCEPT ![i] = NoRow], lst, passed, pg, cs, "other", {})
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars, faults, shut>>

\* The start ended with a helper running: what it reported meanwhile is realised now.
EStartEnd ==
  /\ ctl = "started" /\ cs = "starting"
  /\ cs' = "running" /\ ctl' = "none"
  /\ Commit(rows, lst, passed, pg, "running", "other", {})
  /\ UNCHANGED <<before, gen, rep, rpt, exitPend, helperVars, faults, shut>>

\* The stop ended: done, and the helper is gone; or failed, and the computer is where it was.
EStopEnd ==
  /\ ctl \in {"stop_ok", "stop_failed"} /\ cs = "stopping"
  /\ ctl' = "none" /\ before' = "running"
  /\ IF ctl = "stop_ok"
     THEN /\ cs' = "stopped" /\ exitPend' = FALSE
          /\ rows' = RunOver(rows) /\ lst' = {} /\ passed' = {} /\ shut' = {}
          /\ UNCHANGED <<nextId, pg, okOrigin, req>>
     ELSE /\ cs' = before
          /\ Commit(rows, lst, passed, pg, before, "other", {})
          /\ UNCHANGED <<exitPend, shut>>
  /\ UNCHANGED <<gen, rep, rpt, helperVars, faults>>

\* The engine crashes and starts again from its durable state. Driver results and the report it
\* had not read are lost; every operation is asked again; the helper pushes again on the new
\* connection. Requests already sent may still reach the helper.
ECrash ==
  /\ faults < MaxFaults /\ cs # "dropped"
  /\ faults' = faults + 1
  /\ rep' = {} /\ rpt' = NoRpt /\ hSync' = FALSE
  /\ LET rs == [i \in Ids |-> IF rows[i].st = "closing" THEN [rows[i] EXCEPT !.wait = FALSE] ELSE rows[i]]
     IN /\ rows' = rs
        /\ req' = req \cup {OpenReq(i, rs) : i \in {j \in Ids : rs[j].st = "opening"}}
                      \cup {CloseReq(i, rs) : i \in {j \in Ids : rs[j].st = "closing"}}
  /\ ctl' = IF cs = "starting" THEN "start" ELSE IF cs = "stopping" THEN "stop" ELSE ctl
  /\ UNCHANGED <<cs, before, gen, nextId, lst, passed, pg, exitPend, hAlive, bind, tomb, agent,
                 okOrigin, shut>>

(***************************************************************************)
(* The driver, in the engine's process.                                    *)
(***************************************************************************)
\* The driver launches the helper of the generation asked, unless it already runs.
DLaunch ==
  /\ ctl = "start" /\ ctl' = "started"
  /\ IF hAlive THEN UNCHANGED <<helperVars, exitPend>>
     ELSE /\ hAlive' = TRUE /\ bind' = {} /\ tomb' = {} /\ hSync' = TRUE /\ agent' = {}
          /\ exitPend' = FALSE
  /\ UNCHANGED <<engineVars, rep, rpt, req, faults, okOrigin, shut>>

\* Fault: the launch fails, no helper runs, and the computer is stopped as it was.
DStartFail ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ ctl = "start" /\ ~hAlive
  /\ cs' = "stopped" /\ ctl' = "none" /\ exitPend' = FALSE
  /\ lst' = {} /\ passed' = {} /\ shut' = {}
  /\ UNCHANGED <<before, gen, rows, nextId, pg, rep, rpt, req, helperVars, okOrigin>>

\* The helper is gone when the stop reaches it: the stop is done.
DStopGone ==
  /\ ctl \in {"stop", "late"} /\ ~hAlive
  /\ ctl' = IF ctl = "stop" THEN "stop_ok" ELSE "none"
  /\ UNCHANGED <<engineVars, rep, rpt, req, exitPend, helperVars, faults, okOrigin, shut>>

\* Fault: the stop gives up on its deadline. The helper may live on, so the computer is not
\* observed; the stop may still reach the helper later, or never.
DStopGiveUp ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ ctl \in {"stop", "stop_ok"} /\ cs = "stopping"
  /\ cs' = "not_observed" /\ before' = "running"
  /\ ctl' \in (IF ctl = "stop" THEN {"late", "none"} ELSE {"none"})
  /\ UNCHANGED <<gen, rows, nextId, lst, passed, pg, rep, rpt, req, exitPend, helperVars,
                 okOrigin, shut>>

\* The driver finds no helper to send a request to: an open failed, a port to close went with
\* its helper.
DHelperGone(m) ==
  /\ m \in req /\ ~hAlive
  /\ req' = req \ {m}
  /\ rep' = rep \cup Reply(m, IF m.k = "open" THEN "failed" ELSE "ok")
  /\ UNCHANGED <<engineVars, rpt, ctl, exitPend, helperVars, faults, okOrigin, shut>>
DHelperGoneAny == \E m \in req : DHelperGone(m)

\* The deadline of a call whose request or reply was lost passes: the driver gives up.
DGiveUpLost(i) ==
  /\ Out(i) /\ ~InFlight(i)
  /\ GaveUp(i)
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars, faults>>

\* Fault: the deadline passes while the request or its reply is still on its way.
DGiveUpEarly(i) ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ Out(i) /\ InFlight(i)
  /\ GaveUp(i)
  /\ UNCHANGED <<cs, before, gen, rep, rpt, ctl, exitPend, helperVars>>

(***************************************************************************)
(* The helper.                                                             *)
(***************************************************************************)
\* The helper reads a request. An open of its own generation binds exactly the port asked,
\* once per port id; a close releases, and the id is remembered.
HRecv(m) ==
  /\ m \in req /\ hAlive
  /\ req' = req \ {m}
  /\ IF m.k = "open"
     THEN IF GenFence /\ m.g # gen
          THEN /\ rep' = rep \cup Reply(m, "failed") /\ UNCHANGED <<bind, tomb>>
          ELSE IF \E b \in bind : b.id = m.id
          THEN /\ rep' = rep \cup Reply(m, "ok") /\ UNCHANGED <<bind, tomb>>
          ELSE IF (Tombstone /\ m.id \in tomb) \/ (\E b \in bind : b.hp = m.hp)
          THEN /\ rep' = rep \cup Reply(m, "failed")
               /\ tomb' = IF Tombstone THEN tomb \cup {m.id} ELSE tomb
               /\ UNCHANGED bind
          ELSE /\ rep' = rep \cup Reply(m, "ok")
               /\ bind' = bind \cup {[id |-> m.id, hp |-> m.hp]}
               /\ UNCHANGED tomb
     ELSE /\ rep' = rep \cup Reply(m, "ok")
          /\ bind' = {b \in bind : b.id # m.id}
          /\ tomb' = IF Tombstone THEN tomb \cup {m.id} ELSE tomb
  /\ UNCHANGED <<engineVars, rpt, ctl, exitPend, hAlive, hSync, agent, faults, okOrigin, shut>>
HRecvAny == \E m \in req : HRecv(m)

\* Fault: another program of your Mac holds the port. The helper refuses, and remembers it did.
HRefuse(m) ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ m \in req /\ hAlive /\ m.k = "open" /\ ~(\E b \in bind : b.id = m.id)
  /\ req' = req \ {m}
  /\ rep' = rep \cup Reply(m, "failed")
  /\ tomb' = IF Tombstone THEN tomb \cup {m.id} ELSE tomb
  /\ UNCHANGED <<engineVars, rpt, ctl, exitPend, hAlive, bind, hSync, agent, okOrigin, shut>>
HRefuseAny == \E m \in req : HRefuse(m)

\* Fault: the helper fails a close and keeps the binding.
HCloseRefuse(m) ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ m \in req /\ hAlive /\ m.k = "close" /\ (\E b \in bind : b.id = m.id)
  /\ req' = req \ {m}
  /\ rep' = rep \cup Reply(m, "failed")
  /\ UNCHANGED <<engineVars, rpt, ctl, exitPend, helperVars, okOrigin, shut>>
HCloseRefuseAny == \E m \in req : HCloseRefuse(m)

Die ==
  /\ hAlive' = FALSE /\ bind' = {} /\ tomb' = {} /\ hSync' = FALSE /\ agent' = {}
  /\ exitPend' = TRUE

\* The stop reaches the helper: it exits, and every binding goes with the process.
HStop ==
  /\ ctl \in {"stop", "late"} /\ hAlive
  /\ Die
  /\ ctl' = IF ctl = "stop" THEN "stop_ok" ELSE "none"
  /\ UNCHANGED <<engineVars, rep, rpt, req, faults, okOrigin, shut>>

\* Fault: the stop fails and the helper lives on.
HStopRefuse ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ ctl = "stop" /\ hAlive
  /\ ctl' = "stop_failed"
  /\ UNCHANGED <<engineVars, rep, rpt, req, exitPend, helperVars, okOrigin, shut>>

\* The helper pushes what the agent says again on a new connection. The driver keeps only the
\* latest set the engine has not read.
HPush ==
  /\ hAlive /\ ~hSync
  /\ rpt' = [has |-> TRUE, g |-> gen, s |-> agent] /\ hSync' = TRUE
  /\ UNCHANGED <<engineVars, rep, req, ctl, exitPend, hAlive, bind, tomb, agent, faults,
                 okOrigin, shut>>

\* Fault: the helper crashes. Its bindings are released at once; the engine learns it later.
HCrash ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ hAlive /\ Die
  /\ UNCHANGED <<engineVars, rep, rpt, req, ctl, okOrigin, shut>>

(***************************************************************************)
(* The guest and the connections.                                          *)
(***************************************************************************)
\* The agent's answer about a port flips at the helper's next poll: a listener came or went, or
\* the agent lies. The helper pushes the new set on the connection it has; the push is on its way
\* until the engine reads it.
GFlip(p) ==
  /\ hAlive
  /\ LET a == IF p \in agent THEN agent \ {p} ELSE agent \cup {p}
     IN /\ agent' = a
        /\ rpt' = IF hSync THEN [has |-> TRUE, g |-> gen, s |-> a] ELSE rpt
  /\ UNCHANGED <<engineVars, rep, req, ctl, exitPend, hAlive, bind, tomb, hSync, faults,
                 okOrigin, shut>>

\* Fault: a request is lost before the helper reads it.
LoseReq(m) ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ m \in req
  /\ req' = req \ {m}
  /\ UNCHANGED <<engineVars, rep, rpt, ctl, exitPend, helperVars, okOrigin, shut>>
LoseReqAny == \E m \in req : LoseReq(m)

\* Fault: a reply is lost before the engine takes it in.
LoseRep(r) ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ r \in rep
  /\ rep' = rep \ {r}
  /\ UNCHANGED <<engineVars, rpt, req, ctl, exitPend, helperVars, okOrigin, shut>>
LoseRepAny == \E r \in rep : LoseRep(r)

\* Fault: the connection the helper pushes on drops. The report on its way is lost; the helper
\* pushes again on the next one.
WatchDrop ==
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ hAlive /\ (rpt.has \/ hSync)
  /\ rpt' = NoRpt /\ hSync' = FALSE
  /\ UNCHANGED <<engineVars, rep, req, ctl, exitPend, hAlive, bind, tomb, agent, okOrigin, shut>>

\* A dropped computer stays dropped.
Settled == cs = "dropped" /\ UNCHANGED vars

Next ==
  \/ \E p \in GuestPorts : UOpen(p)
  \/ \E i \in Ids : UClose(i)
  \/ \E R \in Ranges : UGrant(R)
  \/ \E R \in Ranges : URevoke(R)
  \/ UPause \/ UResume \/ UStart \/ UStop \/ UDrop
  \/ ERecvAny \/ EReadReport \/ EObserveExit
  \/ \E i \in Ids : ERetry(i)
  \/ EStartEnd \/ EStopEnd \/ ECrash
  \/ DLaunch \/ DStartFail \/ DStopGone \/ DStopGiveUp \/ DHelperGoneAny
  \/ \E i \in Ids : DGiveUpLost(i)
  \/ \E i \in Ids : DGiveUpEarly(i)
  \/ HRecvAny \/ HRefuseAny \/ HCloseRefuseAny \/ HStop \/ HStopRefuse \/ HPush \/ HCrash
  \/ \E p \in Reportable : GFlip(p)
  \/ LoseReqAny \/ LoseRepAny \/ WatchDrop
  \/ Settled

Fair ==
  /\ WF_vars(ERecvAny) /\ WF_vars(EReadReport) /\ WF_vars(EObserveExit)
  /\ \A i \in Ids : WF_vars(ERetry(i))
  /\ WF_vars(EStartEnd) /\ WF_vars(EStopEnd)
  /\ WF_vars(DLaunch) /\ WF_vars(DStopGone) /\ WF_vars(DHelperGoneAny)
  /\ \A i \in Ids : WF_vars(DGiveUpLost(i))
  /\ WF_vars(HRecvAny) /\ WF_vars(HStop) /\ WF_vars(HPush)

Spec == Init /\ [][Next]_vars /\ Fair

(***************************************************************************)
(* Safety.                                                                 *)
(***************************************************************************)
RowT == [st : {"none", "opening", "open", "closing"}, gp : GuestPorts \cup {0}, hp : HostPorts \cup {0},
         by : {"you", "pre"}, og : 0..MaxGen, must : BOOLEAN, wait : BOOLEAN, conf : BOOLEAN]
ReqT == [k : {"open", "close"}, id : Ids, g : 0..MaxGen, hp : HostPorts \cup {0}]
RepT == [k : {"open", "close"}, id : Ids, out : {"ok", "failed"}]

TypeOK ==
  /\ cs \in {"stopped", "starting", "running", "paused", "stopping", "not_observed", "dropped"}
  /\ before \in {"running", "paused", "not_observed"}
  /\ gen \in 0..MaxGen /\ nextId \in 1..(MaxId + 1)
  /\ rows \in [Ids -> RowT]
  /\ lst \subseteq GuestPorts /\ passed \subseteq lst /\ shut \subseteq lst
  /\ pg \subseteq Ranges
  /\ rep \subseteq RepT /\ req \subseteq ReqT
  /\ rpt \in [has : BOOLEAN, g : 0..MaxGen, s : SUBSET GuestPorts]
  /\ ctl \in {"none", "start", "started", "stop", "stop_ok", "stop_failed", "late"}
  /\ exitPend \in BOOLEAN /\ hAlive \in BOOLEAN /\ hSync \in BOOLEAN
  /\ bind \subseteq [id : Ids, hp : HostPorts] /\ tomb \subseteq Ids /\ agent \subseteq GuestPorts
  /\ faults \in 0..MaxFaults /\ okOrigin \in [Ids -> BOOLEAN]

\* Nothing a helper holds, and no row, comes from a report alone: each was created by you, or by
\* a pre-grant of yours that covered the port then.
NoGrantFromReport ==
  /\ \A b \in bind : okOrigin[b.id]
  /\ \A i \in Live(rows) : okOrigin[i]

\* Every binding of the computer's helper is a row of the engine, with the same port of your Mac:
\* nothing is held that the engine cannot close.
NoBindingWithoutRow == \A b \in bind : Exists(b.id) /\ rows[b.id].hp = b.hp

\* No two rows hold one port of your Mac or one guest port, and no helper holds a port twice.
UniqueHostPort ==
  /\ \A i, j \in Live(rows) : i # j => rows[i].hp # rows[j].hp /\ rows[i].gp # rows[j].gp
  /\ \A a, b \in bind : a # b => a.hp # b.hp /\ a.id # b.id

\* An id not handed out yet is known to nobody, so the one handed out next was never used.
NoReuse ==
  \A i \in Ids : i >= nextId =>
    /\ ~Exists(i) /\ ~Bound(i) /\ i \notin tomb
    /\ ~(\E m \in req : m.id = i) /\ ~(\E r \in rep : r.id = i)

\* A stopped computer has no helper, no binding, no listener and no open port: only rows whose
\* operation is still out with its driver. A dropped one has nothing.
StoppedHoldsNothing ==
  /\ cs \in {"stopped", "dropped"} =>
       /\ ~hAlive /\ bind = {} /\ lst = {}
       /\ \A i \in Live(rows) : Out(i)
  /\ cs = "dropped" => Live(rows) = {} /\ pg = {}

\* `RunOutlived`: a port is open only while its computer listens.
OpenOnlyWhileListening == \A i \in Ids : rows[i].st = "open" => Listening(cs)

\* An open port was bound by the helper when wanted, and is yours or covered by a pre-grant.
OpenIsWanted ==
  \A i \in Ids : rows[i].st = "open" =>
    rows[i].conf /\ (rows[i].by = "you" \/ rows[i].gp \in Cov(pg))

\* The tables have no room for one more row: no id is left (the model's bound), or no port of
\* your Mac is free.
NoRoom == nextId > MaxId \/ FreeIn(rows) = {}

\* While the computer listens, a covered listener not passed over has a row, if there is room.
PreGrantHasRow ==
  Level => \A p \in GuestPorts :
    (Listening(cs) /\ p \in lst \ passed /\ p \in Cov(pg)) => (HasRowIn(rows, p) \/ NoRoom)

\* Listeners are kept only while the run may go on.
ListenersOnlyInARun == lst # {} => MayRunIn(cs)

(***************************************************************************)
(* Liveness.                                                               *)
(***************************************************************************)
OpenAndBound(i) == rows[i].st = "open" /\ Bound(i)

\* Progress witness: with no fault, a port you open while the run goes on ends open and bound.
OpenCompletesIfNoFault ==
  \A i \in Ids :
    (rows[i].st = "opening" /\ rows[i].by = "you" /\ rows[i].og = gen /\ Listening(cs) /\ faults = 0)
      ~> (OpenAndBound(i) \/ faults > 0 \/ ~Listening(cs))

\* With no fault, a reported listener a pre-grant covers, whose port you did not close, ends
\* open and bound, by whatever row.
PreGrantRealisedIfNoFault ==
  \A p \in GuestPorts :
    (Listening(cs) /\ p \in lst /\ p \in Cov(pg) /\ p \notin shut /\ faults = 0)
      ~> \/ \E i \in Ids : rows[i].gp = p /\ OpenAndBound(i)
         \/ faults > 0 \/ ~Listening(cs) \/ p \notin lst \/ p \notin Cov(pg) \/ p \in shut
         \/ (~HasRowIn(rows, p) /\ NoRoom)

\* What the agent says reaches the engine, whatever the computer was doing when it was pushed.
ReportsTaken ==
  \A p \in GuestPorts :
    /\ (hAlive /\ p \in agent) ~> (p \in lst \/ p \notin agent \/ ~hAlive)
    /\ (hAlive /\ p \notin agent) ~> (p \notin lst \/ p \in agent \/ ~hAlive)

\* A row of a run that is over, or of a computer that no longer listens, goes, unless the same
\* run goes on again.
Leftover(i) == Exists(i) /\ (~Listening(cs) \/ (rows[i].st # "open" /\ rows[i].og # gen))
CleanupEventually ==
  \A i \in Ids : Leftover(i) ~> (~Exists(i) \/ ~Leftover(i))

\* A close ends: the row goes, or the port is open again after a close that failed.
ClosedEventually ==
  \A i \in Ids : (rows[i].st = "closing") ~> (rows[i].st # "closing")

\* With no fault, a close removes the row and the binding.
ClosedIfNoFault ==
  \A i \in Ids : (rows[i].st = "closing" /\ faults = 0) ~> ((~Exists(i) /\ ~Bound(i)) \/ faults > 0)
===============================================================================
