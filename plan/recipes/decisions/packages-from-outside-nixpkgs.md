# Proprietary packages and packages outside nixpkgs

## The choice

An agent's part, 13 December 2026. Your recipe wants Claude Code, the Antigravity CLI and a
bleeding-edge release of Codex ahead of nixpkgs. Today the engine hardcodes only two coding agents
(`catalog.zig`), so Antigravity cannot be in a recipe at all, and every vendor URL change requires
a new Ravine release.

The options:

- **Nixpkgs with approved unfree packages + inline `github:` and `https://` direct fetches in `[packages]` (recommended).**
  Proprietary programs already in nixpkgs (`claude-code`, `antigravity-cli`) stay one line with
  nixpkgs-reviewed hashes, Nix-patched dynamic linking, and only their declared unfree names and
  download hosts allowed during build. Programs absent from or newer than nixpkgs stay in the same
  `[packages]` table via `github:owner/repo` (auto-matching Linux `arm64`/`x86_64` assets, refusing
  when ambiguous) or direct `https://` URLs (per-architecture when needed), unpacked whole into a
  package store directory so multi-file bundles work too. It costs inspecting uncached nixpkgs
  derivations in the resolve computer to list their download hosts up front, and resolving GitHub
  or direct URLs with trust-on-first-use checksums flagged in the plan.
- **Ban unfree in nixpkgs and force every proprietary program into a separate `[tools]` section with URL templates (rejected Model A draft).**
  Keeps nixpkgs strictly free. It costs breaking real packages (`antigravity-cli`'s real URL holds
  an opaque build number and asymmetric arch tokens `linux-arm/cli_linux_arm64.tar.gz` that a
  single template cannot express), forces users onto weaker trust-on-first-use downloads even when
  nixpkgs already holds reviewed hashes, and splits coding agents across two sections by licence.
- **A longer hardcoded vendor list in the engine.** Short recipes. It costs a Ravine release for
  every new agent or moved download URL, and couples the engine to specific vendors.
- **Arbitrary third-party Nix flakes in recipes.** Covers niche packages through community repos.
  It costs evaluating untrusted third-party Nix expressions and transitive inputs during build.

Recommended: nixpkgs with approved unfree + inline `github:` / `https://` escape hatches inside
`[packages]`.

## Notes

Verified live on 12 December 2026 (fresh Neon and Fable adversarial reviews):
- `claude-code` (`2.1.337`) and `antigravity-cli` (`1.5.29`) are both in `nixpkgs-unstable` as
  `fetchurl` binary repacks (`downloads.claude.ai` and `storage.googleapis.com`).
- `github.com/openai/codex/releases/latest` redirects to tag `rust-v0.177.4`, and its release
  download redirects to `release-assets.githubusercontent.com` (not `objects.githubusercontent.com`
  as `engine/src/recipes/nix.zig:93` assumed).
- polarzero, 13 December 2026: agreed to unified `[packages]` with nixpkgs unfree + `github:` /
  `https://` escape hatches and no `[tools]` section.

Verified live on an Apple Silicon Mac (Ubuntu 26.04 `arm64`, 14 December 2026):
- All 7 commands from `ravine-dev` ran cleanly from `/nix/var/nix/profiles/ravine/bin`: `zig`
  (`0.17.1`), `node` (`v26.14.0`), `lychee` (`0.24.2`), `omp` (`omp/19.5.0`), `claude`
  (`2.1.337 (Claude Code)`, wrapper sets `DISABLE_AUTOUPDATER='1'`), `agy` (`1.5.29`), and `codex`
  (`codex-cli 0.177.4`).
- `openai/codex` publishes 6 Linux musl archives per architecture (`codex-*`, `codex-app-server-*`,
  `codex-exec-server-*`, etc.). A bare `*` glob (`codex-*-unknown-linux-musl.tar.gz`) triggered
  live `AmbiguousAsset` refusal naming all 6 matches; `asset = "codex-{arch}-unknown-linux-musl.tar.gz"`
  matched uniquely for both `arm64` and `x86_64`, and the sole-file archive fallback linked
  `codex-aarch64-unknown-linux-musl` to `$out/bin/codex`.
- Fail-closed checks verified live: flipping 1 byte of `codex`'s `sha256` made `ravine recipe add --lock`
  refuse (`lock_mismatch`); omitting the redirect target `release-assets.githubusercontent.com` from
  a direct URL lock's hosts caused the build to fail at fetch with no disk kept; and a mismatched
  `sha256` on a valid canonical lock caused the build to fail at `fetchurl` with no disk kept and
  `lock.json` byte-for-byte unchanged.
- **Verified live on `devbox` (Ubuntu 26.04 `x86_64` KVM, 14 December 2026):** all 7 `x86_64`
  binaries ran cleanly from `/nix/var/nix/profiles/ravine/bin` (`zig 0.17.1`, `node v26.14.0`,
  `lychee 0.24.2`, `omp/19.5.0`, `claude 2.1.337 (Claude Code)` with `DISABLE_AUTOUPDATER='1'`,
  `agy 1.5.29`, `codex-cli 0.177.4`).
