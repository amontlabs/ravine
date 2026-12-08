# 05 — Complete Copy Audit

Every user-facing string across `SiloAppCore`, `SiloClient`, and `SiloAppUI` audited against three hard rules:
1. **100% epistemic honesty:** Never assert something the app does not know (`never-shown-as-a-fact`, `app-shows-only-real-states`). Do not claim `"Engine restarted"` when history changed (engine state was rebuilt), do not claim `"Connecting…"` during `.syncing` (already connected), do not claim `"Standalone calls"` when a record simply names no conversation, and do not claim `"Raw JSON"` when text is pretty-printed with sorted keys.
2. **One canonical name per concept:**
   - Checkpoint creation: **`Save checkpoint`** (not mixed with `"Take checkpoint"`).
   - Computer creation: **`New computer`** / **`Create computer`** (not `"Set up"` in UI headings; keep `"Setting up"` only for `ComputerState.settingUp`).
   - Receipt saving: **`Export Markdown…` / `Export JSONL…` / `Export Receipt Bundle…`**.
   - Offline state: **`Not connected`** (never `"Engine offline"`—the app only knows it is not connected).
   - Engine name: **`Silo's engine`** (consistent everywhere).
   - Secret host scope: **`Sent only to`** (distinct from computer's **`Allowed hosts`**).
   - Destructive Settings section: **`Computer lifecycle`** (never `"Danger Zone"`—no fear copy per `guides/writing.md`).
3. **Zero `TerminologyTests` banned words & ≤6-word tooltips:** Verified against every word in `plan/words.json` `not` lists and `guides/writing.md` (`## What not to say`), with no dash fragments and no `"gap(s)"`.

---

## 1. Epistemic Tags & Record / Lens Copy

| Location | Current String | Proposed Replacement | Note |
|---|---|---|---|
| `Epistemic.swift:49` | `UNVERIFIED REPORT` | `Unverified` *(VoiceOver: `"Unverified report"`)* | Dotted rail + italic + crisp tag; update `EpistemicTests.swift` |
| `Epistemic.swift:53` | `OPINION` | `Opinion` *(VoiceOver: `"Opinion"`)* | Indigo diamond rail |
| `Epistemic.swift:57` | `RECORD GAP` | `Gap` *(VoiceOver: `"Gap in the record"`)* | Broken amber rail |
| `Epistemic.swift:61` | `UNREADABLE LINE` | `Unreadable` *(VoiceOver: `"A line this app cannot read"`)* | Hollow double rail |
| `ComputerWorkspaceView.swift:553` | `Failed at seq \(n)` | `Integrity failed at line \(n)` | Single canonical integrity wording |
| `FlightRecorderView.swift:695` | `seq \(row.line.seq)` | `Line \(row.line.seq)` | Removes raw wire key `seq` |
| `DiffPaneView.swift:588` | `seq \(row.line.seq)` | `Line \(row.line.seq)` | Removes raw wire key `seq` |
| `FlightRecorderView.swift:180` | `Engine event \(seq)` | `Engine event #\(seq)` | Plain, accurate |
| `FlightRecorderView.swift:181` | `Outside: \(name)` | `Observed by \(name)` | Clear outside source |
| `FlightRecorderView.swift:182` | `Inside, unverified: \(name)` | `Reported by \(name) (unverified)` | Unmistakably unverified |
| `TrafficLensView.swift:177` | `No conversation named` | **Keep** `No conversation named` | Honest (never claims "standalone") |
| `TrafficLensView.swift:319` | `Line as recorded` | **Keep** `Line as recorded` | Honest (pretty-printed, sorted keys) |

---

## 2. Connection, Resync, Errors & Action-Outcome Copy (`Feedback.swift`, `SiloError.swift`, `RootShellView.swift`)

| Location | Current String | Proposed Replacement |
|---|---|---|
| `RootShellView.swift:800` | `Outcome unknown: \(what)\(rest). It shows here once the engine's state says how it ended.` | `No answer yet for \(what)\(rest).` *(tooltip: `"Waiting for engine state"` — 4 words)* |
| `Feedback.swift:21` | `Silo's engine has new state for this app. Reading it again.` | `Silo's engine has newer state. Reading it again.` |
| `Feedback.swift:22` | `Silo's engine closed this app's connection. Reconnecting.` | `Silo's engine closed the connection. Reconnecting.` |
| `Feedback.swift:23` | `Silo's engine started a new history. Reading it again.` | `The engine's state was rebuilt. Reading it again.` |
| `Feedback.swift:24` | `Some events did not reach this app. Reading the state again.` | `Some updates did not arrive. Reading the state again.` |
| `Feedback.swift:25` | `An action's outcome is unknown. Reading the state again.` | `An action got no answer. Reading the state again.` |
| `Feedback.swift:26` | `Connected to Silo's engine again. Reading the state again.` | `Reconnected to Silo's engine. Reading the state again.` |
| `Feedback.swift:54` | `Reading Silo's state.` | `Reading the engine's state…` *(honest: `.syncing` is already connected)* |
| `Feedback.swift:55` | `Connected to Silo's engine.` | `Connected to Silo's engine.` *(keep)* |
| `Feedback.swift:64` | `Silo's engine is not connected. The app connects again on its own.` | `Not connected to Silo's engine. Silo reconnects on its own.` |
| `Feedback.swift:65` | `Silo's engine is not connected. Try again once the app is connected.` | `Not connected to Silo's engine. Try again once connected.` |
| `Feedback.swift:66` | `Silo's engine started a new history since this was shown. Nothing was changed.` | `The engine's state was rebuilt since this opened. Nothing changed.` |
| `Feedback.swift:67` | `The connection changed before this action was sent. Nothing was changed.` | `The connection changed before sending. Nothing changed.` |
| `Feedback.swift:69` | `The app could not tell whether this was done. The state shown is the engine's.` | `No answer came back for this. The state shown is the engine's.` |
| `Feedback.swift:71` | `This value is already being sent with another secret. Nothing was changed.` | `This secret value is already being sent. Nothing changed.` |
| `Feedback.swift:82` | `Secret \(name) is ready. A computer sees only its placeholder, never its value.` | `Secret \(name) is ready. Computers get its placeholder, never its value.` |
| `RootShellView.swift:878` | `Silo is waiting for the engine.` | `Waiting for Silo's engine.` |
| `SiloError.swift:193` | `Silo's engine started a new history. Reconnecting to read the new state.` | `The engine's state was rebuilt. Reconnecting to read it.` |
| `SiloError.swift` (all other 44 cases) | Plain, actionable two-sentence messages (`"Stop the computer first, then try again."`) | **Keep** — already plain, honest, and actionable |

---

## 3. Empty States, Notices, Chrome & Export Copy

| Location | Current String | Proposed Replacement |
|---|---|---|
| `NetworkLensView.swift:52` | `[Now]` green badge on Settings | *(Remove when live; show `"Reading…"` while syncing/resyncing, `"Last read HH:mm"` when not connected)* |
| `NetworkLensView.swift:210` | `The record holds no host reached yet.` | `No hosts reached yet.` *(Receipt: `"No hosts reached in this receipt."`)* |
| `NetworkLensView.swift:423` | `No other host was seen.` | `No other hosts seen.` |
| `NetworkLensView.swift:579` | `No port is open.` | `No open ports.` |
| `DiffPaneView.swift:192` | `#\(span.to) is the first checkpoint of this computer, so there is none before it to compare.` | `#\(span.to) is the first checkpoint, with nothing earlier to compare.` |
| `DiffPaneView.swift:194` | `Save two checkpoints to compare their files.` | **Keep** `Save two checkpoints to compare their files.` |
| `DiffPaneView.swift:209` | `The record holds no file change for this span.` | `No recorded file changes in this span.` |
| `DiffPaneView.swift:553` | `The record holds no line about this path for this span.` | `No record lines for this path in this span.` |
| `FlightRecorderView.swift:321` | `The lines of this span are older than those held in memory.` | `This span is older than the \(RecordLog.capacity.formatted()) lines held in memory.` |
| `FlightRecorderView.swift:322` | `No line was recorded in this span, and Silo missed part of it.` | `No lines recorded here, and a gap occurred in this span.` |
| `FlightRecorderView.swift:323` | `No lines of the record fall in this receipt.` | `No record lines in this receipt.` |
| `FlightRecorderView.swift:572` | `Lines from the last read.` | Chip: `Last read \(clock)` · Menu: `<error.userMessage>` + `Try again` |
| `TrafficLensView.swift:34` | `The record held in memory has no traffic for this span.` | `No model or tool calls in memory for this span.` |
| `ComputerWorkspaceView.swift:663` | `\(name) has no checkpoint to fork from.` | `Save a checkpoint on \(name) before forking.` *(consistent everywhere)* |
| `ComputerWorkspaceView.swift:1122` | `Silo saw nothing in this receipt.` | `No recorded activity in this receipt.` |
| `ComputerWorkspaceView.swift:1551` | `The bounds of this receipt are not known: Silo has not read the checkpoints it names.` | `Silo has not read this receipt's checkpoints, so its bounds are not known.` *(honest: shown only when not loading)* |
| `ComputerWorkspaceView.swift:1608` | `Silo missed part of this span, so this list may be incomplete.` | `\(n == 1 ? "1 gap" : "\(n) gaps") in this span. Some activity may be missing.` |
| `OverviewContainerView.swift:387` | `May be incomplete` | `Partial history` *(conditional chip only when `historyIsPartial == true`)* |
| `OverviewHistoryView.swift:87,89,90` | `No matching entries read…` / `No history entries yet.` | `No matching entries in loaded history.` / `No entries in loaded history.` / `No history yet.` |
| `OverviewTimelineView.swift:64` | `Set up a computer to give an agent its own virtual machine.` | `Create a computer to give an agent its own virtual machine.` |
| `JumpToPalette.swift:108` | `Jump to a computer, checkpoint or action` | `Search computers, checkpoints, or commands…` |
| `JumpToPalette.swift:261-265` | `No match yet. Checkpoints of 2 computers are still being read…` | `No match yet.` + quiet footer `"Reading checkpoints of 2 computers. 1 could not be read."` |
| `SecretsPanel.swift:467` | `Sent only to` | **Keep** `Sent only to` *(distinct from `Allowed hosts`)* |
| `UserAction.swift:183,209` | `Take checkpoint` / `Taking checkpoint` | `Save checkpoint` / `Saving checkpoint` *(matches `Save` button and `⌘S`)* |
| `UserAction.swift` (all other 19 titles/progress/consequences) | Clear, factual (`"Programs running in it end, and work held only in memory is lost."`) | **Keep** |
| `OverviewContainerView.swift:119-125` (`OverviewFlags`) | `A link waits` / `The record did not check` / `Gap in the record` / `An action's outcome is unknown` | `Link waiting` / `Record integrity failed` / `Gap in the record` / `No answer yet for an action` |
| `Feedback.swift:72-77` (Export texts) | `Receipt exported.` / `Receipt copied.` / 4 path validation messages | **Keep** — all 6 are clear and actionable |
| `MenuBarDeck.swift:104,110` | `Silo is waiting for the engine.` / `No computers yet.` | `Waiting for Silo's engine.` / `No computers yet.` |

---

## 4. `HistoryEntry.shortTitle` (Complete 19-Case Table Row Deduplication)

Keep `HistoryEntry.title` self-contained in `SiloAppCore` (preserving `HistoryTests.swift` and full VoiceOver announcements) and add `HistoryEntry.shortTitle` for the table column in `OverviewHistoryView` (where the adjacent `Computer` column already names the computer):

| Event Case (`History.swift`) | `title` (Core / VoiceOver — kept) | `shortTitle` (History table column) |
|---|---|---|
| `computerAdded` (fresh) | `Set up \(name)` | `Created computer` |
| `computerAdded` (fork) | `Forked \(name) from checkpoint #\(cp)` | `Forked from #\(cp)` |
| `computerDropped` (failed setup) | `Setup failed for \(name)` | `Setup failed` |
| `computerDropped` | `Dropped \(name)` | `Dropped computer` |
| `computerState` → running (from starting) | `Started \(name)` | `Started` |
| `computerState` → running (from resuming) | `Resumed \(name)` | `Resumed` |
| `computerState` → paused | `Paused \(name)` | `Paused` |
| `computerState` → stopped | `Stopped \(name)` | `Stopped` |
| `computerState` → notObserved | `Lost sight of \(name)` | `Not observed` |
| `computerCheckpoint` (taken) | `Checkpoint #\(cp) of \(name)\(named)` | `Checkpoint #\(cp)\(named)` *(preserves checkpoint name; never implies user-saved)* |
| `computerCheckpoint` (restore) | `Restored \(name) to checkpoint #\(cp)` | `Restored to #\(cp)` |
| `networkMode` | `Set the network of \(name) to \(mode)` | `Network set to \(mode)` |
| `hostAllowed` | `Allowed \(host) on \(name)` | `Allowed \(host)` |
| `hostRevoked` | `Revoked \(host) on \(name)` | `Revoked \(host)` |
| `secretAdded` | `Added secret \(n)` | `Added secret \(n)` *(no computer column)* |
| `secretDeleted` | `Deleted secret \(n)` | `Deleted secret \(n)` *(no computer column)* |
| `secretAttached` | `Gave secret \(s) to \(name) as \(env)` | `Attached \(s) as \(env)` |
| `secretDetached` | `Took secret \(s) back from \(name)` | `Detached \(s)` |
| `linkResolved` (approved / denied) | `Approved a browser sign-in link` / `Denied…` | `Approved sign-in link` / `Denied sign-in link` *(never overstates "Opened")* |
| `portOpening` / `portClosed` | `Opened port \(p) of \(name)` / `Closed…` | `Opened port \(p)` / `Closed port \(p)` |
