# Nix under recipes (v2)

## The choice

An agent's part, 12 December 2026. You add a recipe with `nodejs_26`. Today the engine builds every
recipe from one nixpkgs commit fixed in its source (`engine/src/recipes/nix.zig`,
`default_nixpkgs_rev`), which goes stale as new package versions land.

The options:

- A lock per recipe, from `nixpkgs-unstable` (recommended). Each recipe is current when added and
  stays fixed by its lock until updated. It costs a resolve step when a recipe is added, and two
  recipes added a month apart hold different commits, so they share less disk.
- One commit in the engine, moved at each release. Every recipe shares it. It costs waiting for a
  Ravine release to get a newer package, and every recipe changes under you on upgrade.
- A stable channel instead of `nixpkgs-unstable`. Fewer surprises between updates. It costs newer
  packages polarzero needed on 11 December (`zig_0_17`, `nodejs_26`, `omp`), found only on
  unstable.

Recommended: a lock per recipe, from `nixpkgs-unstable`.

## Notes

An agent's part, 12 December 2026, from `research/2026-12-11-recipes-model-a-and-tools-plan.md`.
Replaces `nix-under-recipes`.
