# 04 — End-to-End Interaction Chains (All 13 Core Flows)

Every chain specifies: **Entry triggers → Immediate visual acknowledgment (0ms, zero fake optimism) → Engine call & real state arrival → Focus landing → Cancel / Refusal / Disconnect / Engine-rebuild bad paths**. These 13 chains serve as the behavioral test scripts driven via LCU (`gui` role) against `SiloStudio.app` (Phase 2) and production `Silo.app` (Phase 4).

---

## Chain 1: Answer a Waiting Browser Sign-In Link
- **Entry:** `OverviewAsksStrip` row (`Open in browser` `.primary` / `Deny` `.secondary`), `MenuBarDeck` row, or `⌘K` (`Waiting Links`).
- **Immediate ack (0ms):** Clicked button shows `BusySpinner` preserving fixed width (`Motion.tactile`); sibling button disables on key `.link(id)`. No optimistic removal.
- **Real state arrival:** When engine emits `linkResolved` and removes the link from `projection.links`, the row collapses (`Motion.move`); if it was the last link, `OverviewAsksStrip` collapses to `0pt` and the amber waiting count clears from Sidebar `Overview` and Menu Bar. Focus moves to the next waiting link or returns to Overview Stage.
- **Bad paths:**
  - *Expired / refused:* Button stops spinning; 1-line crimson reason renders directly below the URL inside the ask row (`suppressErrorToast: true` when visible inline, so no duplicate toast).
  - *Disconnected:* Both buttons disable with calm tooltip; `EngineBusyMark` freezes to a still ellipsis.

## Chain 2: Create a New Computer
- **Entry:** `⌘N`, Sidebar `+`, `⌘K` → `New computer…`, Overview zero-state button, or `MenuBarDeck` zero-state button.
- **Immediate ack:** `WindowPresentationCoordinator` closes any open `Menu`/`Palette`, saves weak unwrapped `firstResponder`, and opens opaque `ComputerFormDialog(mode: .new)` (`Motion.modal`). Focus lands in `Name`; `Network` defaults to `Limited`.
- **Submit (`Return` or `Create computer`):** Button turns busy (`BusySpinner`); `Cancel` relabels to `Close`; fields lock while sending. Dialog stays open (`app-shows-only-real-states`).
- **Real state arrival (`ActionEnd.done`):** When `projection` holds the new computer, Dialog closes (`Motion.modal` out), new peer appears in `SidebarView`, and Stage transitions (`Motion.stage`) into the new computer's Workspace (`Live`, `Record` lens, showing `Setting up…` in the status slot until engine reaches `Stopped`/`Running`).
- **Bad paths:**
  - *Refused (duplicate name / disk full / invalid input):* Dialog stays open with typed name & network preserved; inline crimson reason appears above footer (no duplicate toast); focus returns to `Name`.
  - *Disconnect while busy:* Spinner turns to still ellipsis; Dialog shows `"No answer yet. Close to continue; state updates when reconnected."`
  - *User presses `Esc` / `Close` while busy:* Closes Dialog UI cleanly and detaches post-`done` auto-navigation so a late completion (or late setup failure, which appears in History + error Toast) never hijacks navigation.

## Chain 3: Spatial Zoom — Timeline Checkpoint to Receipt & Back to Live
- **Entry:** Single-click checkpoint `#N` on `OverviewTimelineView` → opens **`ReceiptSpan(endingAt: N)`**; OR Shift-click `#A` (pins inline anchor highlight on `#A`, dims non-ancestors, `Esc` clears) then Shift-click `#B` / drag-sweep `#A → #B` → opens **`ReceiptSpan(from: A, to: B)`** (including base→fork).
- **Immediate ack:** Clicked lane animates (`Motion.move`) into `CheckpointSpineBand`, keeping `#N` anchored as caliper brackets lock around `Origin → #N` (when `from == nil`) or `#A → #B`. Header status slot flips to inverted mono pill `#N` / `#A → #B`; Header + Spine shift from `plane` to `receiptChrome`; trailing header verbs swap to `Copy ⌄`, `Return to Live`, `…`. Zero vertical jump (`76pt` base).
- **Data arrival:** `loadReceipt(key)` + ancestor-cut records load; `Record` shows in-place placeholder rows on first read; `RecordInspector` (when `⌘I` open with no row selected) displays `"What Silo saw"` verified receipt facts. Spine trailing edge displays `N facts` (or `N+ facts` when `omittedFacts > 0`).
- **Scrubbing inside Receipt:**
  - Drag left/right caliper (`Motion.scrub` 1:1) → snaps to checkpoint with `NSHapticFeedbackManager.alignment` detent; crossing handles swaps `from`/`to`.
  - Drag bracket body → slides span preserving width.
  - Press `⌥⌘←` / `⌥⌘→` → steps receipt to previous/next checkpoint (from Live, `⌥⌘←` opens `#latest`; at `#latest`, `⌥⌘→` no-ops).
  - Drag >36pt vertically off Spine or press `Esc` mid-drag → cancels drag with zero state mutation.
- **Return to Live:** Click `Return to Live` or press `⌘L` (never accidental `Esc`). Calipers release (`Motion.move`), inverted pill returns to `ComputerState`, chrome returns to `plane`, live record polling resumes.

## Chain 4: Save a Checkpoint (Instant & Named)
- **Entry A (Instant — disabled in Receipt mode):** Press `⌘S`, click `Save` at Spine head, or pick `Save Checkpoint` in `…` / Sidebar right-click.
  - Immediate ack: Spine head shows `BusySpinner` (key `.computer(id)`).
  - Real state arrival: New checkpoint tick appears cleanly at the Spine head (`Motion.move`). No redundant toast when the computer's Spine is already on screen (quiet toast `"Checkpoint #N saved on <name>"` only when triggered from Sidebar right-click or `⌘K` on a non-active peer).
- **Entry B (Named — disabled in Receipt mode):** Press `⇧⌘S` or `… → Save Named Checkpoint…`.
  - Opens opaque `SaveCheckpointDialog` (`SiloDialog`, 1 optional `Name` field, `Cancel` / `Save checkpoint`). `Return` submits `.createCheckpoint(computer:name:)`.
- **Bad path:** Refused (e.g. another operation under way) → inline error inside `SaveCheckpointDialog`, or error Toast for instant `⌘S`.

## Chain 5: Fork from Any Checkpoint (One Unified Path Everywhere)
- **Entry:** `⇧⌘N`, Workspace `… → Fork from Checkpoint…` (Live) / `Fork #B…` (Receipt), Spine or Timeline right-click `Fork from #N…`, Sidebar right-click `Fork from Latest…`, or `⌘K` → `Fork…`. (Disabled with tooltip `"Save a checkpoint before forking"` when a computer has 0 checkpoints.)
- **Immediate ack:** Every entry opens the exact same opaque **`ComputerFormDialog(mode: .fork(source, checkpoint))`** (`Motion.modal`), pre-selecting the clicked checkpoint (or latest). Focus lands in `Name`.
- **Submit (`Return` or `Fork`):** Button spins until engine adds the forked computer (`ActionEnd.done`).
- **Real state arrival:** Dialog closes, new peer appears in `SidebarView` with quiet fork glyph (`⑂`), and Stage opens the fork in `Live` mode (with `⑂ base #N` origin anchor on its Spine).
- **Bad path:** Refused name or disconnect → Dialog stays open with typed name intact and inline error (no duplicate toast).

## Chain 6: Destructive Action Confirmation (Stop, Restore, Drop, Delete Secret, Destructive Revert)
- **Entry:** Any destructive `UserAction.Kind` (`stop`, `restoreCheckpoint`, `drop`, `deleteSecret`) via `ActionDispatcher` (compile-time enforced `ConfirmedDestructiveAction` token).
- **Immediate ack:** Closes any `Menu`/`Palette`; opens opaque **`SiloDialog.confirm`** (`360pt`, `Motion.modal`) with `KeyFocusSink` responder so keys never leak to background `RecorderTableView`. Displays title (`"Stop dev-box?"`, `"Restore dev-box to #12?"`), 1-line `UserAction.Kind.consequence`, `Cancel` (`.secondary`, `Esc`), and destructive verb (`.destructive`, **`⌘↩`**; bare `Return` swallowed).
- **Confirm (`⌘↩` or click):** Destructive button spins; `Cancel` relabels to `Close`.
- **Real state arrival (`ActionEnd.done`):** Dialog closes (`Motion.modal` out); focus restores to Stage (or `Overview` if active computer was Dropped).
- **Bad paths:**
  - *Engine state rebuilt while dialog open:* Destructive button disables; inline notice says `"The engine's state was rebuilt since this opened. Close and try again."`
  - *Refused / failed:* Inline crimson error inside Dialog (no duplicate toast).

## Chain 7: Inspect Record / Unreadable Lines & Tune Live Boundary
- **Record & Unreadable inspection:** Click any row (or `↑`/`↓` / `J`/`K`) in `Record` while sticky `RecordInspector` (`⌘I`) is open → shows structured fields + collapsible `"Line as recorded"`. Selecting an interleaved `PresentedUnreadableLine` (hollow rail) shows `line.place` + selectable escaped raw bytes.
- **Allowing a reached host from `Record` / `Network`:** Right-click any `host_reached` row → native `NSMenu` → **`Allow <host> on <targetComputer> now`** (names exact computer on cross-fork rows; disabled when that computer's network mode is `Open`/`Closed` or the host is already allowed).
  - Menu closes immediately; submits `.allowHost`.
  - On `ActionEnd.done`, opaque Toast appears: `"Allowed <host> on <computer>"` with history-pinned **`Undo` (`⌘Z`)** offered *only* if this action newly added the host. Recorded rows remain 100% pure recorded facts (zero live policy marks).
- **Allowing a denied host / deep boundary edit (`⌘,`):** Press `⌘,` → `ComputerSettingsPage` opens (Spine smoothly hides). Under **Seen and denied hosts**, click inline **`Allow`** directly on any denied host row, or edit Allowed Hosts / Ports / SSH / Attached Secrets. Press `Esc` (with no field focused) → returns directly to prior lens, scroll row, and selection.

## Chain 8: Orthogonal Multi-Select Filtering & Search (History & Record)
- **Filter (`⇧⌘F` or header Filter icon):** Opens `CommandPalette` in **Filter Mode** (replaces popover while preserving polarzero's 1 Dec searchable multi-select combobox):
  - *History:* searchable `Categories` × `Computers` (including dropped computers with live entry counts).
  - *Record:* searchable `What` (`Model / Tool / Files / Network / Control`) × `Trust` (`Facts / Unverified reports / Gaps / Unreadable`), **unchecked = unfiltered** so picking `Tool` takes **1 click**, and picking `Tool` + `Unverified reports` expresses both axes cleanly.
  - Clicking or pressing `Return` toggles the option **without closing**; `Esc` closes immediately on first press.
- **Active chips & Search (`⌘F`):** Active filter tags and the expanding Search input render in the conditional `28pt` `ActiveFilterStrip` below the Spine (never overflowing the `40pt` header). Typing filters off-main-actor after 120ms debounce.
- **Unwind:** `Esc` blurs/clears Search first → removing last chip & clearing search smoothly collapses `ActiveFilterStrip` back to `0pt`.

## Chain 9: Secrets Lifecycle (Add, Copy Placeholder, Attach, Detach, Delete)
- **Entry:** Sidebar `Secrets` (or `G S`).
- **Add:** Click `Add secret` (or `⌘K` → `Add secret…`) → opaque `AddSecretDialog`. User types Name, pastes value into `SecureSecretField` (`SecretBytes`, redacted in `AppTracer`, never enters Swift `String`), adds `Sent only to` host chips (`Return` commits a non-empty host draft into a chip; `Return` with empty host draft submits the dialog).
  - `SecretBytes` wipes immediately upon handoff to engine.
  - On `ActionEnd.done`: Dialog closes, new secret selects in master list, sticky Toast offers `"Secret <name> is ready. Computers get its placeholder, never its value."` + `Copy placeholder`.
  - *On refusal:* Dialog stays open with Name and `Sent only to` hosts preserved, shows inline refusal AND explicit prompt `"Re-enter the secret value to try again."` (since the previous value was already wiped).
- **Attach:** In the selected secret's detail pane (no per-row form wall), pick a computer from native `NSMenu`, enter `envVar`, click `Attach` (pinned to `projection.history`).
- **Delete:** Click `Delete secret…` (or right-click row) → `SiloDialog.confirm` naming how many computers it is attached to → `⌘↩` → removes from list on `done`.

## Chain 10: Command Palette (`⌘K`) Peer-Targeted Action & Async Copy SSH
- **Peer targeting:** User is reading `dev-box`'s Receipt Diff and wants to pause `try-bun` without switching away. Press `⌘K` → type `try` → arrow to `try-bun` → press **`Tab`** (intercepted via AppKit `NSTextFieldDelegate`) → Palette header pivots to `[try-bun ▸]` → type `pau` → press `Return`. Palette closes (`Motion.modal` out), focus restores to `dev-box` Diff file list untouched, and `try-bun`'s sidebar status mark pulses → `⏸ Paused`.
- **Async `Copy SSH Command`:** Triggered from `⌘K`, Workspace `…`, or Sidebar right-click. Calls `await store.loadSshInfo(computer:)` guarded by `projection.history`: on success writes `info.sshCommand` to pasteboard and shows quiet 4s Toast `"Copied SSH command for <name>"`; on `notSupportedInMvp`, error, or offline shows an error Toast with the exact engine message.

## Chain 11: Manual Record Integrity Verification
- **Entry:** Workspace `… → Verify Record`, `Span Status` chip menu → `Verify Record`, or `⌘K` → `Verify record`.
- **Immediate ack:** Native `NSMenu` / Palette closes immediately (never spins open inside a menu).
- **Real arrival:**
  - *Intact:* Quiet 4s Toast `"Record intact · 1,420 lines"`; next time `…` opens, `Verify Record` shows subtitle `"Last checked: intact"`.
  - *Broken hash:* Highest-severity crimson `Span Status` chip lights on `CheckpointSpineBand` (`"Integrity failed · line 42"`); clicking opens `Jump to line 42` (switches to `Record` and selects line 42, or explains cleanly if line 42 is older than the in-memory window) and `Verify again`.
  - *Unsupported / unreadable:* Error Toast with the engine's exact reason.

## Chain 12: Engine Disconnect, Reconnect & Rebuilt-State Recovery
- **Disconnect:** `ConnectionState` enters `.disconnected`.
  - Sidebar Engine row expands to crimson slash mark `"Not connected"` + `Reconnect` (`⌘R`). If Sidebar is collapsed, Context Header leading edge shows the `ConnectionMark`.
  - Context Header shows quiet `"Last read HH:mm"` stamp (no 32pt banner shoving content down).
  - All `EngineBusyMark` spinners freeze to a still ellipsis; mutating controls disable with calm tooltips; all cached views stay readable/scrollable.
  - Unresolved actions appear on their computer's sidebar row — and any computer-less unresolved action (`setUpComputer`, `addSecret`, `deleteSecret`, `links`, `closePort`) appears in the Sidebar Engine footer badge/menu (`"1 action waiting"`).
- **Reconnect / State Rebuilt:** Engine returns (`syncing` → `live`).
  - Cached views refresh in place without blanking. Navigation Back/Forward stack clears on history rebuild; open `SiloDialog` targeting a prior-history ID disables its confirm button with `"The engine's state was rebuilt since this opened. Close and try again."`

## Chain 13: Receipt Copy & File Export (`Copy ⌄` / `⇧⌘C` / `⇧⌘E`)
- **Entry:** Primary click on Receipt header `Copy` or `⇧⌘C` (copies Markdown); chevron `Copy ⌄` menu for `Copy JSONL`, `Export Markdown…` (`⇧⌘E`), `Export JSONL…`, or `Export Receipt Bundle…`.
- **Immediate ack:** Copy button shows `BusySpinner` while engine generates bytes (`ReceiptCopy` pinned to `projection.history`); on success morphs briefly to `✓ Copied` (`Motion.tactile`).
- **File export (`NSSavePanel`):** Opening `NSSavePanel` sets `WindowPresentationCoordinator.isSystemPanelActive = true` (blocking `⌘K` and `SiloDialog` until panel ends). On confirm, validates path and calls `store.exportReceipt` / `store.exportReceiptBetween` pinned to `history` (honoring `Wave2AuditReproducerTests.wave2F`).
- **Arrival & bad paths:**
  - *Written:* Quiet 4s Toast `"Receipt exported."`
  - *Path error (`UserText.exportPathNotAbsolute`, `exportPathGoesUp`, `exportFolderMissing`, `exportFileIsLink`) or history mismatch / engine error:* Opaque error Toast naming the exact reason; clipboard or disk is untouched if history changed mid-export.
