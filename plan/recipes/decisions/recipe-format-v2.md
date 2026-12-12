# The format of a recipe (v2)

## The choice

An agent's part, 12 December 2026. You want Zig 0.17. Today you write `zig_0_17 = "latest"` because
`engine/src/recipes/catalog.zig` only maps six package families (`node`, `python`, `postgres`,
`go`, `ruby` and `java`): `node = "22"` works, while `zig = "0.17"` does not.

The options:

- The nixpkgs attribute as the key (recommended). One rule for every package, and what you write is
  what you can look up. It costs the six friendly names: `node = "22"` becomes
  `nodejs_22 = "latest"`.
- A table of friendly names in the engine, as today. It costs a Ravine release for each package
  added to it, and two naming rules to learn.

Recommended: the nixpkgs attribute as the key.

## Notes

An agent's part, 12 December 2026, from `research/2026-12-11-recipes-model-a-and-tools-plan.md`.
Replaces `recipe-format`.
