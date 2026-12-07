# Optical hardware Mac app design (v3)

## The choice

An agent's part, 7 December 2026. You are watching `fix-auth` refactor an auth module while
`dev-box` waits on an OAuth link. You inspect the `#12 → #15` receipt across the fork from
`dev-box`, check the disk diff and refused host attempts, verify the record chain, and adjust
`fix-auth`'s boundary without losing your place in the record.

The options:

- Optical hardware v3 design (recommended), anchored in the `design/` workbench (`ravine-v3-master`).
  It replaces `mac-app-design-v2` with six concrete changes:
  1. **Optical hardware palette and brand alignment.** Obsidian Graphite dark surfaces and Mineral
     Alabaster light surfaces with machined elevation hairlines, IBM Plex typography, the `R1`
     Overhang `r` mark, and Clay reserved strictly for outside control and receipt selection.
  2. **No permanent left sidebar in a computer workspace.** The constant 40pt titlebar holds
     `Overview › <computer> ⌄` and a fleet alert badge (`N waiting`) when another peer needs you,
     giving the full window width to the 58pt grain bench and the four lenses down to 960pt.
  3. **Three-scale containment aperture.** `18pt` pure glyph in the titlebar, `32pt`/`34pt`
     boundary ring plus three quiet stratum bars in Overview and the spine (no alert marks crammed
     inside small icons), and a `96pt` hover/click chamber with `M / T / F` reticles and direct
     particle inspection. Animation runs only while lines arrive (zero idle frames).
  4. **Latest entries at the top.** `Record`, `Traffic`, and Inspector sublists show the newest
     lines first, matching Overview History, with scroll anchoring while scrolled down in Live mode.
  5. **Shared 360pt right dock for `Boundary` and `Secrets`.** Opens below the full-width spine so
     the grain bench never narrows, swaps cleanly between `Boundary` and `Secrets` (`⌘5`), replaces
     native dropdowns with machined menu pickers, and shows dashed ghost knobs and rows while a
     change waits for the engine (`sent ≠ done`).
  6. **Strictly honest MVP data.** Drops unbuilt Audit extension surfaces from the base workspace
     spec, keeps `Diff` honest to `DiffRow` (`kind`, `sizeBefore`, `sizeAfter`, inline disk-gap
     rows), qualifies `Network` and `Traffic` totals with `≥` when a gap falls inside the span, and
     makes failed `Verify` persistent with carmine broken epistemic rails from the tampered line
     upward.
- Keep `mac-app-design-v2` with Liquid Glass chrome, a separate Computer settings sheet, oldest-first
  Record scrolling, and unbuilt Audit extension placeholders.

Recommended: optical hardware v3 design. It matches the site's visual language, reclaims full
workspace width without losing fleet awareness, makes live and historical state legible without
inventing unbuilt engine fields, and keeps every pending action honest until the engine settles.

## polarzero's words, 7 December 2026

polarzero chose the optical hardware palette matching the site, removed unbuilt Audit extension
mockups, chose the no-sidebar breadcrumb switcher plus fleet alert badge, chose the three-scale
containment aperture with shape-encoded state and hover details, asked for logs to show the latest
entries at the top, and approved drafting this replacement decision alongside the shared `design/`
workbench.
