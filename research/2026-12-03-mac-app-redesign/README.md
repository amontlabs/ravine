# Mac App UI/UX Redesign Blueprint (3 December 2026)

Complete Phase 1 architecture, design grammar, view-by-state matrix, navigation and cross-layout AZERTY+QWERTY keyboard system, 13 end-to-end interaction chains, copy audit, and core/test migration ledger for elevating `Silo.app` to Linear-grade craft while preserving its TLA+-verified `SiloAppCore` foundation and strict epistemic invariants.

> **Blueprint and evidence, not product.** Nothing here edits `app/`, `plan/`, or `guides/`. Production replacement waits on polarzero's live review of Phase 2 (`SiloStudio.app`) and a taken `mac-app-design-v3` decision.

## Files in This Package

| File | Contents |
|---|---|
| [`01-grammar.md`](01-grammar.md) | The 5 surfaces (`Stage`, native `NSMenu`, `CommandPalette`, opaque `SiloDialog`, opaque `ToastOverlay`), `76pt` base workspace chrome (`40pt` header + `36pt` Spine), `960×620` breakpoints, `Space` / `Radius` / `Typography` / `IconSize` scales, fixed light/dark `Palette` + pure Amber contract, 17 primitives, `Motion`, and CI Taste Ratchet |
| [`02-views-and-states.md`](02-views-and-states.md) | Deletion ledger (130 non-`DesignSystem` views, 12 popovers, 3 sheets, 8 `ButtonStyle`s → 17 canonical views + 17 primitives), full layout & behavior spec for every view (incl. `WaitingForEnginePage`, `MenuBarDeck`, all 11 `ComputerState`s, `PresentedUnreadableLine`, Live `Diff`), and View × State coverage table |
| [`03-navigation-and-keys.md`](03-navigation-and-keys.md) | Navigation graph + exact transitions, `G`-chord state machine, single deterministic 9-step `Esc` unwind chain, 13 native `NSMenu` / AppKit context-menu definitions, `⌘K` schema, AZERTY (Apple French & French-PC) + QWERTY keyboard grammar, and 20/20 `UserAction.Kind` coverage |
| [`04-interaction-chains.md`](04-interaction-chains.md) | All 13 end-to-end interaction chains (incl. Receipt Export `NSSavePanel`, async `Copy SSH`, disconnect-while-busy, stale-history guards), serving as behavioral scripts for Phase 2/4 LCU verification |
| [`05-copy-audit.md`](05-copy-audit.md) | Complete epistemically faithful Copy Audit across `Epistemic`, `Feedback`, `SiloError`, `UserAction`, `OverviewFlags`, `MenuBarDeck`, views, and all 19 `HistoryEntry.shortTitle` cases — verified 0 `TerminologyTests` violations |
| [`pixel-audit/`](pixel-audit/) | Output folder for LCU screenshots (see verification status below) |

## Confirmed Owner Leans Baked In (3 December 2026)

1. **Collapsible left sidebar rail (`204pt`, `⌥⌘S`)** instead of horizontal top-bar peer tabs.
2. **Amber reserved exclusively for waiting asks and record gaps** — never marks Receipt mode, pills, chrome, spine, or selection (while gap rails & gap chips remain amber in any mode).
3. **Cross-layout Apple French AZERTY, French-PC AZERTY, and US QWERTY keyboard grammar** — zero `[ ] / ? \ . ; `` ` ``, bare `0–9`, `⌃⇥`, `⇧⌘,`, `⌘+`, or `⌘-` (avoiding French-PC `⌘6` collision).

## Code-Extracted Baseline (CI Taste Ratchet Ceilings)

Measured across `app/Sources/SiloAppUI/` (excluding `DesignSystem/`):

| Metric | Current MVP | Redesign Target |
|---|---|---|
| `View` structs (`SiloAppUI` outside `DesignSystem/` / total) | `130` (`157` total) | 17 views + 17 `DesignSystem/` primitives |
| Raw `.popover(` outside `DesignSystem/` | `12` | **`0`** |
| Raw `.sheet(` outside `DesignSystem/` | `3` | **`0`** |
| Direct `.glassEffect` / custom glass modifiers outside `DesignSystem/` | `12` | **`0`** |
| Custom `ButtonStyle` structs outside `DesignSystem/` | `8` | **`0`** |
| Raw `.font(.system(` outside `DesignSystem/` | `47` (`52` total) | **`0`** |
| Raw `.animation(` / `withAnimation(` outside `DesignSystem/` | `3` | **`0`** |
| `.contextMenu` / AppKit right-click menus | `0` | **Every primary object (13 menu surfaces)** |
| Distinct literal spacings / paddings / icon sizes | `13 / 21 / 8` | **`8 Space tokens / 3 IconSize tokens`** |
| Workspace base chrome height | `140–172pt` (+ 180pt panel) | **`76pt` base** (`40pt` header + `36pt` Spine) |

## Plan & Guide Entries Proposed to Change (After Phase 2 Review)

- **Replace `mac-app-design-v2` → `mac-app-design-v3`:**
  - Collapsible left sidebar rail replacing top-bar peer tabs and glass islands.
  - Constant `76pt` base header + full-width zoomable Checkpoint Spine band, non-Amber Receipt framing, `Span Status` chip on Spine, and `"What Silo saw"` in Record Inspector's Receipt no-selection state.
  - `Secrets` Vault (no longer `⌘5` floating glass modal) and `Computer Settings` (no longer `.sheet`; hides Spine to distinguish live config) as full Pages.
  - 5-surface grammar with native `NSMenu` + right-click everywhere, `Verify record` dismiss-and-report, and History + Record searchable multi-select filters hosted in `CommandPalette` Filter Mode (preserving polarzero's 1 Dec searchable multi-select tags without `.popover`).
  - Liquid Glass restricted to macOS-native chrome (`NSMenu`, `MenuBarExtra`) and `CommandPalette`; opaque elevated surfaces for `SiloDialog`, `ToastOverlay`, Settings, Secrets, and all reading panes.
- **Add checkable property (`plan/views/properties.json`):** *"Amber never marks a mode, pill, chrome, spine, or selection; a gap stays amber in any mode."*
- **Amend `guides/interface.md`:** scope `"No native dropdown"`, `"one radius"`, and `"one border"` to web (permit native `NSMenu`, 4 continuous radii, and tonal surface elevation on macOS); allow interactive native prototypes (`SiloStudio.app`) instead of static pictures alone for Mac app UI reviews.

## Phase 2 Isolation & Core/Test Migration Ledger

### `SiloStudio.app` (Phase 2 Interactive Native Review — Zero Live-Data Risk)
To review real SwiftUI/AppKit springs, `NSMenu`, spine scrubbing, AZERTY chords, and `SILO_TRACE` without touching polarzero's live `Silo.app` (`com.silo.app`) or `~/Library/Application Support/Silo`:
- Built as a separate debug bundle **`app/.build/SiloStudio.app`** (`CFBundleIdentifier = com.silo.app.studio`), isolated `UserDefaults(suiteName: "com.silo.app.studio")`, suppressed `MenuBarExtra`, backed by an in-process **`StudioFixtureClient: SiloClientProtocol`** (never calls `LiveSiloClient.open()`).
- Runs the **exact real V3 `SiloAppUI` views** on deterministic fixtures covering all 12 states, switchable via a top-level macOS `Studio` menu + `--studio-preset <name>` launch flag (zero debug UI inside the window).
- Runs `TerminologyTests` over its fixture strings from day one so banned words never enter the source.
- *One-time LCU step before automated GUI sweeps:* polarzero approves `app/.build/SiloStudio.app` once via `lcu apps allow app/.build/SiloStudio.app`.

### `SiloAppCore` Additions & Existing Tests Impacted in Phase 4
Small, clean additions to `SiloAppCore` (keeping its TLA+-verified state machine intact):
1. `SiloStore.selectComputer(_ id:)` — selects a peer while **preserving** its parked `scopeByComputer[id]` (existing `openComputer(_ id:)` stays for explicit Live opens).
2. `ActiveView` adds `.computerSettings(UInt64)` and `.secrets` (+ bounded navigation stack pruned on drop/rebuild).
3. `HistoryEntry.shortTitle` — concise table-column title across all 19 cases while keeping self-contained `HistoryEntry.title` for VoiceOver and `HistoryTests.swift`.
4. `ToastItem` optional history-pinned `Undo` action + `WindowPresentationCoordinator` duplicate-error-toast suppression when owning Dialog/Ask row is mounted (`ToastQueue.capacity == 5` unchanged).
5. `AppKitTracerBridge.safeKeySummary` — logs hardware `keyCode` + layout-independent command IDs (strictly outside `SecureSecretField` / editable text inputs) so AZERTY dispatch is traced.

Existing test suites to update explicitly alongside Phase 4 replacement:
- `EpistemicTests.swift`, `AuditReproducerTests.swift`, `MockEngineTests.swift` (title-case epistemic tags `Unverified` / `Opinion` / `Gap` / `Unreadable`; all `never-shown-as-a-fact` invariants unchanged).
- `WorkspaceReviewTests.swift` (`"Integrity failed at line 7"`, neutral ink caliper contrast ≥3.5:1 on `receiptChrome` replacing Amber spine contrast check).
- `UIStructuralTests.swift` (`SettingsFreshness` live silence, `JumpToPalette.nothingMatches` updated wording).
- `AccessibilityIdentifierTests.swift`, `UIStateMachineTests.swift`, `AppKitTracerBridgeTests.swift` (updated v3 `SiloAccessibilityID` contract and `WindowPresentationCoordinator` + `40pt` sidebar/header drag-strip checks).

## What Was Verified vs. What Was Not

- **Verified:** All SwiftUI/AppKit views, overlays, styles, shortcuts, Escape handlers, animations, `UserAction.Kind` (20/20), `ComputerState` (11/11), `SiloErrorCode` (45/45), `HistoryBuilder` (19/19), `EpistemicVisualSpec`, and existing test suite dependencies across `app/Sources/` and `app/Tests/`. All proposed copy in `05-copy-audit.md` verified with **0** `TerminologyTests` banned-word violations. All 6 blueprint documents cross-reviewed independently by Fable xhigh and Neon xhigh with every P0/P1/P2 finding resolved.
- **Not yet verified live:**
  1. **LCU Pixel Audit (`pixel-audit/`):** An isolated `silo-e2e-engine` + `Silo.app` run connected cleanly (`failedChecks: 0`), but LCU resolved `com.silo.app` to polarzero's already-running live `Silo.app` window (`main`, `other`), which was left untouched.
  2. **Live AZERTY hardware key delivery & visual proportions at `960×620` / `1280×780`:** To be verified interactively in Phase 2 (`SiloStudio.app`) with `AppKitTracerBridge` and LCU.
