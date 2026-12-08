# 02 — Complete View, Component & State Matrix

Every view in the redesigned Mac app—exact layout, when it shows, what gets deleted from the current 130 non-`DesignSystem` `View` structs (157 total), and explicit view-by-state coverage across all 11 `ComputerState` cases and 12 UI states.

---

## 1. Structural Deletion Ledger (Current MVP → Target)

| Current MVP Surface | Baseline | Fate | Replaced By |
|---|---|---|---|
| `TopBar` + `TopBarIsland` + `PeerTabStrip` + `PeerSwitcherLayer` | 40pt bar + 2 glass islands + 3 fallback modes + dropdown | **Delete** | Collapsible `204pt` `SidebarView` (`⌥⌘S`) + collapsed header controls |
| `WorkspaceBar` + `ReceiptStrip` + `ReceiptFactsPanel` + `RecorderSubBar` | 4 stacked bars (`140–172pt`) + 180pt push-down panel | **Delete** | `40pt` `ContextHeader` + `36pt` `CheckpointSpineBand` (`76pt` base) + conditional `28pt` `ActiveFilterStrip` + Inspector no-selection Receipt summary |
| 12 `.popover(` menus/pickers/confirmations | 12 across 6 files | **Delete all 12** | Native `NSMenu`, `CommandPalette` Filter Mode, instant `⌘S`, Spine zoom, Sidebar Engine menu |
| 3 blocking `.sheet(` views | 3 across 2 files | **Delete all 3** | `ComputerSettingsPage` (`⌘,`), `ComputerFormDialog` (New + Fork), `SiloDialog.confirm` |
| `SecretsPanel` (640pt glass modal + per-row `Attach to` form wall) | 750 lines | **Delete** | Master-Detail `SecretsPage` + `AddSecretDialog` |
| `TimelineCheckpointCard` + `TimelineCompareBar` + `TimelineRail` (188pt) | Card + jumping bar + duplicate peer list | **Delete** | Single-click → Receipt, Shift-click / drag-sweep span, inline lane names, right-click `.contextMenu` |
| `OverviewModeBar` duplicate `New computer` + fake `HistoryFilterFieldStyle` | 2 redundant/fake controls | **Delete** | Sidebar `+` (`⌘N`) + `CommandPalette` Filter Mode |
| `RecordStaleBand` + 3 stacked `WorkspaceSpanNotices` + `[Now]` badge | Up to 112pt of banners | **Delete** | Single clickable `Span Status` chip on `CheckpointSpineBand` + interleaved unreadable rows in `RecorderTable` |
| 8 ad-hoc `ButtonStyle`s / 7 diverging row styles | 7–8 implementations | **Unify → 1** | `SiloListRow` (SwiftUI) + shared tokens with AppKit `RecorderTable` |

---

## 2. Exhaustive View Inventory (17 Views)

### A. Shell & Launch

#### V1. `AppShellView` (Window Root)
- `HStack(spacing: Space.none)`: collapsible `SidebarView` (`204pt` default, `184–248pt` resizable, collapses to `0pt` via `⌥⌘S`) | `Hairline(vertical)` | `StageContainer`.
- `StageContainer` routes through expanded `ActiveView` in `SiloAppCore` (`.overview`, `.computer(UInt64)`, `.computerSettings(UInt64)`, `.secrets`) — ensuring dropped computers or engine history rebuilds cleanly prune routes and navigation history (depth 32).
- While `store.projection == nil`, Stage shows `WaitingForEnginePage` (V2) and Sidebar stays hidden behind a `40pt` top `WindowDragHandle` so the window remains draggable.
- Overlays owned exclusively by `WindowPresentationCoordinator`: max 1 of `CommandPalette` (S3) or `SiloDialog` (S4) mounted; blocked while `NSSavePanel` is open. `ToastOverlay` (V17) floats bottom-trailing.

#### V2. `WaitingForEnginePage` (Initial Launch / No Projection)
Preserves all three real states from `app/Sources/SiloAppUI/Shell/RootShellView.swift` (lines 868–900):
1. **Syncing:** Quiet `SiloLogoMark` + `BusySpinner` + `"Reading the engine's state…"`.
2. **Engine unreachable:** `SiloLogoMark` + `"Waiting for Silo's engine"` + mono command hint ``Start `silo-engine` to connect.`` + `Reconnect now` button (`⌘R`).
3. **Other connection/protocol failure (e.g. `versionUnsupported`, `unauthenticated`):** Crimson error mark + specific `SiloError.userMessage` headline + `Reconnect now` button.

#### V3. `SidebarView` (`204pt`, collapsible via `⌥⌘S`)
- **Top strip (`40pt`, traffic-light aligned):** Traffic-light inset + `⌘K` icon button + Sidebar collapse toggle (`sidebar.left`).
- **Primary:** `Overview` (`⌘1`) — filled **amber** waiting count badge *only* while `projection.links.count > 0`.
- **Computers section** (`Computers` sentence-case section header + inline `+` icon `⌘N`):
  - Flat, drag-reorderable peer rows (`28pt` `SiloListRow`, `⌘2`–`⌘9` contiguous). Never nested (`computers-are-peers`).
  - **Row priority order** (so names never crush below `80pt`):
    1. Leading `ComputerStatusMark` (`8pt`, all 11 states) + Computer name (`13pt`, middle-truncated, `layoutPriority(2)`).
    2. Trailing priority 1 (always shown when present): amber `WaitingDot` (`6pt`, link waits) OR `EngineBusyMark` (action under way / unresolved on this computer).
    3. Trailing priority 2 (shown when room allows): quiet fork glyph (`arrow.triangle.branch`, `ink3`).
    4. Trailing priority 3 (shown when parked in Receipt mode and room allows): quiet plain mono span tag (`#4→#7` or `#4`, `ink3` — **never** inverted fill, keeping inverted pill exclusive to the Workspace Header).
  - Clicking a peer calls **`store.selectComputer(id)`** (preserves any parked Receipt scope!). Right-click opens native `NSMenu` (incl. `Open Live` calling `store.openComputer(id)`).
- **Footer (pinned bottom, separated by `Hairline`):**
  - `Secrets` row (key glyph + quiet count when >0; opens `SecretsPage`).
  - `Engine` status row: **quiet when live** (`ConnectionMark` emerald dot only, tooltip `"Engine connected"`). When not live, or when any computer-less action (`setUpComputer`, `addSecret`, `deleteSecret`, `approveLink`, `denyLink`, `closePort`) has an unresolved outcome, expands to show concise status text (`"Not connected"`, `"Reconnecting…"`, or `"1 action waiting"`). Clicking opens native `NSMenu` (preloaded + refreshed in `menuNeedsUpdate:`): Event #, Recorder state, Computers count, any unresolved actions, and `Reconnect now` (`⌘R`).
- **Collapsed Sidebar Header:** Whenever Sidebar is collapsed (`0pt`), `ContextHeader` smoothly inserts at its leading edge: traffic-light inset + Sidebar expand icon + (only when non-live or unresolved) `ConnectionMark` + (only when asks wait) amber waiting count badge linking to Overview.

---

### B. Level 1 — Overview

#### V4. `OverviewPage` (Container)
- **Context Header (`40pt`):** `Overview` (`13pt semibold`) · `Timeline | History` `SiloSegmentedControl` · Spacer ·
  - *In Timeline:* `Flagged (N)` chip (only when `flags > 0`), `Fit` zoom icon (`⌘0`), zoom `-`/`+` icons.
  - *In History:* `Filter` icon (`⇧⌘F`, opens Palette Filter Mode), `Search` icon (`⌘F`, opens `ActiveFilterStrip`), quiet `Partial history` chip (only when `store.historyIsPartial == true`).
- **`OverviewAsksStrip` (strictly conditional, `0pt` when `projection.links.isEmpty`):**
  - Collapsible `28pt` amber-railed header (`"1 link waiting"` / `"N links waiting"`) + `36pt` rows (scrolls past 3.5 rows): 2pt amber left rail · computer mono tag · bold verified host (`LinkHost.plain`) · mono URL (middle-truncated, selectable, tooltip full URL) · optional `localhost:PORT` mono badge · `Deny` (`.secondary`) · `Open in browser` (`.primary`—amber stays on the rail, never tinting a granting button). Inline crimson refusal renders directly below URL if an answer fails (no duplicate toast).

#### V5. `OverviewTimelineView` (Default Overview Mode)
- **Layout:** Full-width interactive branching canvas (`TimelineCanvas`). Drops the redundant 188pt left rail (Sidebar already lists peers in order) and draws each peer's name **inline at the left of its lane** (clean `44pt` lane height; shows computer name + fork-origin cue `from #N` when parent is disconnected; status dots live in the Sidebar).
- **Checkpoint triggers & branches:** Distinct subtle marks for all 4 `CheckpointTrigger` cases (`asked` filled dot, `scheduled` small tick, `beforeRestore` / `beforeDrop` hollow ring); post-restore off-branch checkpoints render on a raised `"Earlier branch"` rail above the active line.
- **Direct Interactions (honors taken `first-screen-branching-timeline`):**
  - **Hover checkpoint:** crisp inline readout (`#41 · auth refactor · 3m ago`, ≤6 words).
  - **Single-click checkpoint `#N`:** zooms directly into that computer scoped to **`ReceiptSpan(endingAt: N)`** (spatial lane → Spine handoff via `Motion.move`).
  - **Shift-click checkpoint `#A` (anchor) then `#B` (target)** OR **drag-sweep along a lane / across parent→fork:** Shift-click #1 pins a quiet inline anchor highlight on `#A` (no navigation yet, `Esc` clears); non-ancestor nodes dim so invalid pairs cannot be picked; Shift-click #2 opens `ReceiptSpan(from: A, to: B)`.
  - **Single-click live tail or lane name:** calls `store.openComputer(id)` (`Live` mode).
  - **Right-click checkpoint (via AppKit `NSView.menu(for:)` hit-test):** native `NSMenu` (`Open Receipt #N`, `Set as Start`, `Set as End`, `—`, `Fork from #N…`, `Restore to #N…`).
  - **Keyboard:** `↑`/`↓` lanes, `←`/`→` checkpoints, `⇧←`/`⇧→` span, `Return` open Live (lane) or Receipt (checkpoint/span).

#### V6. `OverviewHistoryView` (Chronological Fleet Log)
- **Rows (`30pt` `SiloListRow`, exact `5 × 6pt` dot-pitch multiple):**
  - `EpistemicRail` (`12pt`) · `Time` (`72pt` tabular `monoMeta` `ink2`) · `Category` (`108pt` plain `meta` `ink2` — zero boxed pill per row) · `Computer` (`120pt` clickable mono link, strikethrough `ink3` if dropped) · **`entry.shortTitle`** (`13pt` `ink`, drops redundant repeated computer name; self-contained `entry.title` preserved in `SiloAppCore` for VoiceOver & `HistoryTests`) · trailing hover/selection action button showing **`revert.title`** verbatim (e.g., `Restore #12`, `Revoke`, `Set back to open`, `Detach` — never vague `"Revert"`!).
- **Filtering & Search:** `Filter` (`⇧⌘F`) opens `CommandPalette` Filter Mode (searchable `Categories × Computers`, including dropped computers with live entry counts, stays open on toggle). `⌘F` opens inline search in `ActiveFilterStrip` (off-main-actor 120ms debounced filter over up to 19k entries). Active category & computer tags show as removable chips in `ActiveFilterStrip` and persist in `SiloStore`.

---

### C. Level 2 — Computer Workspace

#### V7. `WorkspaceHeader` (`40pt`) + `CheckpointSpineBand` (`36pt`)
- **Header (`40pt`, left-aligned — verified fit at `755pt` stage width):**
  - **Leading:** `[Collapsed-sidebar inset/controls if collapsed]` · Computer name (`13pt semibold`, middle-truncates down to `84pt`) · **Mode Slot:**
    - *Live:* Exact `ComputerState` indicator covering all 11 cases (`● Running`, `⏸ Paused`, `○ Stopped`, `◌ Not observed`, or pulsing transitional `Setting up…` / `Starting…` / `Stopping…` / `Pausing…` / `Resuming…` / `Dropping…` / `Restoring…`). Clicking opens Lifecycle `NSMenu` (valid transitions only; disabled while transitional/held; includes `Stop…` for `.notObserved` per `Models.swift:42`).
    - *Receipt:* **Inverted high-contrast mono pill** (`#12 → #15` or `#15`, `ink` fill / `canvas` text — exclusive to this slot).
  - **Left-aligned `SiloTextTabStrip`:** `Record · Diff · Network · Traffic` (+ 14pt vertical hairline + extension lenses such as indigo `Audit`).
  - **Spacer**
  - **Trailing (compact, fits `755pt`):**
    - *Live:* `[Filter icon]` `[Search icon]` · `[NetworkMode NSMenu pill]` · `[… NSMenu]`.
    - *Receipt:* `[Filter icon]` `[Search icon]` · `[Copy ⌄]` (primary click copies Markdown; chevron opens native `NSMenu` for Copy/Export) · `[Return to Live]` (`.primary`, `⌘L`) · `[… NSMenu]` (holds `Fork #B…`, `Restore #B…`, `Verify Record`, `Computer Settings…`, `Drop Computer…`).
- **Spine Band (`36pt`, full stage width, `plane` in Live / `receiptChrome` in Receipt):**
  - **Leading:** Fork origin anchor (`⑂ base #2`) when forked.
  - **Center (flex, 100% of remaining width):** Interactive `CheckpointSpine` canvas with horizontal scroll & pinch zoom (`NSView.menu(for:)` hit-tested right-click per tick).
    - *0 checkpoints:* `Origin ──── ● Now` with inline `Save` (`⌘S`) at head.
    - *Receipt `#N` (`from == nil`):* Left caliper sits at origin, right caliper at `#N`. *Receipt `#A → #B`:* Calipers bracket `#A` to `#B`, out-of-span ticks dim to 35%, `Now` turns hollow with dotted trailing track.
    - Drag left/right caliper (swaps if crossed), drag body to slide, drag >36pt vertically or press `Esc` to cancel; trackpad haptic alignment detent on snap.
  - **Trailing:**
    - Receipt summary trigger (`N facts` / `N+ facts` when `omittedFacts > 0`, honoring `EpistemicTests.swift:98-123`) — clicking toggles/focuses the Receipt summary in `RecordInspector`.
    - Single clickable **`Span Status` chip** (absent when clean; **strict severity precedence**: `1. Integrity failed` [crimson] → `2. Receipt/bounds load error` [crimson] → `3. N gaps` [amber] → `4. N unreadable` [neutral] → `5. Last read HH:mm` stale error [neutral] → `6. Truncated` [neutral]). Clicking opens native `NSMenu` with details + recovery actions (`Jump to line N`, `Jump to next gap`, `Jump to unreadable line`, `Read full record`, `Try again`, `Verify record`).

#### V8. `FlightRecorderLens` (`Record`) + V9. `RecordInspector`
- **Geometry:** AppKit virtualized `NSTableView` (`24pt` rows, `13pt` SF Mono summaries in `ink`, quiet `ink2` time & tag; interleaves **`PresentedUnreadableLine`** at exact `RecordLog.entries` positions with its hollow double-line rail!) + **sticky trailing `RecordInspector`** (`⌘I`, `320–480pt` resizable, `300pt` min; never auto-opened/closed by clicking a row or pressing `Esc`).
- **Orthogonal Filter (`⇧⌘F` Palette Filter Mode, unchecked = unfiltered so 1 click filters to `Tool`):**
  - **What:** `Model`, `Tool`, `Files`, `Network`, `Control`.
  - **Trust:** `Facts`, `Unverified reports`, `Gaps`, `Unreadable`.
  - Filtering by `What = Tool` keeps `Gaps` and `Unreadable` visible unless excluded on the `Trust` axis, and naturally expresses `"Tool" + "Unverified reports"`.
- **`RecordInspector` (`36pt` header + body):**
  - *Row selected (normal line):* `EpistemicRail` + humanized title (`Tool call · bash`, `Host reached · api.github.com`) + `Copy JSON` + close `×`. Structured metadata (source, time, ancestor computer if cross-fork, clean key-value fields) above collapsible syntax-highlighted `"Line as recorded"`.
  - *Row selected (`PresentedUnreadableLine`):* Hollow rail + `line.place` (`"Line 12"` / `"After line 11"`) + selectable escaped raw bytes (preserves `Wave2AuditReproducerTests.wave2H`).
  - *No row selected in Receipt mode:* Shows `"What Silo saw"` verified receipt facts list (replaces the old 180pt push-down `ReceiptFactsPanel` with zero layout jump!).
  - *No row selected in Live mode:* Calm summary of active span (`N lines`, filter state, `Verify record` status if checked).

#### V10. `DiffLens` (`Diff`) + `DiffDetail` (Master-Detail, `⌘I` disabled)
- **Live pair picker (preserves `what-a-receipt-is-v2` sibling comparison & `LiveDiffPick` auto-advance):** In Live mode, top of the left file list (`30pt` header row inside the pane, not a full-width chrome bar) hosts a compact native `NSMenu` pair (`From #40 → To #41 ▾` + `+A ~M -D` counts). In Receipt mode, shows read-only `#A → #B` (or `#N`) + counts synced directly to the Spine.
- **Left list (`300–380pt` resizable):** `30pt` `SiloListRow` per `DiffRow` (`+`/`−`/`~` glyph, mono path with dimmed directory and crisp filename, byte delta). `↑`/`↓` (`J`/`K`) navigation; `⌘F` filters file paths.
- **Right `DiffDetail` (honest to real `DiffRow` schema):** Path breadcrumb, change kind, `sizeBefore → sizeAfter` byte delta, recorded `file_change` lines for that path in the span (with epistemic rails), and syntax-highlighted hunks (`CodeSyntax`) once engine diff hunks are added. When engine returns `notSupportedInMvp`, renders structured `DiffUnavailableCard` above recorded `file_change` facts.

#### V11. `NetworkLens` (`Network`) (Full-width list, `⌘I` disabled)
- Strictly recorded `host_reached` facts for the active span (`mac-app-design-v2`: **zero live policy badges on recorded rows**).
- Columns (`30pt` `SiloListRow`): `EpistemicRail` · `Host` (`13pt` mono) · `Connections` · `Sent` · `Received` · `Last seen`. Sortable by column header; `⌘F` filters hosts; `↑`/`↓` (`J`/`K`) navigation.
- Right-click any host row (`NSTableView` / `SiloMenu`): `Allow <host> on <computer> now` (disabled if mode is `Open`/`Closed` or host is already allowed; names exact computer on cross-fork rows), `Copy host`, `Filter Record to host`, `Computer Settings…`.

#### V12. `TrafficLens` (`Traffic`) + `TrafficDetail` (Master-Detail, `⌘I` disabled)
- **Left list (`340–420pt` resizable):** Sticky `26pt` conversation group headers (`"No conversation named"` when unnamed—never asserts "standalone") + `30pt` `SiloListRow` per `model_call` / `tool_call`. Header `Filter` (`⇧⌘F`) toggles `Model` / `Tool`; `⌘F` searches models, tools, conversations. Supports `Esc` to deselect (fixes un-deselectable `picked ?? calls.last` bug).
- **Right `TrafficDetail`:** `EpistemicRail` + model/tool title + provider/turn/status/source metadata + readable formatted payload fields above collapsible `"Line as recorded"`.

#### V13. `ComputerSettingsPage` (`⌘,` inside a computer)
- **Header (`40pt`):** `← <name>` (`Esc`) · `Settings` · quiet freshness chip **only when not live** (`"Reading…"` during `.syncing`/`.resyncing`, `"Offline · last read"` during `.disconnected`; **no `[Now]` badge when live**).
- **Spine Band: HIDDEN** (visually enforces live engine state vs. time-scoped lenses). Reloads `loadHosts` + `loadSshInfo` on `WorkspaceReload`.
- **Body (`680pt` centered column, `Space.xxl` between sections):**
  1. **Network mode:** `SiloSegmentedControl` (`Open | Limited | Closed`) + 1-line factual summary.
  2. **Allowed hosts:** Inline field + `Allow` + `SiloListRow` list with `Revoke`.
  3. **Seen and denied hosts:** Separate read (`Refresh` + inline `Allow` per denied/seen row—the primary 1-click host-approval loop!).
  4. **Ports:** Guest port field + **`PortKind` (`Forward | One-shot callback`)** selector + `Open port` + active port list showing `PortState` (`Opening / Open / Closing`), `guest → localhost:host`, and `Close`.
  5. **SSH access:** `13pt` mono command + `Copy` + alias / user / SSH config installed status (honest `notSupportedInMvp` card when engine does not support SSH yet).
  6. **Attached secrets:** List of secrets attached to *this* computer (`envVar`, placeholder `Copy`, `Detach`) + clean inline `Attach secret` control (secret `NSMenu` + `envVar` field + `Attach`, pinned to `projection.history`).
  7. **Computer lifecycle:** `Stop computer…` and `Drop computer…` (both route through `SiloDialog.confirm`; never named "Danger Zone").

#### V14. `SecretsPage` (Sidebar `Secrets`, `G S`) — Master-Detail (`⌘I` disabled)
- **Header (`40pt`):** `Secrets` + count · `Search` (`⌘F`) · `Add secret` (`.primary`). Spine hidden.
- **Left (`280pt`):** `SiloListRow` per secret (mono name, allowed-host count, attached-computer count; `↑`/`↓` navigation; right-click `Copy placeholder`, `Delete secret…`).
- **Right detail:** Secret name + copyable placeholder (`silo-secret-<id>`) · **`Sent only to`** host list (keeps distinct name from computer's `Allowed hosts`) · **Attached computers** (`SiloListRow` per attachment with `envVar` + `Detach`, plus one clean `Attach to computer` row: peer `NSMenu` + `envVar` input + `Attach`) · `Delete secret…` (`SiloDialog.confirm`).

#### V15. `CommandPalette` (S3) & `SiloDialog` (S4)
- **`CommandPalette` (`580pt`):** Command Engine (`⌘K`, AppKit `NSTextFieldDelegate` for `Tab` peer-pivot) + Multi-Select Filter Mode (`⇧⌘F` for History & Record).
- **`SiloDialog` (opaque):** `ComputerFormDialog` (`New` & `Fork`), `SaveCheckpointDialog` (`⇧⌘S` named checkpoint — object creation belongs in Dialog, not Palette), `AddSecretDialog` (re-enter value prompt after refusal since `SecretBytes` wipes on send; `Return` in `Sent only to` commits host chip first and submits only when host draft is empty), `ConfirmDialog` (`KeyFocusSink`, swallows bare `Return`, accepts `⌘↩` and `Esc`).

#### V16. `MenuBarDeck` (`340pt`, macOS `MenuBarExtra`)
- Native macOS menu-bar glass, shared `Palette` / `SiloListRow` / `StatusMarks` / copy.
- Handles `projection == nil` (`Waiting for Silo's engine`), connection line + `Reconnect now`, Waiting Links (max 4 shown + `"N more in Overview"`, `LinkHost.plain` spoofing guard, `callbackPort` badge, inline `answer.problem` errors, `Deny` `.secondary` + `Open in browser` `.primary`), Peer Computers (max 8 + `"N more in Overview"`, status mark, waiting dot, `NetworkModeGlyph`, `EngineBusyMark` when held, Play/Pause/Resume/Stop incl. `.notObserved` Stop, inline `store.lastProblem`, allowlisted compact inline Stop confirmation via `ConfirmedDestructiveAction` token since main window may be closed; clicking a row closes MenuBarExtra, clears blocking modals via `WindowPresentationCoordinator`, selects computer, and brings main window forward), Footer (`Overview`, `Open Silo`, `Quit Silo`).

#### V17. `ToastOverlay` & Future Extension Lens Slot
- `ToastOverlay`: Opaque `elevated` cards, `items.suffix(3)` visible, sticky priority for errors/placeholders/Undo (`⌘Z`).
- Extension lens slot (`Audit`, etc.): Sits after a `14pt` vertical hairline in `SiloTextTabStrip`, renders indigo accent and `Opinion` tags, scoped identically to Live or Receipt.

---

## 3. View-by-State Coverage Matrix (All 17 Views × Key States)

| View | Empty / Zero | Loading (First) | Live | Receipt / Cross-Fork | Anomaly (Gap/Unreadable/Fail) | Offline / Stale | Error / Refusal | Narrow (`960×620`) |
|---|---|---|---|---|---|---|---|---|
| **V2 Waiting** | Waiting msg + CLI hint | Syncing spinner | N/A | N/A | Protocol/auth fatal headline | Reconnect button | Inline `userMessage` | Centered max `420pt` |
| **V3 Sidebar** | `Computers` + `+` button | Hidden until projection | Live dots, quiet Engine dot | Plain mono `#A→#B` tag (priority 3) | Engine row lists computer-less unknown actions | Engine row expands `"Not connected"` | Peer busy/unknown dot | Collapses to `0pt` (`⌥⌘S` or auto <`1120pt` w/ Inspector) |
| **V4 Overview** | Timeline zero-state card | In-place lane placeholders | Asks strip only if links > 0 | N/A | `Flagged (N)` pill | Header `"Last read HH:mm"` | Inline per-ask crimson error | Header icons stay 1 line |
| **V5 Timeline** | Centered `New computer` card | Muted swimlane bars | Inline lane names + live tails | Shift-click anchor dims non-ancestors | Flagged dots + earlier restore branch | Disables Fork/Restore in menu | Inline checkpoint-read retry | Horizontal scroll + pinch zoom |
| **V6 History** | `"No history yet."` / `"No matches."` | In-place `30pt` skeletons | Live events prepend calmly | N/A | `Partial history` chip in header | Disables revert buttons | Error toast / Confirm inline | Truncates title; keeps time & computer |
| **V7 Header+Spine** | `Origin ── ● Now` + `Save` | Subtle spine skeleton | 11-state slot + live verbs | Inverted `#N`/`#A→#B` + `receiptChrome` + calipers | `Span Status` chip (severity-ordered) | `EngineBusyMark` stills; verbs disabled | `Span Status` menu shows error + `Try again` | Left-aligned; fits `755pt` stage cleanly |
| **V8–V9 Record** | Structured empty notice | In-place `24pt` rows | Streaming `NSTableView` (no bounce) | Ancestor tag + Inspector `"What Silo saw"` | Interleaved hollow unreadable rows + amber gaps | Keeps cached lines; `Span Status` `"Last read"` | `Span Status` menu `Try again` | Auto-collapse sidebar; hide line#/ms <`540pt` |
| **V10 Diff** | `"Save two checkpoints…"` | In-place file rows | Live `From→To` menu + auto-advance | Locked `#A→#B` + counts | `DiffUnavailableCard` + `file_change` facts | Keeps cached diff | Inline retry button | `240pt` min file list |
| **V11 Network** | `"No hosts reached yet."` | In-place host rows | Recorded `host_reached` tally | Span-scoped `host_reached` tally | `Span Status` on Spine | Keeps cached rows; `Allow` disabled | `Span Status` / toast | Right-aligned numeric columns shrink gracefully |
| **V12 Traffic** | `"No traffic recorded…"` | In-place call rows | Grouped by conversation / unnamed | Span-scoped calls + ancestor tag | `Span Status` on Spine | Keeps cached calls | Inline error state | `260pt` min call list |
| **V13 Settings** | Empty host/port/secret notices | Per-section `Reading…` rows | Spine hidden; no `[Now]` badge | N/A (always live state) | Unsupported SSH card | Header `"Offline · last read"`; edits disabled | Inline refusal below action | `680pt` column shrinks cleanly with `Space.lg` gutter |
| **V14 Secrets** | `"No secrets yet."` + `Add secret` | In-place list rows | Master-detail vault | N/A | N/A | Edits disabled | Inline error in detail / Dialog | `220pt` min secret list |
| **V15 Palette/Dialog** | `"No match yet."` + loading footnote | Checkpoint loading footnote | Live context verbs | Receipt verbs (`Copy`, `Export`, `Fork`, `Restore`) | Stale-history notice disables confirm | Disables submit with calm message | Inline crimson error; `AddSecret` asks re-entry | Max width `window - 32pt`, height ≤`75%` |
| **V16 MenuBar** | `"No computers yet."` + `New` | `"Waiting for Silo's engine"` | Live peers + waiting asks | N/A | Inline per-link / per-peer errors | `"Not connected"` + `Reconnect` | Inline crimson refusal | Fixed `340pt` |

*(Dark, Light, High Contrast, and Reduce Motion apply globally across all 17 views via `Palette` and `Motion`.)*
