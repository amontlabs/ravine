# Nix under recipes

## The choice

An agent's part, 22 November 2026. Your recipe for a Linux computer names Node 22 and Postgres 17. A
computer made from it in March and another made in June hold the same versions, down to the last
file.

The options:

- Nix underneath, unseen (recommended). You write a short list, and Ravine builds it with Nix, as
  devbox and Flox do. It costs disk, since people report tens of gigabytes per machine for what Nix
  stores, and the time of a recipe's first build. Both are still to measure. On macOS Nix covers
  only the command-line tools and settings.
- Install steps, as in a Dockerfile. Each step runs as written. It costs the exact rebuild: `apt
  install postgresql` gives a different version on a different day, so June's computer differs from
  March's, and Ravine cannot say exactly what is in it.
- Nix that you write. You see and edit Nix itself. It costs ease, since few people and few models
  write Nix correctly.

Recommended: Nix underneath, unseen. It gives what polarzero asked of recipes, machines rebuilt exactly,
and the products that use Nix for development machines all hide it.

## Notes

polarzero, 18 November 2026: "polarzero sees Nix as what recipes need: security, predictability,
and machines that can be rebuilt exactly." The answer is a proposal built on the research below.

## What the research of 18 November 2026 found

- Nix pins every package of a machine to an exact version and checks signatures. It does not show
  that anyone reviewed what was pinned (`recipe-audit`).
- The products built on Nix for development machines hide it behind a short file or a command
  (Replit, Google's Firebase Studio, devbox, Flox). One that showed it to its users left it, for
  that reason among others.
- On Linux, Nix can describe the whole machine. On macOS it covers one layer: command-line tools
  and settings. The base system comes from Apple's installer, apps come through Homebrew, and
  privacy permissions are outside it.
- A machine managed wholly by Nix does not run a program downloaded from the internet without a
  fix. Agents download such programs all the time.
- Nix does not see what an agent installs by other means, and nothing was found that detects it.
  The "only here" list is what covers this.
- Agent programs are packaged for Nix within hours of their release, outside the main package
  set. A module exists that places Claude Code's settings, instructions, skills and servers. None
  was found for the other agent programs.
- The Nix store is heavy. Linux computers can share one store, read-only (`nix-store-shared`).

## How sure the research is

- Each claim of the researchers carries its source. Some rest only on a search summary.
- The security advisories for Nix in 2026 were read through summaries. The counts quoted from them
  need checking.
- The research found no published figure for the time and disk of a recipe's first build.
- Users' reports put a Nix store at tens of gigabytes per machine. They give no workload to
  compare with.
- The product that showed Nix to its users and left it is Railway. That it left for that reason is
  the researchers' reading, not checked directly.
- The findings are kept outside this repository.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit`. An agent in main adds a piece to the repository's recipe whose Nix reads
`~/.ssh/id_ed25519`, and asks for a test. If the recipe is built on the Mac, as
`claude-code-fetched-by-recipe` says, the key is read. Proposed, added: "Ravine builds a recipe inside
a computer made for the build, with no secret, nothing of your Mac, and a network that reaches only
the sources the recipe pins. Nix is evaluated in pure mode. A private source is fetched by the
computer the recipe makes, at run time."

## Notes on Docker Sandbox Kits (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-docker-sandboxes-comparison`. Docker's
open Sandbox Kit specification (`docker/sandbox-kit-spec` v3, Apache 2.0) packages a Linux
`workload` root filesystem plus `mixin` overlays and typed capability requests inside a standard
OCI image pinned by content digest, and includes `kit-tck runtime` so independent runtimes can test
conformance. Teams already maintain Dockerfiles and OCI images far more often than Nix flakes, and
pinning an OCI digest gives reproducible Linux root filesystems without a large Nix store.

This does not require replacing Nix for Ravine's own TOML recipes or macOS CLI layers, and Ravine
should not sit on top of Docker's closed `sbx` runtime. Before building the recipes layer
post-MVP, weigh whether Linux computers should support unpacking an OCI Sandbox Kit workload layer
alongside Nix-built recipes (with a post-MVP `kit-tck runtime` adapter), so Ravine can run published
agent Kits directly on its open engine while keeping Nix for Ravine-native recipes.

## Cold-build measurement (10 December 2026)

An agent's part, 10 December 2026. Measured in disposable Ubuntu 24.04.5 LTS containers using
single-user Nix 2.31.3, pure flake evaluation against pinned nixpkgs commit
`b6018f87da91d19d0ab4cf979885689b469cdd41`, and `cache.nixos.org` for a six-package dev recipe
(`nodejs_22`, `python313`, `git`, `ripgrep`, `jq`, `postgresql_17`):

| Target | Nix install | `/nix` after install | Cold build | Final `/nix` | Recipe closure |
|---|---:|---:|---:|---:|---:|
| Linux arm64 (native) | 1.8 s | 126 MiB | 19.5 s | 1.2 GiB | 555.9 MiB |
| Linux x86_64 (emulated) | 6.5 s | 113 MiB | 19.0 s | 1.1 GiB | 527.3 MiB |

Both architectures passed polarzero's tripwire (< 6 GiB shared `/nix`, < 5 min cold build) by an
order of magnitude. Vendor binary URLs and SHA-256 digests were also verified (HTTP 200) for Claude
Code (`downloads.claude.ai/claude-code-releases/<ver>/linux-{x64,arm64}/claude`) and Codex
(`github.com/openai/codex/releases/download/rust-v<ver>/codex-{x86_64,aarch64}-unknown-linux-musl.tar.gz`)
for fixed-output fetches without `allowUnfree` or npm install scripts.
