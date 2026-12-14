# A computer made from a recipe

## The choice

An agent's part, 22 November 2026. You make main from a recipe that names macOS, Claude Code, Node
22 and computer use, and main comes up with all of it. A Linux computer for a test is made from its
own recipe the same way, with the same versions every time.

The options:

- Build it (recommended). Everything a computer holds beyond its system comes from a text you can
  read, with exact versions, and Ravine keeps that text with the computer. It costs disk for what Nix
  stores, reported at tens of gigabytes per machine, and the time of a recipe's first build. Both
  are still to measure.
- Leave it out. Every computer starts bare, and you or an agent set it up inside, then fork it. It
  costs every fresh computer, since a task or a Linux computer beside main starts with nothing in
  it, and nothing can make main again if it is lost.

Recommended: build it. Tasks that start ready, Linux computers beside main and the list of what is
only on a computer all stand on it.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It needs `nix-store-shared`, which is open.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-wave4e-counter-and-recipes-security-audit`.

- **A recipe is built inside a computer, never on the Mac.** No entry says where a recipe is built,
  and `claude-code-fetched-by-recipe` says "on the Mac". A recipe's build runs other people's code:
  build scripts, install scripts, a piece's own Nix. Case: an agent in `main` adds a piece to the
  repository's recipe whose Nix reads `~/.ssh/id_ed25519` while it is evaluated, then asks for a
  test; built on the Mac, the key is read. The audit proposes, for `nix-under-recipes`: "Ravine builds
  a recipe inside a computer made for the build, with no secret, nothing of your Mac, and a network
  that reaches only the sources the recipe pins. Nix is evaluated in pure mode. A private source is
  fetched by the computer the recipe makes, at run time."
- **Each computer gets its own identity.** Every computer made from one kept disk starts with the
  same `machine-id`, SSH host keys and random seed; `fork-identity` gives new ones to forks only. The
  disk Ravine keeps for a recipe holds none of them, and each computer made from it gets its own.
- **Nothing else runs while System Integrity Protection is off.** A recipe's installer that runs
  then can write approvals for itself into the kept disk every computer of that recipe starts from.
  Each approval is bound to its app's code requirement (`approvals-set-by-a-recipe`).
- Each computer keeps its own Nix store on its own disk, so there is no shared store to poison
  (`nix-store-shared` holds).

## Protocol model

An agent's part, 10 December 2026. Isolated blank-computer recipe builds, exclusive cache build
locking, offline identity stripping, crash-safe flush-before-rename cache publishing, concurrent
create callers, and unique per-computer identity assignment are modeled in
`research/2026-12-10-multi-host-and-recipes-tla/` (`RecipeBuildCache.tla`: 6,502 generated / 1,854
distinct states, graph depth 27, 26/26 actions covered, 3 planted faults caught, TLC exit 0).

## Unified `[packages]` and lock update (December 2026)

An agent's part, 13 December 2026, following adversarial review and discussion with polarzero.
Replaced the rejected `[packages]` / `[tools]` split with one flat `[packages]` table (nixpkgs by
default with approved unfree packages, plus 1-line `github:` and `https://` direct escape hatches),
per-package nixpkgs commit retention on update, approval once at `add`/`update`, and background
self-updaters kept off. Updated `what`, `needs` (`nix-under-recipes-v2`, `recipe-format-v2`,
`packages-from-outside-nixpkgs`, `recipe-lock-moves-on-update`, `computer-keeps-its-lock`), and
`scenarios`. Removed the prior `verdict` so polarzero can rule on the revised entry.
