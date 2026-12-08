# 03 — Navigation Graph, Menus, Command Engine & AZERTY+QWERTY Keys

Every navigation edge, exact transition, single `Esc` unwind stack, native `NSMenu` & right-click matrix, `CommandPalette` schema, and cross-layout (**Apple French AZERTY**, **French-PC AZERTY**, and **US QWERTY**) keyboard grammar covering all **20 `UserAction.Kind`s**.

---

## 1. Navigation Graph & Exact Transitions

| From | Trigger | To | Transition | State Preserved |
|---|---|---|---|---|
| Any Page | `⌘1`, `G O`, click `Overview` | `OverviewPage` (last mode; `G O` focuses Overview) | `Motion.stage` (`0.12s`) | Timeline scroll/zoom; History filters |
| `Overview: Timeline` | Segmented control, `G H` | `Overview: History` | `Motion.stage` (`0.12s`); thumb glides (`Motion.move`) | Persisted `historyCategories` + `historyComputers` |
| `Overview: Timeline` | Click lane name or live tail | `ComputerWorkspace` (`Live`, `store.openComputer(id)`) | `Motion.move` (`0.28s` spring: lane → `CheckpointSpineBand`) | Last lens & inspector width of that peer |
| `Overview: Timeline` | Single-click `#N` or Shift-click / drag-sweep `#A → #B` | `ComputerWorkspace` (`Receipt`, `ReceiptSpan(endingAt: N)` or `ReceiptSpan(from: A, to: B)`) | `Motion.move` (`0.28s` spring: clicked `#N` stays anchored as caliper grows) | Exact span (incl. ancestor→fork) |
| Any Page | `⌘2`–`⌘9`, `⌥⌘↑`/`↓`, click sidebar peer, `⌘K` peer | `ComputerWorkspace` (**`store.selectComputer(id)`**) | `Motion.stage` (`0.12s`); sidebar highlight glides (`Motion.move`) | **Preserves each peer's parked Live/Receipt scope**, lens, search, inspector width |
| `Workspace: Live` | Click/sweep Spine, or `⌥⌘←` (opens `#latest` receipt) | `Workspace: Receipt` | **`0pt` layout jump**; `Motion.move` calipers lock; `plane → receiptChrome`; mode slot flips to inverted `#N`/`#A→#B`; trailing verbs swap | Current lens stays open and rescopes immediately |
| `Workspace: Receipt` | Click `Return to Live`, `⌘L` | `Workspace: Live` | `Motion.move` calipers release; `receiptChrome → plane`; inverted pill returns to `ComputerState`; verbs swap back | Lens stays open; live record polling resumes |
| `Workspace: Lens A` | Click text tab, `G R`/`D`/`N`/`M`, `View` menu | `Workspace: Lens B` | `Motion.stage` (`0.12s`); 2pt tab underline glides (`Motion.move`); Header + Spine stay still | `Record` `NSTableView` stays alive underneath preserving scroll anchor |
| `Workspace` | `⌘,`, `G C`, `… → Computer Settings…`, Network menu | `ComputerSettingsPage` (`.computerSettings(id)`) | `Motion.stage` (`0.12s`); Spine smoothly hides (`Motion.move`) | Exact prior lens, scope, scroll & selection saved |
| `ComputerSettingsPage` | Click `← <name>`, `Esc` (when no field focused), `⌘,` | Prior `Workspace` lens & scope | `Motion.stage` (`0.12s`); Spine smoothly returns (`Motion.move`) | Exact prior scroll & selection restored |
| Any Page | Sidebar `Secrets`, `G S` | `SecretsPage` (`.secrets`) | `Motion.stage` (`0.12s`) | Selected secret preserved during session |
| Any Page | `⌃⌘←` / `⌃⌘→` *(Xcode Back/Forward; does NOT collide with macOS Mission Control `⌃←`/`⌃→`)* | Back / Forward stack (depth 32; pruned on dropped computer, cleared on engine history rebuild) | `Motion.stage` (`0.12s`) | Restores `(ActiveView, scope, lens)` |
| Any Page | `⌥⌘S` or sidebar toggle | Sidebar `204pt ↔ 0pt` | `Motion.move` (`0.28s` spring); traffic-light inset glides into header | Persisted in `@AppStorage` |
| `Record` | `⌘I` or header Inspector toggle | Sticky trailing `RecordInspector` (`320–480pt ↔ 0pt`) | `Motion.move` (`0.28s` spring; auto-collapses sidebar below `1120pt`) | Persisted in `@AppStorage`; never auto-opened/closed by selection or `Esc` |
| Any Page | `⌘K` (Command Engine) / `⇧⌘F` (Filter Mode) | `CommandPalette` (S3) | `Motion.modal` (`0.20s` spring in / `0.10s` out) | Weak unwrapped `firstResponder` saved & restored if live |
| Any trigger | `⌘N`, `⇧⌘N`, `⇧⌘S`, `Add secret`, or destructive verb | `SiloDialog` (S4) | `Motion.modal` (`0.20s` spring in / `0.10s` out) | Closes any `Menu`/`Palette`; blocked while `NSSavePanel` is open |

---

## 2. Deterministic Global `Esc` Unwind Stack & `G`-Chord State Machine

`WindowPresentationCoordinator` owns one window-level key dispatcher (gated on `!(responder is NSTextView && responder.isEditable)`, `!isSecretFieldActive`, `!hasMarkedText()`, no active modal/`NSMenu`/`NSSavePanel`; `RecorderTableView.keyDown` forwards `J`/`K`/`G`/`F` without beeping).

### `G`-Chord State Machine
- Pressing bare `G` (outside editable text fields, modals, and IME composition) enters `.awaitingSecondKey` with a `1.0s` timeout and shows a quiet bottom-leading pill (`G …`).
- Valid second letter (`O`, `H`, `S`, `R`, `D`, `N`, `M`, `C`) navigates immediately and clears state (workspace-only chords `R`/`D`/`N`/`M`/`C` no-op cleanly if no computer is open).
- Any other key cancels silently without system beep; `Esc` cancels immediately.

### Ordered `Esc` Unwind Chain (Zero Traps)
1. **Active pointer drag** (Spine sweep/trim/slide, sidebar peer drag) → cancel drag cleanly, zero state mutation.
2. **Active `G`-chord pending state**, Timeline **`Set as Start` / Shift-click anchor**, or Timeline keyboard span → cancel pending state.
3. **Active `SiloDialog` (S4)** → always closes dialog UI cleanly (detaches post-`done` auto-navigation; button reads `Close` while busy; never cancels in-flight engine call) and restores live `firstResponder`.
4. **Active `CommandPalette` (S3):**
   - If opened directly into a sub-mode (`⇧⌘F` Filter Mode) → closes immediately on first `Esc`.
   - If pivoted from root (`Tab` on peer or nested choice) → steps back to root query.
   - Else if query non-empty → clears query.
   - Else → closes Palette and restores live `firstResponder`.
5. **Native `NSMenu` (S2) or `NSSavePanel`** → handled natively by macOS.
6. **Focused editable text field** (Settings host/port/env input, Secrets input, or `ActiveFilterStrip` Search `⌘F`) → blurs field (and clears Search if empty) — **never** pops `ComputerSettingsPage` while typing!
7. **`ComputerSettingsPage`** → returns to the computer's prior Workspace lens & scroll position.
8. **Active non-empty Search query** (when field is already unfocused) → clears search query.
9. **Selected row** (in `Record`, `History`, `Traffic`) → clears selection (never hides sticky `⌘I` `RecordInspector`).

*(Intentional rule: `Esc` does **not** exit Receipt mode back to Live, preventing an extra `Esc` after a cancelled drag or cleared search from wiping a scrubbed span. Use **`⌘L`** or `Return to Live`.)*

---

## 3. Complete Native `NSMenu` & Right-Click Matrix (Zero Custom Popovers)

Every menu below is native `NSMenu` (`NSTableView.menu` + `NSMenuDelegate` on `RecorderTable`; `NSView.menu(for:)` hit-test wrapper on `TimelineCanvas` and `CheckpointSpine`). **Every item closes the menu immediately on click.**

| Menu Location | Exact Items (in order) | Notes |
|---|---|---|
| **Sidebar: Peer Row (right-click)** | `Open Live` · `Computer Settings…` (`⌘,`) · `—` · `Start` / `Pause` / `Resume` (valid state only) · `Stop…` (enabled when `state.canStop`, incl. `.notObserved`) · `—` · `Save Checkpoint` · `Fork from Latest…` (disabled if 0 checkpoints) · `Copy SSH Command` · `—` · `Drop Computer…` (destructive) | Full lifecycle control from anywhere. |
| **Sidebar: Engine Footer (click)** | *(disabled)* `Connected · Event #N` (or connection error) · *(disabled)* `Recorder: Recording (#M)` · *(disabled)* `N computers` · *(when any computer-less action is unresolved)* `—` + disabled line per action (`"No answer yet: Add secret github"`) · `—` · `Reconnect Now` (`⌘R`) | Preloaded on `commitWhole` + refreshed in `menuNeedsUpdate:`. Appearance stays in macOS `View` menu. |
| **Timeline: Checkpoint (right-click)** | `Open Receipt #N` · `Set as Start` · `Set as End` (disabled unless valid ancestor/descendant) · `—` · `Fork from #N…` · `Restore to #N…` (destructive) | Exact parity with Spine tick context menu. |
| **History: Row (right-click)** | `Open <Computer>` (disabled if dropped) · `Open Receipt #N` (if checkpoint/restore) · `—` · `<revert.title>` (exact action name, only if `entry.revert != nil`) · `Filter to <Computer>` · `Filter to <Category>` | Replaces `RevertButton` popover. |
| **Workspace Header: Status Slot (Live click)** | `Start` / `Pause` / `Resume` (valid state only) · `Stop…` (when `state.canStop`, incl. `.notObserved`) | Disabled while transitional or held. |
| **Workspace Header: Network Mode Pill (click)** | `Open` *(Public internet; no LAN or Mac)* · `Limited` *(Only listed hosts; no LAN)* · `Closed` *(No network access)* · `—` · `Computer Settings…` (`⌘,`) | Single-click mode switch; active mode checked. |
| **Workspace Header: `…` Actions (Live & Receipt)** | *(Live)* `Save Checkpoint` (`⌘S`) · `Save Named Checkpoint…` (`⇧⌘S`) · `Fork from Checkpoint…` (`⇧⌘N`, disabled if 0 checkpoints) · `Copy SSH Command` · `Computer Settings…` (`⌘,`) · `—` · `Verify Record` *(subtitle shows last result if checked)* · `—` · `Drop Computer…` (destructive)<br>*(Receipt)* `Fork #B…` (`⇧⌘N`) · `Restore #B…` (destructive) · `—` · `Verify Record` *(subtitle)* · `Computer Settings…` (`⌘,`) · `—` · `Drop Computer…` (destructive) | Single consistent menu definition; Receipt items name `#span.to` explicitly. |
| **Workspace Header: Receipt `Copy ⌄` chevron** | `Copy Markdown` (`⇧⌘C`) · `Copy JSONL` · `—` · `Export Markdown…` (`⇧⌘E`) · `Export JSONL…` · `Export Receipt Bundle…` | Primary click on `Copy` copies Markdown immediately. |
| **Workspace Spine: Tick (right-click)** | `Open Receipt #N` · `Set as Start` · `Set as End` · `—` · `Fork from #N…` · `Restore to #N…` (destructive) | Exact parity with Timeline right-click. |
| **Workspace Spine: `Span Status` Chip (click)** | *(disabled)* Severity summary (`Integrity failed at line 42` / `2 gaps in this span` / `1 unreadable line` / `Last read 14:03 — <error>` / `Showing newest 10,000 lines`) · `—` · `Jump to Line 42` / `Jump to Next Gap` / `Jump to Unreadable Line` (switches to `Record` + selects; explains cleanly if older than in-memory window) · `Read Full Record` · `Try Again` (if load failed) · `Verify Record` | Consolidates all span anomalies across all 4 lenses. |
| **Diff Lens (Live): `From #A → To #B` Pair** | Native `NSMenu` for `From` (fork base + computer checkpoints) and `To` (latest / checkpoints, incl. sibling branches per `what-a-receipt-is-v2`) | Preserves sibling diff & live auto-advance. |
| **Record / Network / Traffic Row (right-click)** | `Copy Summary` · `Copy Line as Recorded` · *(if `Record`)* `Toggle Inspector` (`⌘I`) · `—` · *(when row is `host_reached`)* **`Allow <host> on <computer> Now`** (disabled when mode is `Open`/`Closed` or host already allowed) · `Filter Record to <host>` · `Computer Settings…` | Names exact target computer on cross-fork rows; zero live marks on recorded rows. |
| **Secrets Page: Secret Row (right-click)** | `Copy Placeholder` · `Delete Secret…` (destructive) | Clean vault context actions. |

---

## 4. `CommandPalette` (`⌘K`) Schema

Single `CommandRegistry` feeds macOS Menu Bar commands, `⌘K` Palette, and Context Menus.

- **Default order (empty query):**
  1. **Current Context** (smart verbs for open screen: Live → `Save checkpoint`, `Save named checkpoint…`, `Fork…`, `Set network mode…`, `Copy SSH command`, `Computer settings`, `Verify record`; Receipt → `Return to Live`, `Copy receipt Markdown`, `Export receipt…`, `Fork #B…`, `Restore #B…`, `Verify record`).
  2. **Waiting Links** (only while `projection.links` is non-empty: `Open in browser: <host> (<computer>)`, `Deny link: <host> (<computer>)`).
  3. **Computers** (all peers in sidebar order; **`Tab`** pivots header to `[dev-box ▸]` listing all verbs for *that* computer without leaving the current screen).
  4. **Navigate** (`Overview` `G O`, `Overview: History` `G H`, `Secrets` `G S`, `Record` `G R`, `Diff` `G D`, `Network` `G N`, `Traffic` `G M`, `Computer Settings` `G C`).
  5. **Global Actions** (`New computer…`, `Add secret…`, `Reconnect now`, `Appearance: System / Dark / Light`).
- **Multi-field actions in `⌘K` (`Attach secret…`, `Open port…`, `Revoke host…`):** Navigate directly to the relevant section in `SecretsPage` / `ComputerSettingsPage` and focus its input field (never cram 3-field forms into a single-line palette).
- **Search-only results (appear on typing or `#`):** Checkpoints across all computers (`#41 auth refactor · dev-box`), Secrets (`github · Copy placeholder`, `Open github`), and every `UserAction.Kind` verb fuzzy-matched across peers.

---

## 5. Cross-Layout Keyboard Grammar (Apple French AZERTY, French-PC AZERTY & US QWERTY)

### Hard Rules (Enforced by `CommandRegistry` Unit Tests)
1. **Menu shortcuts (`⌘` / `⌥` / `⌃`):** Every global shortcut is a macOS main-menu key equivalent (zero raw `.keyboardShortcut(` calls outside `CommandRegistry` / `DesignSystem`). Help-menu search handles discovery.
2. **Letter chords (`G` + letter) & list keys (`J`/`K`, arrows):** Handled by `WindowPresentationCoordinator`'s window-level key dispatcher outside editable text inputs; displayed as keycaps in `⌘K` (never falsely claimed as menu key equivalents).
3. **Allowed key set:**
   - Modifiers + ASCII letters (`A`–`Z`)
   - `⌘` + digits (`0`–`9` — `0` for Fit Zoom, `1` Overview, `2`–`9` Peers 1–8)
   - `⌘,` (Comma is unshifted on Apple French AZERTY, French-PC AZERTY, and US QWERTY; owned via `CommandGroup(replacing: .appSettings)`)
   - Arrows (`← → ↑ ↓`), `Return`, `Esc`, `Space`, `Tab`, `Delete`
4. **Strictly forbidden bindings (CI-enforced):** `[` `]` `/` `?` `\` `.` `;` `` ` ``, bare unshifted digits `0`–`9`, `⇧⌘,` (becomes macOS Help `⌘?` on AZERTY), `⌃⇥` / `⌃⇧⇥` (collides with AppKit `NSTableView` key-view loop), **`⌘-`** (collides with `⌘6` on **French-PC AZERTY**, where unshifted `kVK_ANSI_6` is `-`), and **`⌘+`** (requires 3-key `⇧⌘=` on both QWERTY and Apple French AZERTY; Zoom In/Out use trackpad pinch + toolbar buttons, while `⌘0` fits).
5. **AZERTY hardware verification in `AppKitTracerBridge`:** Extend `safeKeySummary` (only when `firstResponder` is NOT `SecureSecretField` or an editable text input) to log hardware `keyCode` alongside modifier flags and layout-independent command IDs so Phase 2 `--studio` proves live dispatch on polarzero's keyboard.

### Complete Shortcut Table (Zero Collisions)

| Category | Action | Shortcut | Dispatch / Menu Home |
|---|---|---|---|
| **Global** | Command Palette | `⌘K` | Menu: Go → Command Palette… |
| | New Computer *(always New Computer, never overloaded)* | `⌘N` | Menu: File → New Computer… |
| | Fork Computer | `⇧⌘N` | Menu: File → Fork Computer… |
| | Toggle Sidebar | `⌥⌘S` | Menu: View → Toggle Sidebar |
| | Toggle Record Inspector *(enabled on Record)* | `⌘I` | Menu: View → Toggle Inspector |
| | Computer Settings *(disabled outside a computer)* | `⌘,` | Menu: `CommandGroup(replacing: .appSettings)` |
| | Find / Search in active view | `⌘F` | Menu: Edit → Find… |
| | Filter active view (Palette Filter Mode) | `⇧⌘F` *(or bare `F` outside inputs)* | Menu: View → Filter… |
| | Next / Previous Gap *(or next search match in `Record`)* | `⌘G` / `⇧⌘G` | Menu: Edit → Find Next / Previous |
| | Undo active Toast action *(outside editable text inputs)* | `⌘Z` | Menu: Edit → Undo *(dynamic while Toast Undo is live)* |
| | Back / Forward Navigation History | `⌃⌘←` / `⌃⌘→` | Menu: Go → Back / Forward |
| | Reconnect Now *(disabled when live)* | `⌘R` | Menu: Go → Reconnect Now |
| | Zoom Fit (Timeline & Spine) | `⌘0` *(pinch / buttons zoom in & out)* | Menu: View → Zoom to Fit |
| **Destinations** | Overview | `⌘1` or `G O` | Menu: Go → Overview (`⌘1`) |
| | Peer Computers 1–8 (contiguous!) | `⌘2` – `⌘9` | Menu: Go → `<Peer Name>` |
| | Previous / Next Peer Computer | `⌥⌘↑` / `⌥⌘↓` | Menu: Go → Previous / Next Computer |
| | Overview History | `G H` | Menu: Go → History *(chord in `⌘K`)* |
| | Secrets Vault | `G S` | Menu: Go → Secrets *(chord in `⌘K`)* |
| **Workspace & Time** | Switch Lens (`Record / Diff / Network / Traffic`) | `G R` / `G D` / `G N` / `G M` | Menu: View → `<Lens>` *(chords in `⌘K`)* |
| | Computer Settings | `G C` *(or `⌘,`)* | Menu: App Settings (`⌘,`) |
| | Save Checkpoint *(instant; **disabled in Receipt mode**)* | `⌘S` | Menu: Computer → Save Checkpoint |
| | Save Named Checkpoint… *(opens Dialog; **disabled in Receipt**)* | `⇧⌘S` | Menu: Computer → Save Named Checkpoint… |
| | Return to Live *(enabled in Receipt mode)* | `⌘L` | Menu: Computer → Return to Live |
| | Step Previous / Next Checkpoint Receipt *(from Live: `⌥⌘←` opens `#latest`; at `#latest`: `⌥⌘→` no-ops)* | `⌥⌘←` / `⌥⌘→` *(or `←`/`→` on Spine)* | Menu: Computer → Previous / Next Checkpoint |
| | Extend Receipt Span (Spine / Timeline) | `⇧←` / `⇧→` | Window dispatcher |
| | Copy Receipt Markdown *(disabled in Live — never overloaded)* | `⇧⌘C` | Menu: Edit → Copy Receipt Markdown |
| | Export Receipt… *(opens `NSSavePanel` for Markdown)* | `⇧⌘E` | Menu: File → Export Receipt… |
| **Lists & Dialogs** | Move selection in **every** list | `↑` / `↓` *(and `J` / `K` outside inputs)* | Window dispatcher |
| | Open / Toggle selected item | `Return` | Active list / Palette |
| | Confirm non-destructive Dialog | `Return` | `SiloDialog` |
| | Confirm destructive Dialog (`Stop / Restore / Drop / Delete`) | `⌘↩` *(bare `Return` swallowed)* | `SiloDialog` `KeyFocusSink` |
| | Deterministic Unwind | `Esc` | `WindowPresentationCoordinator` |

---

## 6. Complete Coverage Check: All 20 `UserAction.Kind` Cases

Verified against `app/Sources/SiloAppCore/UserAction.swift` (lines 28–34):

| `UserAction.Kind` | Destructive? | Primary Surface | Menu / Context Home | `⌘K` Behavior | Shortcut |
|---|---|---|---|---|---|
| `setUpComputer` | No | `SiloDialog` (`ComputerFormDialog`) | Sidebar `+`, File menu | Opens Form Dialog | `⌘N` |
| `start` | No | Instant (real-state spinner) | Header status menu, Sidebar right-click, MenuBar | Runs immediately | via `⌘K` |
| `stop` | **Yes** | `SiloDialog.confirm` *(+ allowlisted `MenuBarDeck`)* | Header status menu, Sidebar right-click, Settings | Opens Confirm Dialog | via `⌘K` |
| `pause` | No | Instant | Header status menu, Sidebar right-click, MenuBar | Runs immediately | via `⌘K` |
| `resume` | No | Instant | Header status menu, Sidebar right-click, MenuBar | Runs immediately | via `⌘K` |
| `drop` | **Yes** | `SiloDialog.confirm` | Header `…`, Sidebar right-click, Settings | Opens Confirm Dialog | via `⌘K` |
| `setNetworkMode` | No | Native `NSMenu` / Settings Page | Header Network pill, Settings Page | 1-step nested choice | via `⌘K` |
| `allowHost` | No | Settings (`Allowed` & `Seen/Denied`) + row right-click | Record/Network right-click (`Allow <host> on <peer> Now`), Settings | Navigates & focuses Settings host input | via `⌘K` |
| `revokeHost` | No | Settings Page + History Revert | Settings Allowed Hosts row, History right-click | Navigates to Settings Allowed Hosts | via `⌘K` |
| `addSecret` | No | `SiloDialog` (`AddSecretDialog`) | Secrets header `Add secret` | Opens Add Secret Dialog | via `⌘K` |
| `attachSecret` | No | `SecretsPage` & `ComputerSettingsPage` | Secret detail, Computer Settings | Navigates & focuses Attach section | via `⌘K` |
| `detachSecret` | No | `SecretsPage`, `ComputerSettingsPage`, History | Secret detail, Computer Settings, History right-click | Navigates to Attached Secrets | via `⌘K` |
| `deleteSecret` | **Yes** | `SiloDialog.confirm` | Secret detail, Secrets list right-click | Opens Confirm Dialog | via `⌘K` |
| `createCheckpoint` | No | Instant (`⌘S`) / `SaveCheckpointDialog` (`⇧⌘S`) | Spine `Save`, Header `…`, Sidebar right-click | Runs instant or opens Dialog | `⌘S` / `⇧⌘S` |
| `restoreCheckpoint` | **Yes** | `SiloDialog.confirm` | Receipt `…`, Spine/Timeline right-click, History | Opens Confirm Dialog | via `⌘K` |
| `fork` | No | `SiloDialog` (`ComputerFormDialog`) | Header `…`, Spine/Timeline/Sidebar right-click | Opens Form Dialog | `⇧⌘N` |
| `approveLink` | No | Inline `.primary` button (`OverviewAsksStrip` / `MenuBarDeck`) | Asks row, MenuBar row | Runs immediately | via `⌘K` |
| `denyLink` | No | Inline `.secondary` button (`OverviewAsksStrip` / `MenuBarDeck`) | Asks row, MenuBar row | Runs immediately | via `⌘K` |
| `openPort` | No | `ComputerSettingsPage` | Settings Ports section | Navigates & focuses Port input | via `⌘K` |
| `closePort` | No | `ComputerSettingsPage` | Settings Open Ports row | Navigates to Settings Open Ports | via `⌘K` |
