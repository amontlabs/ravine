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

Verified live on an Apple Silicon Mac (Ubuntu 26.04 `arm64` base, Nix `2.31.3`, 14 December 2026):
- **Resolve (`ravine recipe add ravine-dev`):** 82s cold inside an isolated resolve VM across 7
  packages (`antigravity-cli 1.5.29`, `claude-code 2.1.337`, `codex 0.177.4`, `lychee 0.24.2`,
  `nodejs_26 26.14.0`, `omp 19.5.0`, `zig_0_17 0.17.1`) for both `arm64` and `x86_64`, locking
  `nixpkgs-unstable` commit `5845f98838c97f955775009bea141c8e442b692c`
  (`sha256-9VCZAHS3oQT7vzDKhjNkBHUmtvBx/83xRaDsR0+qYyc=`) across 8 build hosts.
- **Stated downloads inspection:** `pkgs.fetchurl` in `nixpkgs-unstable` uses
  `__structuredAttrs = true` (`urls` lives in `env.__json` / `structuredAttrs`), and cross-arch
  dry-run from `aarch64-linux` requires `--option extra-platforms "aarch64-linux x86_64-linux"`.
  Both `antigravity-cli` and `claude-code` resolved cleanly for `arm64` and `x86_64`; `lychee`,
  `nodejs_26`, `omp`, and `zig_0_17` substituted directly from `cache.nixos.org`.
- **Build (`ravine recipe build ravine-dev`):** 87s cold (91s on clean rebuild), 0s warm cache hit,
  `lock.json` byte-for-byte unchanged. `github:NixOS/nixpkgs/<rev>?narHash=...` (including `/`, `+`,
  `=`) succeeded under `nix build --pure-eval --no-write-lock-file`. Final `/nix` inside the booted
  computer measured `5.0G` (under the 6 GiB tripwire), and `nix show-config` confirmed
  `sandbox = true` even with `build-users-group =` empty.
- **Branch-membership check & two-commit `/nix/store` overhead:** verified live inside the
  isolated resolve and build VMs using `compare/nixpkgs-unstable...<rev>?per_page=1` (`status` in
  `behind`/`identical` and `ahead_by == 0`, checked before fetching or evaluating any explicit
  commit):
  - Off-branch commit (`nixos-24.11` tip `50ab793786d9`) refused fail-closed in 41s without
    fetching or evaluating its tarball (`not on branch nixpkgs-unstable`).
  - Real 1-month-older `nixpkgs-unstable` commit (`22b55d6f8398`, 19,552 commits behind HEAD)
    accepted and locked beside HEAD (`nixpkgs: [a, b]`).
  - Apples-to-apples build (`nodejs_26` + `lychee`): 1-commit resolve 50s / build 38s / `/nix`
    **963 MiB** vs 2-commit (1 month apart) resolve 78s (+28s) / build 62s (+24s) / `/nix`
    **1,520 MiB** (**+557 MiB** overhead; both binaries ran cleanly side by side).
- **Unverified / pending:** none.

Verified live on `devbox` (Ubuntu `x86_64` Linux KVM, Nix `2.31.3`, 14 December 2026):
- **Resolve (`ravine recipe add ravine-dev`):** 215s cold on `x86_64` KVM, producing the exact
  byte-for-byte identical `lock.json` SHA-256 (`811a4b80...`) and `content_hash` (`09205641...`)
  as the independent `arm64` Mac resolve.
- **Build (`ravine recipe build ravine-dev`):** 185s cold (well under the 5-minute tripwire), 0s
  warm cache hit, `lock.json` unchanged, `import-and-build` framed transfer verified, final `/nix`
  measured `4.8G`, and `nix show-config` confirmed `sandbox = true` with `build-users-group =` empty.
