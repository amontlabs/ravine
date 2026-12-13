# Nix under recipes (v2)

## The choice

An agent's part, 13 December 2026. Your recipe asks for `zig_0_17 = "latest"`, `nodejs_26 = "latest"`,
`lychee = "0.24.2"`, `claude-code = "latest"` and `antigravity-cli = "latest"`. Today the engine
builds every recipe from one hardcoded nixpkgs commit (`nix.zig:32`, 30 June 2026), which lacks the
newer packages; and locking a whole recipe to a single commit means pinning `lychee = "0.24.2"`
breaks `ravine recipe update` the day `nixpkgs-unstable` moves `lychee` to `0.24.3`.

The options:

- **A per-recipe lock from `nixpkgs-unstable`, keeping earlier commits for pinned packages on update (recommended).**
  Normally a recipe locks to one commit of `nixpkgs-unstable`. When you run `ravine recipe update`,
  `latest` packages move to the newest commit while any exact version pin stays on its earlier
  locked commit if the newest commit moved past it (and coalesces back onto the single commit if
  the version still matches). No external index service is needed. For packages not prebuilt on
  `cache.nixos.org` (such as proprietary repacks like `claude-code` and `antigravity-cli`), only
  derivations whose download addresses Nix explicitly states are built; uncached source compiles
  and opaque lockfile fetches fail closed by name. It costs resolving on `add`/`update`, checking
  that imported commits belong to `nixpkgs-unstable`, and extra disk in `/nix/store` when a pinned
  package holds an older commit beside newer ones.
- **One nixpkgs commit per lock, refusing updates when a pin moves.** Smaller lock and one closure
  per recipe. It costs permanently blocking `ravine recipe update` whenever any pinned package
  advances upstream, and makes single-package nixpkgs updates impossible.
- **One hardcoded commit in the engine, moved per Ravine release.** Every recipe shares one commit.
  It costs waiting for a Ravine release for new packages and silently shifting recipes on upgrade.
- **A stable nixpkgs branch instead of `nixpkgs-unstable`.** Fewer upstream moves. It costs missing
  the packages needed for Ravine development (`zig_0_17`, `nodejs_26`, `omp`, `claude-code`,
  `antigravity-cli`), which live on `nixpkgs-unstable`.

Recommended: per-recipe lock from `nixpkgs-unstable` with per-package commit retention on update,
and the stated-downloads rule for uncached derivations.

## Notes

Verified live against `nixpkgs-unstable` and Hydra on 12 December 2026 (adversarial review by two
fresh agents):
- Present on `nixpkgs-unstable`: `zig_0_17` (0.17.1), `nodejs_26` (26.14.0), `lychee` (0.24.2),
  `omp` (19.5.0, MIT), `codex` (0.175.0, Apache-2.0), `claude-code` (2.1.337, unfree `fetchurl`
  from `downloads.claude.ai` with `DISABLE_AUTOUPDATER=1`), and `antigravity-cli` (1.5.29, unfree
  `fetchurl` from `storage.googleapis.com`).
- Hydra caches `omp`, `codex` and `lychee` for both `aarch64-linux` and `x86_64-linux`, and does
  not cache unfree packages (`claude-code`, `antigravity-cli`).
- Branch membership check addresses the GitHub fork-commit supply-chain note in `recipe-audit.md`.
- Unverified until live Mac build-VM measurement: exact Nix 2.31.3 `nix build --dry-run` +
  `nix derivation show` filtering for uncached derivations, branch-membership verification inside
  the resolve VM, and `/nix/store` overhead when two commits coexist in one recipe.
