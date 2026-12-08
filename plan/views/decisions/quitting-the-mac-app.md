# What happens when you quit the Mac app?

## The choice

An agent's part, 8 December 2026. You open Ravine on your Mac, check your computers, stop them (or
never start one), and press `⌘Q`. Or you start `main` for an agent run, switch to your terminal over
SSH, and press `⌘Q` in Ravine.

Because `Ravine.app` auto-starts a detached `ravine-engine` (`processes`), macOS 27 keeps the app's
Dock icon with a light grey dot ("Running in background") whenever `ravine-engine` stays alive after
`Ravine.app` exits.

The options:

- Stop an app-launched engine when idle; ask when computers are active, with a saved default in
  Settings (`⌘,`) (recommended). With zero active computers, `⌘Q` stops the app-launched engine
  atomically through `engine.stop` and exits cleanly with no background dot and no stale engine
  binary left behind across upgrades. With one or more active computers, `⌘Q` asks whether to keep
  them running in the background or stop them and quit, with a "Don't ask again" checkbox backed by
  a three-way preference (`Ask every time`, `Keep running in background`, `Stop computers and quit`)
  in Settings (`⌘,`) plus `⌥⌘Q` for the opposite one-off action. Manually started engines (such as
  terminal or `launchd` runs without `--managed-by-app`) are never stopped automatically on app
  quit; `ravine engine stop [--force]` provides the same clean shutdown from the command line.
- Always leave `ravine-engine` running after `⌘Q`. Simpler in the app, and keeps running computers
  alive. It leaves an idle engine executing in the background after `⌘Q` with zero computers
  running, flags Ravine in the macOS 27 Dock even when idle, holds the data directory lock across
  app upgrades, and offers no clean stop path in the app or CLI.
- Always stop all computers and the engine on `⌘Q`. Never leaves a background process after `⌘Q`. It
  forces anyone who wants computers running headless over SSH to keep the menu bar process open or
  run `ravine-engine` manually, and risks ending an active agent run on an accidental `⌘Q`.

Recommended: stop an app-launched engine when idle, and ask when computers are active with a saved
default in Settings (`⌘,`). Stopping running computers is destructive (`kind-before-design`), so
`Ask every time` stays the default while idle quits leave nothing behind.

## Protocol model

Checked 8 December 2026 on Apple Silicon macOS 27.2.1 (`tools/tla/tlc`, TLC2 2.19) in
`research/2026-12-08-quit-and-engine-stop-tla/QuitAndEngineStop.tla` and `.cfg`, covering
cross-process `Ravine.app` quit coordination, authenticated `engine.stop` (`force`,
`app_managed_only`, pinned `history`), per-computer helper stops, and a racing external `ravine`
CLI.

- **State space:** 55,372 states generated, 24,312 distinct states, graph depth 15, deadlock checking
  on, six safety invariants and three temporal properties passing, **zero dead actions** confirmed
  by `tools/tla/tlc`.
- **Counterexamples found during design:**
  1. Sending `engine.stop` to an engine that the CLI just stopped deadlocked when the app did not
     treat socket disconnect / `engine_unreachable` as an already-stopped engine. Fixed by handling
     `engine_unreachable` (and second `⌘Q`) as clean completion.
  2. Checking `<> (app_phase = "exited")` failed on repeated Quit -> Cancel loops; refined to
     `QuitStopEventuallySettles` and `PromptEventuallyResolves` plus the no-fault progress witness
     `NoFaultStopProgress`.
- **Planted faults caught:** removing the non-force idle check in `EngineHandleStopRequest` violated
  `EngineNeverStopsActiveWithoutForce` in 1,250 states; refusing `app_idle` even when
  `managed_by_app` was true violated `NoFaultStopProgress`.

| TLA+ property or transition | Enforcing code check |
|---|---|
| `EngineNeverStopsActiveWithoutForce` (`stop_engine` with `force=false` refuses while any computer is not `.stopped` or any operation is in flight) | `engine/src/loop/server.zig`, `engine/test/engine_test.zig`, `engine/test/c_api_test.zig`, `engine/test/command_test.zig` |
| `AppNeverStopsUnmanagedEngine` (`app_managed_only=true` refuses with `not_allowed` unless `--managed-by-app` was set) | `engine/src/loop/server.zig`, `engine/src/main_engine.zig`, `engine/test/engine_test.zig`, `engine/test/c_api_test.zig`, `app/Tests/RavineAppTests/UIStateMachineTests.swift` |
| `NoCrossHistoryStop` (`stop_engine` carries pinned `history` and refuses rebuilt engines with `session_evicted` / `RAVINE_HISTORY_CHANGED`) | `engine/src/loop/server.zig`, `engine/src/client/client.zig`, `engine/test/c_api_test.zig` |
| `CancelNeverSavesPref` (cancelling the quit prompt never writes `QuitBehavior`) | `app/Tests/RavineAppTests/UIStateMachineTests.swift` |
| `StoppedAllMeansStopped` & `QuitStopEventuallySettles` (stop-and-quit cancels and surfaces failure if a computer fails to stop, is `setting_up`, or disconnects; second `⌘Q` always exits) | `app/Sources/RavineAppCore/QuitPolicy.swift`, `app/Tests/RavineAppTests/UIStateMachineTests.swift` |
| `NoFaultStopProgress` (idle quit or stop-computers quit on an app-managed engine stops the engine without respawning it and exits cleanly) | `app/Tests/RavineAppTests/EngineLauncherTests.swift`, `app/Tests/RavineE2ETests/EngineLauncherE2ETests.swift` |

## polarzero's words, 8 December 2026

polarzero observed that quitting `Ravine.app` left Ravine in the macOS 27 Dock as "Running in
background", agreed to stop an app-launched engine cleanly when zero computers are running, and
chose to ask when one or more computers are active (keep running in background vs. stop computers
and quit) with a "don't ask again" default option and a setting in Settings (`⌘,`), keeping the
flow simple, explicit, and predictable across every bad path.
