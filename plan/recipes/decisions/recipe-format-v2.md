# The format of a recipe (v2)

## The choice

An agent's part, 13 December 2026. Your recipe wants `zig_0_17`, `nodejs_26`, `lychee` pinned at
`0.24.2`, `claude-code`, `antigravity-cli`, and a newer release of `codex` straight from GitHub.
With a single flat `[packages]` table, every line sits in one place:

```toml
[packages]
zig_0_17 = "latest"
nodejs_26 = "latest"
lychee = "0.24.2"
claude-code = "latest"
antigravity-cli = "latest"
codex = "github:openai/codex"
```

The options:

- **One flat `[packages]` table with nixpkgs default, 1-line `github:` / `https://` escape hatches, and approval once at `add` or `update` (recommended).**
  One concept (`package`, retiring `tool` from recipes because `tool` already means agent/extension
  tools in `words.json`). No nested `[packages.foo]` headers for common cases, no friendly-name
  table in Zig to maintain (`nodejs_22 = "latest"` instead of `node = "22"`), and no `unfree = true`
  clutter in TOML since the preflight plan flags every unfree licence and vendor download host
  before locking. Creating computers from an approved recipe needs no repeat confirmation. It costs
  dropping the six built-in friendly package aliases and checking the plan on `add` to see which
  packages are unfree.
- **Two sections (`[packages]` and `[tools]`), banning unfree from nixpkgs.** Keeps nixpkgs strictly
  free. It costs forcing proprietary programs that already exist in nixpkgs (`claude-code`,
  `antigravity-cli`) into multi-line vendor URL blocks, splitting coding agents across two sections
  by licence, and colliding with `tool` in `words.json`.
- **Requiring `unfree = true` in `recipe.toml` in addition to plan approval.** Makes unfree visible
  in git diffs of the recipe itself. It costs forcing authors and models to guess nixpkgs licence
  tags before running `add`, when the plan and lock already record and require approval for them.

Recommended: one flat `[packages]` table, clean nixpkgs attribute keys, `github:`/`https://`
inline escape hatches, and single approval at `add` or `update`.

## Notes

polarzero, 13 December 2026: rejected splitting `[packages]` and `[tools]`, rejected nested
`[packages.codex]` blocks in favor of flat 1-line `github:owner/repo` / `https://...` entries, and
approved single confirmation at `add`/`update` without repeating it on computer creation.
