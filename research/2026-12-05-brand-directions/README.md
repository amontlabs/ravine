# Brand directions and naming craft study (5 December 2026)

This folder records how the brand identity exploration evolved across five rounds with polarzero,
from early abstract marks to five complete visual systems in
[`skerna-brand-worlds.html`](skerna-brand-worlds.html). Open that file directly in a browser; it
needs no server.

Nothing here is built into Silo, and nothing changes in `plan/`. Unregistered `.com` domain
candidates from the active naming search are intentionally kept out of this public repository so
they are not exposed before registration.

## How the design hill-climbed

Each round exposed a concrete failure mode and tightened the rules for the next round.

1. **Irregular multi-vertex marks failed the napkin test.** Early concept marks used custom
   freehand polygons that looked directionally right at 128 px but could not be sketched cleanly
   from memory and lost clarity at 16–18 px in the macOS menu bar.
   - **Rule adopted:** build every mark from 2 to 3 Euclidean primitives (rectangles, circles,
     arcs, right or isosceles triangles) on a `64×64` viewBox, using solid `fill="currentColor"`,
     zero strokes, and at least `8u` of negative space between shapes so channels never close up
     at 16–18 px.
2. **Visual inspection caught accidental read-alikes that math alone missed.** Checking rendered
   PNGs in dark and light mode caught three unintended silhouettes immediately: a semicircle over
   a bar read as a cloche/hat, a circle over a wide capsule read as a user-profile avatar, and a
   U-arc cradling a centered dot read as a smiley face.
   - **Rule adopted:** inspect every candidate rendered at Dock tile size (52–64 px) and menu-bar
     monochrome (16–18 px) on both light and dark surfaces before presenting it.
3. **Uniform dark-slate cards flattened brand contrast.** Showing several names inside the same
   dark neutral card with geometric sans (`Inter` / `Space Grotesk` / `Plus Jakarta Sans`) and a
   muted blue or teal accent made every direction feel like the same developer template.
   - **Rule adopted:** treat each direction as a complete world with its own surface temperature,
     ink, single bold accent, display typeface, monospace pairing, and mark geometry, tested
     together in a website hero, Dock tile, menu bar, and CLI prompt.
4. **Naming feedback separated singular tactile words from compound descriptions.** Glued
   two-word technical compounds (`coldpane`, `outkern`, `glasshull`, `kernbay`) read as utility
   scripts rather than flagship software. The names polarzero consistently responded to
   (`skerry`, `skera`, `skerne`, `tolve`, `kalva`, `skerna`) share one pattern: a singular 5–6
   letter word, 1–2 syllables, sharp tactile consonants, and the feel of a real material, rock,
   cut, or instrument. Pronunciation must also resolve unambiguously on first sight in both
   English and French (for example, `skerna` splits English readers between `SKER-nuh` and
   `SKUR-nuh`).

## The five brand worlds

All five systems are shown with the working word `skerna` in
[`skerna-brand-worlds.html`](skerna-brand-worlds.html). Every typography, palette, and layout
system transfers directly to whichever final name is chosen.

| Direction | Surface and accent | Display and code type | Marks (`64×64`, solid) | Character |
|---|---|---|---|---|
| **01. Hydrographic Press** | Chart paper `#F4F0E6`, ink `#171614`, buoy vermilion `#D94426`, sounding blue `#1E4E79` | `Newsreader 600` + `JetBrains Mono` | **Sheared Disc** (two offset half-discs, `8u` cut) and **Chart Beacon** (diamond over datum bar) | Editorial cartography; reads like a printed nautical instrument manual instead of a dark SaaS page. |
| **02. Acid Mineral** | Volcanic basalt `#121311`, acid lichen `#C6F135`, raw chalk `#F0EFE9`, shale `#7C8278` | `Syne 700` + `IBM Plex Mono` | **Fault Monolith** (square cleaved at 45°, `8.5u` gap) and **Strata Shear** (two offset parallelograms) | Sculptural contemporary display type and stark mineral contrast. |
| **03. Nordic Atelier** | Alabaster `#F7F8FA`, Klein cobalt `#1849D6`, graphite `#131722`, warm linen `#E3DDD2` | `Bricolage Grotesque 700` + `JetBrains Mono` | **Twin Brackets** (two opposing L-frames opening a clear aperture) and **Mullion Grid** (pillar + two panes) | Daylight-first Scandinavian architecture and studio Mac software. |
| **04. Cedar & Lacquer** | Sumi lacquer `#1A1715`, kiln cedar `#D15538`, washi cream `#F4EDE2`, aged brass `#B48E54` | `Familjen Grotesk 700` + `IBM Plex Mono` | **Kerf S-Seal** (two interlocked blocks carving an `8u` joinery S) and **Kamon Ring** (two mirrored arcs) | Quiet precision joinery, warm dark surface, tactile everyday craft. |
| **05. Field Instrument** | Anodized alloy `#DDDCD7`, matte carbon `#141517`, safety orange `#FF4B12`, signal mint `#1C9C74` | `Archivo 700` + `IBM Plex Mono` | **Toggle S-Module** (two mirrored half-pills) and **Chassis & LED** (block, indicator dot, gauge slot) | Milled aluminum hardware inspired by Braun and Leica instruments. |

## What was verified and what was not

- **Verified:** all five directions and ten marks rendered via headless Chromium in both dark and
  light host modes (`contentHeight: 577px`, zero console errors), with all Google Fonts
  (`Newsreader`, `Syne`, `Bricolage Grotesque`, `Familjen Grotesk`, `Archivo`, `JetBrains Mono`,
  `IBM Plex Mono`) loaded and visually inspected at Dock tile and 16 px menu-bar size.
- **Not verified:** blind-read tests of the ten marks by fresh readers with no context, native
  macOS Finder/Dock rendering at 1x/2x Retina, and variable-font licensing review for commercial
  app embedding (all seven fonts above are SIL Open Font License on Google Fonts, to be double-checked
  before shipping).
