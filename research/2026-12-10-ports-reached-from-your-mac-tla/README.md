# Ports reached from your Mac: protocol model

An agent's part, 10 December 2026, on an Apple M4 Max Mac (`uname -m`: `arm64`, 16 cores, 64 GB,
`sw_vers -productVersion`: 27.2.1), with `tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4,
OpenJDK 25). It is the upfront trial (`protocol-model-before-code-v2`) for
`ports-reached-from-your-mac`: opening a port of a computer on your Mac by hand or by a pre-grant
when a program inside starts listening. It models the feature on top of what `engine/src/core/core.zig`
already does for ports (`open_port` and `close_port` operations that carry a helper generation,
closes asked again while a stop holds the computer, `retireCloses`).

## Protocol model

- **Files:** `research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.tla` and
  `PortsReached.cfg`.
- **Triggers (`guides/engineering.md`):**
  1. Cross-process protocol: the engine keeps the rows and asks; the helper binds, releases and
     reports; the guest agent says what listens. Each crashes or lags on its own.
  2. Multi-step crash recovery: an open that gave up may be bound and is closed by a second
     operation; a crashed engine asks every operation again; pre-grants are a loop that compares
     the listeners reported with the rows held.
  3. Racing actors on shared state: your open, close, grant, revoke, pause, stop and drop race the
     reports, the driver's deadlines and the helper's exit on the same rows.
  4. Temporal liveness: an open ends open, a covered listener ends open, a row of a run that is
     over goes, a close ends.
- **Passing run:** `tools/tla/tlc research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.tla`
  - Deadlock checking on, zero-dead-actions gate on, no `--fault-run`, `-deadlock`, `-simulate`,
    `-dfid` or `--allow-dead-actions`, no `CHECK_DEADLOCK`.
  - Result: exit 0, 1,279,705 states generated, 227,265 distinct states, graph depth 34, 9 min 57 s
    (14 temporal branches over 3,181,710 product states).
  - Actions: the 35 actions of `Next`, named on the `\* ACTIONS:` lines of the `.cfg`. All 35
    fired, and the gate passed. `UResume` and `Settled` fired only into states already found.
  - Bounds: one computer, `GuestPorts = {1, 2}`, of which the agent reports port 1
    (`Reportable = {1}`), one port of your Mac (`HostPorts = {1}`), one pre-grant range covering
    both guest ports, `MaxId = 2` port ids, `MaxGen = 2` starts, `MaxFaults = 1`.
  - Checked: 10 invariants (`TypeOK`, `NoGrantFromReport`, `NoBindingWithoutRow`,
    `UniqueHostPort`, `NoReuse`, `StoppedHoldsNothing`, `OpenOnlyWhileListening`, `OpenIsWanted`,
    `PreGrantHasRow`, `ListenersOnlyInARun`) and 6 temporal properties
    (`OpenCompletesIfNoFault`, `PreGrantRealisedIfNoFault`, `ReportsTaken`, `CleanupEventually`,
    `ClosedEventually`, `ClosedIfNoFault`).
- **Fairness:** weak fairness on the engine's steps (taking a driver result, reading a report,
  taking an exit, asking a close again, ending a start or a stop), on the driver's (launching,
  finding the helper gone, giving up a call whose request or reply was lost) and on the helper's
  (reading a request, exiting on a stop, pushing again on a new connection). You, the guest and
  every fault are never forced.
- **Larger bounds, safety only.** Three runs of the same spec with `--fault-run` and no temporal
  property passed all 10 invariants. They do not count as the trial's pass, and the temporal
  properties were not run at these sizes.

  | Change to the `.cfg` | Distinct states | Depth |
  |---|---|---|
  | `HostPorts = {1, 2}`: two rows live at once | 1,997,161 | 34 |
  | `MaxFaults = 2` | 1,194,065 | 36 |
  | `MaxId = 3` | 498,463 | 40 |

### Planted faults caught (`--fault-run`)

Faults 1 and 2 are constants of the spec set `FALSE` in a scratch `.cfg`. Faults 3 and 4 were
edits on a scratch copy of the spec, discarded after the run.

| # | Planted fault | What TLC printed | Trace |
|---|---|---|---|
| 1 | `CoveredOnly = FALSE`: a report opens a port no pre-grant covers | `Invariant NoGrantFromReport is violated` (exit 12) | 7 states: the computer starts, the agent says port 1 listens, the engine reads the report with no pre-grant made, and a row is created for port 1 |
| 2 | `SendOpen = FALSE`: the row is made and no open is sent (the fault-free path) | `Temporal properties were violated` (exit 13) with `OpenCompletesIfNoFault` as the only property, and again with `PreGrantRealisedIfNoFault` as the only property | 15 states, then a loop of grants and revokes: you open a port, nothing is sent, the driver's deadline passes, the engine closes the port and the row goes. No fault happened and the port was never open. For the pre-grant: the listener is reported, the row is made, the deadline passes, the row goes |
| 3 | `ports.open` gives the lowest port of your Mac without looking at who holds it | `Invariant UniqueHostPort is violated` (exit 12) | 9 states: you open guest port 1, then guest port 2; both rows hold the one port |
| 4 | A close waiting to be asked again is never ended once its helper is gone | `Temporal properties were violated` (exit 13) with `CleanupEventually` alone, and with `ClosedEventually` alone (`StoppedHoldsNothing` left out of the scratch `.cfg`: with it, TLC prints `Invariant StoppedHoldsNothing is violated` first, in 12 states) | You open a port and stop before the open is answered. The helper's ok comes during the stop, so the engine closes the port. That close is lost and waits to be asked again, the stop is done, and the row stays `closing` for ever in a stopped computer |

## What the model holds

| Actor | Keeps | Does |
|---|---|---|
| You | | open a guest port, close an open port, pre-grant a range, revoke it, pause, resume, start, stop, drop |
| The engine (core and durable state) | the computer's state and helper generation; port rows (`opening`, `open`, `closing`, guest port, port of your Mac, who granted) with the operation of a row being opened or closed; the listeners last reported, with a mark on each one passed over; pre-grants; the next port id | gives a new row the lowest free port of your Mac; realises pre-grants; takes driver results, reports and exits in; asks a close again; crashes and starts again from this state, asking every operation again |
| The driver (in the engine's process) | results not yet taken in; the latest report not yet read; the start or stop under way | sends each request on a connection of its own; answers `failed` (open) or `ok` (close) when no helper runs; gives up on its deadline; launches the helper |
| The helper (one process per run) | bindings (port id, port of your Mac); the port ids it closed or refused | binds exactly the port asked, once per id, for its own generation only; releases; refuses an id it closed or refused; exits on a stop or crashes, and every binding goes with the process; pushes what the agent says |
| The guest agent (not trusted) | what it says is listening | flips its answer about a port at any time |
| The connections | requests on their way | lose a request or a reply; deliver a request after a later one; drop the connection the helper pushes on |

Time is not forced: a deadline that passes while the request or its reply is still on its way
(`DGiveUpEarly`) is a fault with no fairness. A deadline of a call whose request or reply was lost
(`DGiveUpLost`) has weak fairness, since nothing else can end that call.

## Counterexamples and changes while designing

The first six are rules of the final protocol. Each has a constant in the spec; set `FALSE` it
gives the draft's behaviour, and TLC prints the counterexample below (`--fault-run`, final bounds).
Traces from 16 workers are not always the shortest: steps that play no part are left out here.

1. **A stop removed the rows of open ports (draft 8).** `CloseAtStop = FALSE`:
   `Invariant NoBindingWithoutRow is violated`, 9 states, at the stop itself: the helper holds the
   binding and the engine has no row. With the invariant weakened to hold only outside `stopping`,
   TLC still finds it in 10 states: you open a port, the helper binds it, you stop, the stop gives
   up, and the computer is not observed with a live helper holding a binding the engine cannot
   close. The same happens when the stop fails and the computer runs again. Change: a stop turns
   each open row to `closing` with a close of its own, which the existing code already asks again
   while the stop holds the computer and ends once the helper is gone.
2. **A request reaches whatever helper listens on the computer's socket.** `GenFence = FALSE`:
   `NoBindingWithoutRow`, 12 states: you open a port, the helper crashes before reading the
   request, the engine sees the exit, you start again, the helper of generation 2 reads the open of
   generation 1 and binds it, and the engine drops the row because the generation differs. Change:
   `open_forward` carries `helper_gen` and a helper refuses another generation's.
3. **A close can be read before the open it undoes.** `Tombstone = FALSE`: `NoBindingWithoutRow`,
   11 states: you open a port, the driver gives up while the request is on its way, the engine
   closes the port, the helper reads the close first and answers ok, the row goes, and the helper
   then reads the open and binds it. Change: a helper remembers every port id it closed or refused
   and never binds it. Port ids are never reused, so the memory is exact.
4. **A failed close put the port back `open`, whoever asked.** `MustClose = FALSE`:
   `Invariant OpenIsWanted is violated`, 11 states: a pre-grant opens a port, you revoke the
   pre-grant while the port is opening, the helper binds it, the engine closes it as no longer
   wanted, the close gives up, and the row is `open` with no pre-grant covering it and no open ever
   confirmed. Change: a close you did not ask for must hold, and is asked again while its helper
   may hold the port.
5. **Pre-grants were realised only when a port was first reported (draft 1).** `Level = FALSE` and
   `KeepReports = FALSE`: `Temporal properties were violated` with `PreGrantRealisedIfNoFault`
   alone, 19 states then a loop, with no fault: you open port 1, stop before the open is answered,
   start again, the agent reports port 1 while the row of the run before still holds the guest
   port, so nothing is opened; that row then goes, and the listener is never looked at again.
   Change: every covered listener with no row is opened whenever a report comes, a grant is made
   or a row goes, and a mark on the listener says which ones not to open again.
6. **A report read while the computer started was dropped (draft 1).** `KeepReports = FALSE`:
   `Temporal properties were violated` with `ReportsTaken` alone, 8 states then a loop: the helper
   pushes while the engine still shows `starting`, the engine drops the report, and the helper has
   nothing new to push. Change: a report of the current generation is taken while the run may go
   on, and realised when the computer listens.

Found on the way to those rules:

7. **Your own close, then a revoke.** The first run of the model with rule 4 as first written
   (only closes started by a revoke, a stop or an open that ended badly had to hold) failed
   `OpenIsWanted` in 13 states: a pre-grant opens a port, you close it, you revoke the pre-grant
   while it closes, the close gives up, and the row is `open` again with no pre-grant. Change: a
   close of a `pre_grant` row that no pre-grant covers any more must hold too.
8. **With rule 5 and not rule 6**, `Level = FALSE` alone fails `PreGrantRealisedIfNoFault`: a
   report taken while the computer starts marks its listener as seen and opens nothing, since the
   computer does not listen yet. Realising when the start ends is part of rule 5.
9. **An open of the run before must pass nothing over.** By analysis, before the first run: an
   open asked in generation 1 that fails during generation 2 would mark the listener of generation
   2 and keep it closed. The mark is set only by an open of the run that goes on, while the
   computer listens. No TLC run shows this one failing.
10. **The engine gives the port of your Mac.** The draft had the helper choose and answer
    `bound {host_port}`. The implementer corrected it during the trial: `limits.host_port_first`
    and `checkPorts` are in force, so the row takes the lowest free port when it is made and no
    port flows back. An earlier sketch of this model, with the helper choosing, needed a rule for
    two rows claiming one port; that rule is gone.
11. **Size.** The first model (two ports of your Mac, three ids, requests tagged by engine
    incarnation, a separate push step) passed 49 million distinct states with one fault and was
    stopped. Temporal checking runs at about 130,000 states a minute here, so the bounds came
    down: a request sent again after a crash is the same request, the agent's flip and the
    helper's push are one step with the push still on its way, only port 1 is reported, and the
    two guest ports share one port of your Mac. The larger bounds are checked for safety only
    (above).

## Decisions the model makes where the draft did not

1. A listener is passed over, and its port not opened again until the listener goes and comes
   back or you pre-grant it anew, in two cases: you close its port; or an open of its port, asked
   in the run that goes on, ends without the port open while the computer listens. The second
   case keeps a port your Mac refuses from being tried for ever.
2. Listeners are kept until the computer is stopped. A stop asked clears nothing; a stop that
   fails realises pre-grants again, so a port the stop closed comes back if it is still reported
   and covered.
3. The driver answers `failed` to an open only when the helper refused it or no helper runs, and
   `gave_up` otherwise; `ok` to a close when no helper runs. `HelperDriver.openPort` and
   `closePort` already map `absent` and `lost` this way.
4. The driver keeps the latest listener set per watched helper and never drops it. Today
   `sink.observe` failing with `error.Full` drops the event (`dropEvent`); for a listener set that
   would leave the engine wrong until the set changes.
5. A stop needs room in the operation table for one close per open port.
6. A close you asked for that fails while the port is still wanted leaves the row `open`, as the
   existing code does. After a close that gave up, the helper may read the request later and
   release the port while the row shows `open`; closing it again ends it.

## Mapping to Zig checks

The checks that will enforce each row in code. Paths are under `engine/`. Laws named "new" are to
be written with the feature; the others exist and are to be extended.

| TLA+ invariant / property / fault | Kind | Enforced in Zig |
|---|---|---|
| `TypeOK` | safety | `src/core/invariants.zig` `checkState`: a `closing` row has its `close_port` operation and an `opening` one its `open_port` (`PortStateMismatch`, exists); listener and pre-grant rows belong to a computer that exists; `passed` only on a listener row |
| `NoGrantFromReport` | safety | New law `report_alone_opens_nothing` in `sim/laws.zig`: a `port_opening` put out by any input but `ports.open` is `granted_by = pre_grant`, and a pre-grant of the state covers its guest port. `sim/explore.zig` generates reports of covered and uncovered ports. A case in `src/core/planted.zig` drops the cover check and the law catches it |
| `NoBindingWithoutRow` | safety | New law `no_binding_without_a_row` in `sim/laws.zig`, comparing the bindings of the world's helper (`sim/helper_sim.zig`) with `state.ports` after every step; `sim/loop_sim.zig` runs a stop that fails and one that gives up with ports open. `src/helper/runner/runner_test.zig`: an open of another generation binds nothing; an open read after its close binds nothing; a refused open stays refused |
| `UniqueHostPort` | safety | `src/core/invariants.zig` `checkPorts` (`HostPortNotUnique`, `GuestPortNotUnique`, `HostPortOutOfRange`, exist); law `ports_are_unique_and_none_leaks` (exists). `runner_test.zig`: an `open_forward` on a port of your Mac the helper already holds is refused |
| `NoReuse` | safety | `src/core/invariants.zig` `checkFollows` (a counter never goes back); laws `rows_keep_their_identity` and `restart_rebuilds_the_same_state` (exist) |
| `StoppedHoldsNothing` | safety | `checkState` `RunOutlived`, widened: a stopped computer holds no listener row, no open port and no close waiting to be asked again; law `dead_helper_never_shown_alive` (exists) |
| `OpenOnlyWhileListening` | safety | `checkState` `RunOutlived` (exists) |
| `OpenIsWanted` | safety | `checkState`: an `open` row with `granted_by = pre_grant` has a pre-grant covering it. New law `port_opens_only_when_bound` in `sim/laws.zig`: a row goes `open` only on the `ok` of its open, or on a failed close with `must = false` |
| `PreGrantHasRow` | safety | `checkState`: for a computer that listens, a listener not passed over that a pre-grant covers has a port row, unless the tables are full |
| `ListenersOnlyInARun` | safety | `checkState`: listener rows only for a computer in a `mayRun` state |
| `OpenCompletesIfNoFault` | liveness | Law `operations_succeed_without_faults` (exists) extended to `open_port`; `sim/loop_sim.zig` fault-free run of `ports.open`; `test/driver_contract_test.zig` parity of `open_port` for kind `forward`; `runner_test.zig`: a forward port binds the port asked and a connection to it reaches the guest's listener |
| `PreGrantRealisedIfNoFault` | liveness | New liveness law `covered_listener_opens` in `sim/laws.zig`, bounded in driver answers (`liveness-has-a-number`); `sim/loop_sim.zig` fault-free: grant, listener, stop, start, listener again while the old row still closes |
| `ReportsTaken` | liveness | `sim/loop_sim.zig`: a report pushed while the computer starts is realised when the start ends. `test/driver_contract_test.zig`: the driver hands over the latest set again after its sink was full and after a reconnect |
| `CleanupEventually` | liveness | Law `operations_end_once_drivers_answer` (exists: no port is opening or closing once drivers answer); `sim/explore.zig` ends runs with ports opening and closing |
| `ClosedEventually` | liveness | Law `operations_end_once_drivers_answer`; law `narrowing_not_rolled_back` (exists) extended to a close that must hold |
| `ClosedIfNoFault` | liveness | Law `operations_succeed_without_faults` extended to `close_port`; `runner_test.zig`: after `close_port` the port of your Mac refuses connections |
| `HCrash`, `EObserveExit` | fault | `sim/loop_sim.zig` helper crash with ports open, opening and closing; `sim/explore.zig` `computer_exited` of the current and of an older generation at any point (law `stale_answer_ignored`, exists) |
| `ECrash` | fault | `sim/loop_sim.zig` engine crash and restart with operations under way; law `restart_rebuilds_the_same_state`; `runner_test.zig`: the same `open_forward` twice answers ok twice and binds once |
| `LoseReqAny`, `LoseRepAny`, `DGiveUpLost`, `DGiveUpEarly` | fault | `sim/explore.zig` answers `gave_up` to `open_port` and `close_port` at any point, with the request applied or not in `sim/helper_sim.zig`, and delivers the request late; `test/driver_contract_test.zig`: `lost` is `gave_up`, no helper is `failed` for an open and `ok` for a close |
| `HRefuseAny` | fault | `sim/explore.zig` answers `failed(port_busy)`; `runner_test.zig`: a port held by another socket of your Mac is refused, and the same id is refused again once the port is free |
| `HCloseRefuseAny` | fault | `sim/explore.zig` fails a `close_port` while the computer listens: a close that must hold is asked again, a close you asked for leaves the port open |
| `HStopRefuse`, `DStopGiveUp`, `DStopGone`, `DStartFail` | fault | `sim/explore.zig` fails and gives up stops and starts with ports open; law `computers_move_by_the_table` (exists) with `no_binding_without_a_row` |
| `WatchDrop` | fault | `test/driver_contract_test.zig`: the helper pushes its set again on a new connection |
| `GFlip` | hostile input | `sim/explore.zig` and `sim/gen.zig` generate listener sets that change and repeat; `runner_test.zig`: an agent that answers nothing or garbage leaves the listener set as it was |

## Not checked

- **Restore.** It ends the run as a stop does, and a swap that ran leaves a new helper generation
  that becomes the computer's only when the restore ends. A report that helper pushes before then
  carries a generation the engine does not hold yet. The model has no restore.
- **Two computers.** A port of your Mac held by another computer's helper or another program is
  one abstract refusal (`HRefuseAny`).
- **Two rows live at once**, in the temporal properties: the one port of your Mac admits one row
  at a time. The safety run with two ports covers it for the invariants.
- **Effect ids.** A reply is matched to its row and kind, not to the try that asked. A late reply
  to an earlier close of the same port is taken as the answer to a later one, which gives the
  model more behaviours than the code has.
- **Room in the tables.** `MaxId` stands for it, and room never comes back in the model. The
  operation table, `ports_per_computer` and the listener table are not modelled.
- **One-shot callback ports**, `port_finished` and the time of a port.
- **The states `pausing` and `resuming`**, and what the helper does with connections while paused.
- **A stop that reaches a later helper**: a stop that gave up is forgotten at the next start.
- **The bridge itself**: connections, the `Host` name, `loopback_only`.
- More than one fault with temporal properties, a second engine crash, more than two starts.

## Final run

`tools/tla/tlc research/2026-12-10-ports-reached-from-your-mac-tla/PortsReached.tla`, exit 0:
1,279,705 states generated, 227,265 distinct states, graph depth 34, no error, in 9 min 57 s
(14 temporal branches over 3,181,710 product states). The coverage report lists `Init` and the 35
actions of `Next`; each of the 35 fired, and the zero-dead-actions gate passed. `UResume` and
`Settled` fired only into states already found (30,322 and 240 transitions).
