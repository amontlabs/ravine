# Files imported from your Mac: protocol model

An agent's part, 10 December 2026, on an Apple Silicon Mac (macOS 27.2), with `tools/tla/tlc`
(TLC 2.19, `tla2tools.jar` 1.7.4). For `files-imported-from-your-mac`.

## What is modeled

You bring a file or a folder from your Mac into a computer once: at setup (a copy-in) or later
(an import). Nothing stays shared. The copy crosses five actors, each of which can crash or lag on
its own:

| Actor | Durable | Volatile |
|---|---|---|
| The core | the engine's log: the operation under way, the record's line of each import | |
| The driver worker, in the engine | the Mac journal of staged imports, `{computer}/imports/<effect>.staged` | the walk, the ssh session |
| The computer | its disk: stages, `committing` and `done` markers, the destination | the stage and commit scripts ssh runs |
| The ssh session | | the request and its answer; it can drop |
| An agent inside the computer | | may create a file at the destination path at any time |

Triggers in `guides/engineering.md` that hold: 1 (engine, ssh and guest scripts across a VM
boundary), 2 (stage, journal, commit, mark: durable steps finished after a crash), 3 (the agent
racing the destination; a stop racing the import) and 4 (every import ends; with no fault, it is
done).

### The protocol

1. **The core holds the computer.** `computers.import` is refused unless the computer is running
   with nothing under way on it. The operation holds the computer like a checkpoint does: stop,
   pause, drop, restore, checkpoint and fork are refused with `operation_under_way` until it ends.
   A helper exit seen meanwhile is kept and lands the computer `stopped` at the end.
2. **A copy-in is one chain.** `computers.setup` with a copy-in goes on, in the core, to a start
   and then to the import, each the follow-up of the one before. A setup or a start that fails
   ends the copy-in in the record as failed.
3. **The walk is the Mac's fact.** The driver walks the source pinned to the root you chose, keeps
   only what the filter keeps, and streams a tar archive over ssh into a stage
   `~/.ravine/import/<effect>.<nonce>.stage`, where the nonce is fresh for each try.
4. **Stage.** The stage script refuses a destination that exists, clears stale stages of imports
   no longer under way, checks free space, and extracts. On a cut archive it removes its own
   stage, and only its own. It answers `ok` only once the archive ended whole.
5. **Journal.** Only then does the driver write and flush the Mac journal: the stage's nonce and
   the summary of what was sent.
6. **Commit.** The commit script, under the guest's import lock, says `ok` at once if `done`
   holds the import; finishes a rename a hang-up cut short (`committing` with no stage); or else
   writes `committing`, renames the stage onto the destination with no replace (`renameat2`
   `RENAME_NOREPLACE`, through `mv -n -T`), and writes `done`. A destination that something
   took meanwhile fails the rename, and nothing is replaced.
7. **Retry.** An effect issued again after an engine start goes straight to the commit when the
   journal holds the import, and to a new stage under a new nonce otherwise.
8. **Ends.** A stage session lost ends the import `failed`; a commit session lost ends it
   `outcome_unknown`, since the rename may have run. ssh's keepalive ends a session to a computer
   that stopped. The record's line is written once, from the Mac's facts.

## Passing run

`tools/tla/tlc research/2026-12-10-files-imported-from-your-mac-tla/FilesImported.tla`

- Deadlock checking on, no `--fault-run`, no relaxations; all 36 actions named in
  `FilesImported.cfg` fired.
- Bounds: `Ids = {1, 2}` (a copy-in and an import, or two imports), `MaxFaults = 3`.
- 174,437 states generated, 72,823 distinct, graph depth 45, 0 errors.
- Invariants: `TypeOK`, `NothingSharedBeyondChosen`, `DestinationWhole`, `DoneIsFactAndPlaced`,
  `FailedPlacedNothing`, `ImportHoldsComputer`, `ImportOnlyAsked`.
- Properties: `DestinationNeverReplaced`, `RecordedOnce` (action properties), `EveryImportEnds`,
  `NoFaultProgress` (liveness under weak fairness of every non-fault step).

## Planted faults caught (`--fault-run`)

| # | Fault | TLC |
|---|---|---|
| 1 | The walk sends every item (`Walk == Items`): env files, Git-ignored files and an outside target | `Invariant NothingSharedBeyondChosen is violated` |
| 2 | The commit renames onto a destination that exists | `Action property DestinationNeverReplaced is violated` |
| 3 | A stop is accepted while the import is under way | `Invariant DoneIsFactAndPlaced is violated` |
| 4 | A retry ignores the journal and stages again | `Invariant FailedPlacedNothing is violated` |
| 5 | The journal is written only after a fault (no-fault path blocked) | `Temporal properties were violated` (`NoFaultProgress`) |
| 6 | The commit forgets `committing` with no stage (a hang-up between rename and mark) | `Invariant FailedPlacedNothing is violated` |

## Counterexamples during design

- Planted fault 6 first passed: the model let a guest script run to its end after its session
  was gone, so the state "renamed, not marked" was never seen by a retry. sshd hangs up a session
  whose client died, and a script can be killed between two steps. `GuestHangUpA` and
  `GuestHangUpB` were added; with them TLC finds the trace (rename, engine crash, hang-up,
  retry) and the `committing` branch is what keeps it correct. The commit script also ignores
  `SIGHUP` so that it usually runs to its end, but the protocol does not rest on it.
- The first `.cfg` named `SessionDropped` and `SessionTimedOut` as instances of one parameterized
  action, which TLC reports under one name; they are two actions now.

No other counterexample: the stage nonce, the journal before the commit, the `committing` marker
and the no-replace rename were in the design before the first run.

## Mapping to Zig checks

| TLA+ invariant, property or fault | Enforced in Zig |
|---|---|
| `NothingSharedBeyondChosen` | `engine/src/drivers/import/walk.zig`: model-based test of random trees (env files, ignored files, symlinks in and out of the root, FIFOs, sockets) against a reference filter; real-stack test that a clean file lands and an env file and an outside symlink do not |
| `DestinationWhole` | `engine/src/drivers/import/guest.zig`: a cut archive leaves no destination and removes its stage; rename only after the archive ended whole |
| `DoneIsFactAndPlaced` | `engine/src/core/invariants.zig` and `engine/sim/`: a `files_imported` line marked done carries the summary the driver's result gave; `drivers/import/import.zig`: the journal is flushed before the commit is asked |
| `FailedPlacedNothing` | `drivers/import/import.zig`: a commit hung up between rename and mark ends done on retry, never failed |
| `ImportHoldsComputer` | `engine/src/core/invariants.zig` (an import's computer is running and held); `core.zig` refuses stop, pause, drop, restore, checkpoint and fork with `operation_under_way`; `zig build sim` refusal laws |
| `ImportOnlyAsked` | `engine/sim/` law: an `import_files` operation starts only from `computers.import` or a setup's copy-in |
| `DestinationNeverReplaced` | `drivers/import/guest.zig`: a destination made after the stage fails the commit with `destination_exists` and is unchanged |
| `RecordedOnce` | `engine/sim/` and `loop-sim`: one `files_imported` event per import operation, also across crashes |
| `EveryImportEnds` | `engine/sim/` liveness: every import operation ends; the ssh keepalive (`ServerAliveInterval 5`, `ServerAliveCountMax 6`) ends a session to a stopped computer |
| `NoFaultProgress` | `zig build sim` no-fault history; `drivers/import/import.zig` real-stack test against a local guest |
| `EngineCrash`, `EngineRestart` | `loop-sim` crash histories; `drivers/import/import.zig`: a journaled import is committed by the retry, an unjournaled one stages again under a new nonce |
| `ComputerCrash`, `HelperExitMarked` | `engine/src/core/core.zig` and `zig build sim`: a helper exit while the import holds the computer lands it `stopped` when the import ends |
| `SessionDropped`, `SessionTimedOut` | `drivers/import/import.zig`: a stage session that fails ends `failed`, a commit session that fails ends `gave_up` (`outcome_unknown`) |
| `GuestHangUpA`, `GuestHangUpB` | `drivers/import/guest.zig`: a stale stage is cleared by the next stage; `committing` with no stage is marked done |
| `AgentTakesDest` | `drivers/import/guest.zig`: a destination made between stage and commit fails the commit, unchanged |
| `SourceChanged` | `drivers/import/walk.zig`: a file whose size or time changed while it was read ends the import `source_changed` |
| `GuestDiskFull` | `drivers/import/guest.zig`: a stage with too little free space ends `guest_disk_full` and leaves nothing |
