# When a recipe's lock changes

## The choice

An agent's part, 13 December 2026. Your recipe asks for `nodejs_26 = "latest"`, `claude-code = "latest"`,
`codex = "github:openai/codex"`, and `lychee = "0.24.2"`. A month later, `nixpkgs-unstable` has moved
`nodejs_26`, `claude-code`, and `lychee` (now `0.25.0`), and OpenAI has released a newer Codex.

The options:

- **Only on `ravine recipe update`, keeping pinned packages on their earlier locked commit (recommended).**
  A computer made today equals one made last month until you run `update`. When you update, all
  `latest` packages move forward, single-package `ravine recipe update <recipe> <package>` works
  the same for nixpkgs and direct packages, and pinned `lychee = "0.24.2"` stays on its earlier
  locked commit instead of failing the update. It costs remembering to update and a bounded extra
  nixpkgs closure when a pin stays behind.
- **Only on `ravine recipe update`, refusing the whole update when nixpkgs moves past a pin.**
  Keeps one commit per lock. It costs blocking every other update in the recipe until you delete
  your exact pin.
- **Resolve at every build.** Always current. It costs exact rebuilds, which is what a lock is for.
- **Update on a schedule.** It costs a trigger that is not you changing what your computers hold
  (`less-sure-less-power`).

Recommended: move only on `ravine recipe update <recipe> [package]`, with exact pins staying put
on their prior locked commit.

## Notes

polarzero, 13 December 2026: agreed that pinned packages should stay put on `ravine recipe update`
rather than blocking the rest of the recipe from updating.

Verified live on an Apple Silicon Mac (14 December 2026):
- Starting from `update-demo` locked at `codex 0.177.3` (`asks: "latest"`) and `lychee 0.24.2`
  (`asks: "0.24.2"`, nixpkgs `5845f98838c9`), running `ravine recipe update update-demo codex --yes`
  completed in 36s, moved only `codex` to `0.177.4`, kept `lychee 0.24.2` and nixpkgs commit
  `5845f98838c9` untouched, left running computer `u1` on `codex-cli 0.177.3`, and built new
  computer `u2` with `codex-cli 0.177.4`.
- **Verified live on `devbox` (`x86_64` Linux KVM, 14 December 2026):**
  `ravine recipe update update-demo codex --yes` completed in 114s, produced the exact same
  updated `content_hash` (`ca65381b...`) as on Mac, left `lychee 0.24.2` and nixpkgs commit
  `5845f98838c9` untouched, kept `u1` on `codex-cli 0.177.3`, and built `u2` with `0.177.4`.
