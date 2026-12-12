# Tools fetched by a recipe

## The choice

An agent's part, 12 December 2026. Your recipe wants Claude Code, the Antigravity CLI and `omp`.
Today the engine holds a fixed list of two coding agents with their download addresses
(`engine/src/recipes/catalog.zig`), so the Antigravity CLI cannot be in a recipe at all.

The options:

- Tools the recipe describes (recommended). Any vendor's program uses the same download, checksum
  and build-host checks. It costs three more lines per tool in a recipe, and the address is yours
  to get right.
- A longer list in the engine. Short recipes. It costs a Ravine release for each new program and
  each vendor that moves its downloads, and the engine takes sides between coding agents.
- Unfree packages from nixpkgs, allowed one by one. No address to write. It costs versions that
  lag the vendor (nixpkgs held `agy` 1.5.21 when the vendor served 1.5.28) and a second way in
  for the same programs.

Recommended: tools the recipe describes. One mechanism covers every vendor program without keeping
a list of coding agents in the engine.

## Notes

An agent's part, 12 December 2026, from `research/2026-12-11-recipes-model-a-and-tools-plan.md`.
Replaces `claude-code-fetched-by-recipe`.
