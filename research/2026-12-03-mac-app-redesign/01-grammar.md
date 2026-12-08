# 01 — The Design Grammar

Everything above a single control in Silo's Mac app obeys one small grammar. Any view, menu, state, or transition that cannot be stated in this grammar is deleted or simplified until it can.

---

## 1. The Five Surfaces (Zero Ad-Hoc Popovers)

Every piece of UI belongs to exactly one surface, chosen strictly by lifetime and job. A single `@MainActor @Observable` **`WindowPresentationCoordinator`** owns all overlays, `G`-chord dispatch, `NSSavePanel` blocking, and safe `firstResponder` restoration (replacing `ShellState` + 9 scattered `@State` popover/sheet flags).

| # | Surface | Native Primitive | Strict Rule: What Lives Here | Visual Treatment | Focus & Dismissal |
|---|---|---|---|---|---|
| **S1** | **Stage (`Page` + optional split)** | Opaque SwiftUI / AppKit split | Places you read, browse, scrub, or stay. Strictly two geometries: **(a) Single-pane + sticky trailing Inspector (`⌘I`, `320–480pt`, never auto-opened/closed by selection or `Esc`)** for `Record`, **(b) Master-Detail split (`⌘I` disabled)** for `Diff`, `Traffic`, and `Secrets`, and **(c) Full-width list/canvas** for `Overview`, `Network`, and `Computer Settings`. | Opaque tonal surfaces (`canvas` / `plane`). Zero Liquid Glass. | Default focus holder. Arrows / `J`/`K` navigate rows. |
| **S2** | **Menu (`SiloMenu` / AppKit `NSMenu`)** | **Native `NSMenu`** (via `NSTableView.menu` and `NSView.menu(for:)` for Canvas/Table hit-testing; never `.popover`) | Transient single-verb execution or single enum pick: Lifecycle status menu, Network mode, `…` Computer actions, Receipt `Copy ⌄` export formats, `Diff` Live `From → To` pickers, `Span Status` actions, Sidebar Engine status details, and right-click context menus on every sidebar peer, timeline checkpoint, spine tick, host row, record row, history row, and secret row. | System macOS menu (native vibrancy, type-ahead, hover intent, arrow keys, submenus). | **Always closes immediately on click.** Never spins open inside a menu. Restores prior live `firstResponder`. |
| **S3** | **Command Palette (`⌘K` & Filter Mode)** | Single centered floating panel (`580pt`, top-16% anchor, AppKit `NSTextFieldDelegate` so `Tab` pivots cleanly) | Two focused modes: **(a) Command Engine (`⌘K`)** — switch peer/view/lens, jump to checkpoint, execute any `UserAction`, `Tab` on a peer row to target *that* peer without leaving the current screen, 1-step nested choice (`Set network mode…`); **(b) Multi-Select Filter Mode (`⇧⌘F` / Filter icon)** — searchable multi-toggle list for Overview History (`Categories × Computers`, honoring `mac-app-design-v2`) and Record (`What × Trust`) where clicking/`Return` toggles **without closing** and `Esc` closes. | Subtle Liquid Glass on macOS 26 (opaque `elevated` + shadow under Reduce Transparency / Increase Contrast / macOS 15). | Captures focus to field; saves weak unwrapped prior `firstResponder` (`(r as? NSTextView)?.delegate as? NSView ?? r`) and restores it only if `responderStatus.isLive`, else Stage. |
| **S4** | **Dialog (`SiloDialog`)** | One centered **opaque** modal shell (`420pt` Form / `360pt` Confirm) | **Strictly two jobs:** (a) Create an object (`New Computer`, `Fork Computer`, `Save Named Checkpoint`, `Add Secret` with `SecureSecretField`), or (b) Confirm a destructive action (`Stop`, `Restore #N`, `Drop`, `Delete secret`, destructive `History Revert`). **Rules:** max 4 fields, no scrolling, no nesting, 1 primary button. | **Always opaque** `elevated` surface, 1px `lineStrong` rim, calm shadow (never glass). Light scrim (`black 0.32` dark / `0.14` light). Scrim click closes *only* when form is clean and not busy. | `Confirm` mounts an AppKit `KeyFocusSink` responder so keys never leak to background `RecorderTableView`. `Esc` / `Cancel` (reads `Close` while busy) always closes dialog UI cleanly and detaches late post-`done` navigation (never cancels in-flight engine call). Bare `Return` submits non-destructive Forms and is **swallowed** on destructive Confirms (requires click or `⌘↩`). |
| **S5** | **Toast (`ToastOverlay`)** | Bottom-trailing stack (`ToastQueue.capacity == 5` preserved in core; renders `items.suffix(3)` max 3 visible, `320pt`) | Non-blocking news when no object on screen already shows it (`Record intact · 1,420 lines`, `Copied Markdown`, `Copied SSH command`), history-pinned `Undo` (`⌘Z`, only when an action newly mutated state), copyable secret placeholder, or background errors **not** already displayed inline in an open Dialog or Ask row. | **Always opaque** `elevated` surface + 1px `lineStrong` rim + shadow (legible errors, consistent with Dialog). Auto-dismisses info/success after 4s (pauses on hover); sticky for errors, Undo, and placeholders (sticky cards never displaced by transient info toasts). | Never steals focus. |

**Deleted completely (count → 0 outside `DesignSystem/`):**
- All **12** ad-hoc SwiftUI `.popover` views.
- All **3** blocking `.sheet`s (`ComputerSettingsSheet`, `ForkSheet`, `ConfirmComputerActionSheet`).
- `PeerSwitcherLayer`, `TimelineCheckpointCard`, `TimelineCompareBar`, `TopBarIsland`, `OverviewPopoverSurface`, `WorkspaceSheetSurface`.

---

## 2. Structural Dimensions & Spatial Rhythm

### Chrome Heights & Row Grid
- **Window minimum size:** `960 × 620` (default `1280 × 780`).
- **Left Sidebar (`⌥⌘S`):** `204pt` default width (`184–248pt` user-resizable; collapses cleanly to `0pt`). Traffic lights sit centered inside the sidebar's `40pt` top strip; when collapsed, the traffic-light inset and sidebar toggle move cleanly into the Context Header's leading edge.
- **Context Header:** `40pt` exact across every screen.
- **Checkpoint Spine Band:** `36pt` exact, full stage width, constant in both Live and Receipt modes (never resizes on drag or mode switch). Hidden on Overview, Secrets, and Computer Settings.
- **Workspace Base Chrome:** `40 + 36 = 76pt` base (down from `140–172pt` base). Conditional strips (`ActiveFilterStrip 28pt` only while filters/search are active; `OverviewAsksStrip` only while blocking asks wait) add height strictly on demand.
- **Row Heights (every epistemic row is an exact multiple of `EpistemicRailGeometry.dotPitch = 6pt`):**
  - `24pt` (`4 × 6pt`) — dense flight-recorder rows (`Record`).
  - `30pt` (`5 × 6pt`) — structured rows (`History`, `Diff` files, `Network` hosts, `Traffic` calls).
  - `28pt` — non-epistemic navigation rows (Sidebar peers, Secrets list, Command Palette items).

### Responsive Breakpoints (`960 × 620` Guarantee)
At `960pt` window width with `204pt` sidebar open, the Stage is **`755pt`** wide:
1. **Header fits `755pt` without overflow:** Left-align `SiloTextTabStrip` immediately after `Name + Mode Slot` (never centered). `Filter` and `Search` are compact `24pt` icon triggers; `⌘F` opens the search field inside the `28pt` `ActiveFilterStrip` below the Spine. Settings icon is dropped from the header (available via `⌘,`, Network pill menu, and `…`). Receipt `Fork #B` / `Restore #B…` live in `…` (plus Spine right-click, `⇧⌘N`, `⌘K`), keeping the Receipt trailing cluster strictly `[Filter] [Search] [Copy ⌄] [Return to Live] […]` (~`275pt`).
2. **Header overflow order below `755pt`:** Computer name middle-truncates down to `84pt` → `Return to Live` shortens to `Live` → `NetworkMode` pill drops title to glyph-only.
3. **Inspector + Sidebar coexistence:** Opening `RecordInspector` (`300pt` min, `320–480pt` resizable) below `1120pt` window width auto-collapses the Sidebar so `RecorderTable` always keeps ≥`600pt`. Below `540pt` table width, `RecorderCellView` hides line number and milliseconds so the event summary never starves.

### Spacing Scale (replaces 13 literal spacings & 21 literal paddings)
```swift
enum Space {
    static let none: CGFloat = 0  // zero-gap structural joins
    static let xxs:  CGFloat = 2  // tight icon-badge offset
    static let xs:   CGFloat = 4  // micro gaps inside compact controls
    static let sm:   CGFloat = 8  // sibling controls, icon-to-text
    static let md:   CGFloat = 12 // compact padding, row internal gutters
    static let lg:   CGFloat = 16 // standard horizontal gutter, dialog section spacing
    static let xl:   CGFloat = 20 // dialog/page padding
    static let xxl:  CGFloat = 28 // major page section separation (Settings, Secrets)
}
```

### Corner Radii (4 continuous steps — explicit update to `guides/interface.md`'s "one radius")
- `badge = 4pt` (keycaps, micro-tags, epistemic tags)
- `control = 6pt` (buttons, fields, rows, tabs, chips)
- `card = 10pt` (inset groups in Settings / Secrets / Inspector blocks)
- `modal = 12pt` (Palette, Dialog, Toast)

---

## 3. Typography & Icon Scale

Replaces 47 raw `.font(.system(...))` calls outside `DesignSystem/` and removes the "mono 1pt smaller" rule so content outranks labels.

| Role | Font & Size | Weight | Color Default | Where Used |
|---|---|---|---|---|
| `pageTitle` | SF Pro `15pt` | `.semibold` | `ink` | Dialog titles, Settings/Secrets page titles, zero-state heading |
| `headerTitle` | SF Pro `13pt` | `.semibold` | `ink` | Context header object name (`dev-box`, `Overview`, `Secrets`) |
| `body` | SF Pro `13pt` | `.regular` / `.medium` | `ink` / `ink2` | Primary prose, sidebar peer names, menu items, buttons |
| `mono` | SF Mono **`13pt`** (tabular) | `.regular` / `.medium` | `ink` | Flight Recorder summaries, diff paths, hostnames, Traffic calls, SSH commands |
| `meta` | SF Pro `12pt` | `.regular` / `.medium` | `ink2` | Secondary labels, lens tabs, filter chips, Settings descriptions |
| `monoMeta` | SF Mono **`12pt`** (tabular) | `.medium` | `ink2` | Timestamps, checkpoint `#41`, `#12 → #15`, byte counts, line numbers |
| `section` | SF Pro `11pt` (sentence case, `+0.2` tracking) | `.semibold` | `ink3` | Sidebar section headers (`Computers`), Palette groups, Settings sections (no shouting ALL-CAPS) |

**Icon Scale (3 sizes only, replacing 8 sizes across 4 weights):**
- `IconSize.xs = 10pt` (`.semibold`) — inline chevrons, close-chip `×`, branch micro-glyph.
- `IconSize.sm = 12pt` (`.medium`) — toolbar icon buttons, sidebar glyphs, row leading icons, menu symbols.
- `IconSize.md = 14pt` (`.medium`) — palette search glyph, toast status mark, empty-state mark.

---

## 4. Palette, Elevation & Pure Color Semantics

### Tonal Surfaces (verified contrast across both modes)
- **Dark:**
  - `canvas = #0B0D11` (reading stage)
  - `plane = #111419` (sidebar, Live header, Live spine)
  - `receiptChrome = #181D27` (Receipt header + Spine — distinct cool-slate step from `plane`; text over hover uses `ink2` for ≥4.5:1)
  - `elevated = #1C2029` (Dialogs, Toasts, opaque Palette fallback)
  - `surfaceSubtle = #161A22` (recessed tracks, chips)
- **Light (real tonal separation instead of `canvas == elevated == #FFFFFF`):**
  - `canvas = #FFFFFF` (reading stage)
  - `plane = #F3F4F6` (sidebar, Live header, Live spine)
  - `receiptChrome = #E6EBF3` (Receipt header + Spine — distinct cool step; text over hover uses `ink2` for ≥4.5:1)
  - `elevated = #FFFFFF` with 1px `lineStrong` rim + `0 4px 16px black/10%` shadow (Dialogs, Toasts)
  - `surfaceSubtle = #EAECEF` (recessed tracks, chips)

### Pure Semantic Color Contract (New Checkable Property)
- **Amber — Waiting asks and record gaps ONLY:**
  - **Property:** *"Amber never marks a mode, pill, chrome, spine, or selection. A gap stays amber in any mode."*
  - Strictly allowlisted in CI to: `OverviewAsksStrip` 2pt left rail & count header, Sidebar `WaitingDot` & `Overview` waiting count badge, `MenuBarDeck` waiting rail, `EpistemicRail(.gap)`, and `Span Status` gap chip.
  - Even on `OverviewAsksStrip` / `MenuBarDeck`, the `Open in browser` button uses `.primary` (not amber—so amber never tints a granting button; the 2pt left rail carries the ask attention).
- **Indigo — Extension opinions ONLY:** Opinion diamond rail, extension lens accent (`Audit`), `Opinion` tag. Never in syntax highlighting or core chrome.
- **Emerald — Active / healthy / added:** Running status dot, Live `Now` spine head, diff additions, intact verification mark.
- **Crimson — Alert / failed / destructive / removed:** Refused/failed facts, broken record hash, destructive buttons, diff removals, disconnected slash ring.
- **Neutral Ink — Mode & selection (including Receipt mode):**
  - Receipt mode is unmistakable even in grayscale through **three simultaneous cues**:
    1. Header mode slot flips from the computer's live state (`● Running`, `○ Stopped`, etc.) to an **inverted high-contrast mono pill** (`#12 → #15` or `#15`, `ink` fill / `canvas` text — used *nowhere else* in the app). Meanwhile the sidebar row keeps the computer's true live status mark.
    2. Header + Spine chrome shift from `plane` to `receiptChrome` (`content` stays `canvas` at full contrast).
    3. Spine locks solid ink caliper brackets around the span (left caliper at origin for `ReceiptSpan(endingAt: N)`), dims out-of-span ticks to 35%, turns the `Now` head hollow with a dotted trailing line, and swaps header trailing verbs to Receipt verbs (`Copy ⌄`, `Return to Live`, `…`).

### Epistemic Visual Separation (`never-shown-as-a-fact`)
- `EpistemicRailGeometry` (solid / dotted / indigo diamond / broken amber gap / hollow double-line) and italic text for reports remain unchanged.
- Row tags drop shouting ALL-CAPS to crisp title-case (`Unverified`, `Opinion`, `Gap`, `Unreadable`, contrast ≥4.5:1), keeping full VoiceOver prefixes (`"Unverified report: …"`, `"Gap in the record: …"`, `"A line this app cannot read: …"`). `EpistemicTests.swift` updates in Phase 4 alongside the tag change.

---

## 5. Canonical DesignSystem Primitives (17 Primitives)

1. `Hairline` — exact 1px physical divider.
2. `SiloButton` — 4 roles (`primary`, `secondary`, `ghost`, `destructive`), 2 sizes (`regular 28pt`, `compact 24pt`), busy spinner preserving width, subtle press detent.
3. `SiloIconButton` — square ghost trigger (`28pt` / `24pt`) with tooltip (≤6 words) & accessible name.
4. `SiloSegmentedControl` — sliding thumb (`Timeline | History`, `NetworkMode` in Dialog/Settings) with `Motion.move`.
5. `SiloTextTabStrip` — quiet horizontal text tabs (`Record · Diff · Network · Traffic` + hairline + extension lenses) with animated 2pt bottom ink indicator (`matchedGeometryEffect`).
6. `SiloTextField` — shared `FieldShell` (`28pt` / `24pt`), consistent focus ring, clear button.
7. `SecureSecretField` — AppKit `NSSecureTextField` inside `FieldShell`, zero Swift `String` exposure, `AppTracer` secret redaction.
8. `SiloListRow` — one universal selectable/hoverable SwiftUI row (shared metrics/tokens with AppKit `RecorderTable`).
9. `SiloMenu` — thin wrapper over native `NSMenu` (button menu + AppKit `.contextMenu` / `NSTableView.menu` / `NSView.menu(for:)`).
10. `SiloDialog` — opaque centered modal shell (Form + Confirm, with `KeyFocusSink`).
11. `SiloSplitPane` — resizable split container (`300pt` min, 1px hairline + 8pt hit target, persisted width per view).
12. `SiloBadge` / `SiloKeycap` / `SiloFilterChip` — restrained inline tags (`#12 → #15` inverted scope pill, filter chip with `×`, `Span Status` chip, subtle keycap).
13. `BusySpinner` & `EngineBusyMark` — thin rotating arc (stills under Reduce Motion; switches to static ellipsis while disconnected).
14. `StatusMarks` — `ComputerStatusMark` (all 11 states), `ConnectionMark`, `NetworkModeGlyph`, `WaitingDot` (amber).
15. `EpistemicRail` & `EpistemicRow` — shared SwiftUI + CoreGraphics rail & row framing.
16. `StatePlaceholder` — in-place muted skeleton rows for first-load (per `guides/interface.md`, never a centered spinner over blank canvas) + structured empty/error/offline views with 1 recovery button.
17. `CodeSyntax` — syntax highlighter for Inspector JSON and future diff hunks (indigo strictly excluded).

---

## 6. Motion & Transition Choreography

All motion is **critically damped (zero bounce)**, **100% interruptible**, respects **`accessibilityReduceMotion`**, and obeys **`app-shows-only-real-states`** (no optimistic fake state).

| Token | Curve / Timing | Applied To | Reduce Motion |
|---|---|---|---|
| `Motion.hover` | `.easeOut(duration: 0.10)` | Row/button hover fill, focus ring opacity | Instant (`nil`) |
| `Motion.tactile` | `.snappy(duration: 0.14, extraBounce: 0)` | Button press detent (`0.985` scale on buttons only, never rows), copy → checkmark morph, chip add/remove | Instant (`nil`) |
| `Motion.move` | `.spring(response: 0.28, dampingFraction: 0.94)` | Sidebar collapse (`⌥⌘S`), Inspector toggle (`⌘I`), `SiloTextTabStrip` underline glide, Spine caliper snap (+ `NSHapticFeedbackManager.alignment` trackpad detent), Timeline lane → Workspace Spine spatial handoff, Spine hide/show on Settings | `0.10s` cross-fade |
| `Motion.modal` | In: `.spring(response: 0.20, dampingFraction: 0.96)` (`scale 0.98→1`, `y -4→0`, `opacity 0→1`)<br>Out: `.easeOut(duration: 0.10)` (`scale 1→0.99`, `opacity 1→0`) | `CommandPalette`, `SiloDialog` | `0.10s` cross-fade |
| `Motion.stage` | `.easeOut(duration: 0.12)` cross-dissolve | Page switches, Lens switches, Timeline ↔ History (header stays still; never page-slide) | Instant (`nil`) |
| `Motion.scrub` | **Immediate (`0ms`, `nil`)** | Direct 1:1 spine sweep/trim/slide, split drag, sidebar peer reorder | Immediate |

**Facts do not dance:** Streaming rows insert cleanly without animation or scroll jump.

---

## 7. CI Taste Ratchet (`DesignGrammarTests.swift` in `tools/ci/check.sh`)

To keep `tools/ci/check.sh` green during incremental replacement, `DesignGrammarTests` holds a **per-rule ceiling map** (fails on any increase; ratchets down to **`0`** as each MVP file is replaced; strict **`0`** enforced on all new `SiloAppUI/V3/` / `Studio/` files from day one). Comment and string stripping follows `app/Tests/SiloAppTests/TerminologyTests.swift`.

| Rule (Outside `SiloAppUI/DesignSystem/`) | Baseline Ceiling | Target | Mechanism |
|---|---|---|---|
| Raw `.popover(` | `12` | **`0`** | Source scan |
| Raw `.sheet(` | `3` | **`0`** | Source scan |
| Direct `.glassEffect` / custom glass modifiers | `12` | **`0`** | Source scan |
| Custom `ButtonStyle` structs | `8` | **`0`** | Source scan |
| Raw `.font(.system(` | `47` | **`0`** | Source scan |
| Raw `.animation(` / `withAnimation(` | `3` | **`0`** | Source scan |
| Raw `.keyboardShortcut(` outside `CommandRegistry` / `DesignSystem` | `20` | **`0`** | Source scan |
| Literal spacing / padding / cornerRadius outside `Space.*` / `Metrics.Radius.*` (allowing `0`) | Tracked | **`0`** | Comment-stripped source scan |
| `Palette.amber*` / `.amber` outside allowlist (`OverviewAsksStrip`, `SidebarWaitingDot`, `MenuBarDeck`, `SpanStatus` gap chip, `EpistemicRail`) | Enforced | **Allowlist only** | Source scan |
| Contrast check for every `(surface, ink)` pair incl. `receiptChrome` & `surfaceSubtle` | Enforced | **≥4.5:1 text / ≥3.5:1 rails & calipers** | Unit test |
| Destructive `UserAction.Kind` dispatch | Enforced | **Compile-time `ConfirmedDestructiveAction` token** via `ActionDispatcher` (constructible only in `SiloDialog.confirm` & allowlisted `MenuBarDeck`); lint bans direct `store.submit(` outside `ActionDispatcher` | Swift type system + source scan |
| `CommandRegistry` completeness & AZERTY safety | Enforced | **20/20 `UserAction.Kind` covered, 0 global/chord collisions, 0 AZERTY-unsafe bindings across Apple French & French-PC** | Unit test |
| `AppKitTracerBridge` invariants (existing `staleOverlayHit`, `orphanedFirstResponder`, `topBarClickIntercepted` extended to `40pt` sidebar+header drag strip, `panelLifecycleMismatch`, `keyWindowLost`, `secretRedactionViolation` + new `overlayConflict`) | Existing + 1 new | **`0` failures across all 13 LCU chains** | Runtime tracer |
