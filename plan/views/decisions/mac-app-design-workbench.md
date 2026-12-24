# Shared design definitions and HTML workbench beside native Swift

## The choice

An agent's part, 7 December 2026. You want to adjust the light-mode amber contrast, tweak the
aperture gate opening from 28° to 32°, or iterate on a new workspace interaction across 1440px,
1280px and 960px in both dark and light themes before committing to native SwiftUI and AppKit code.

The options:

- Single-source `design/` definitions + generated HTML workbench and Swift constants checked by CI
  (recommended). `design/tokens.json`, `design/geometry.json`, `design/copy.json` and
  `design/fixtures/` hold every shared value once. `tools/design/sync.mjs` generates
  `design/workbench/generated/{tokens.css,geometry.js,copy.js}` and
  `app/Sources/RavineAppUI/DesignSystem/GeneratedDesign.swift`, and `tools/ci/check.sh` runs
  `--check` so neither side can drift. Only thin view rendering exists in both HTML and Swift;
  visual exploration happens rapidly in the HTML workbench and ports to native Swift for production
  memory footprint and ProMotion responsiveness.
- Keep throwing away one-off HTML prototypes under `research/` and hand-copying hex values, sizes,
  angles and strings into Swift. Values drift immediately, and future iterations have to rebuild
  prototypes from scratch.
- Replace the native Swift UI (`mac-app-language`) with an embedded WebView or Electron shell. It
  avoids porting thin views, at the cost of higher RAM and multi-process overhead beside live
  microVMs and throwing away the existing native Swift stack.

Recommended: single-source `design/` definitions with generated HTML workbench and Swift constants.
It preserves native Swift performance and low memory overhead alongside VMs while keeping HTML
prototyping fast and structurally deduplicated.

## polarzero's words, 7 December 2026

polarzero confirmed keeping the native Swift Mac app for performance and UX while maintaining an
HTML workbench in sync for prototyping, and asked to deduplicate as much as possible into shared
files with a clear process that prevents drift structurally.

## polarzero's words, 24 December 2026

polarzero dropped the HTML workbench and sync pipeline (`design/` and `tools/design/sync.mjs`) so
UI tokens, geometry, copy and views live directly in native Swift without maintaining a parallel
HTML target.
