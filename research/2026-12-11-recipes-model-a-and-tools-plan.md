# Recipes, Model A: intent in the recipe, exactness in the lock

11 December 2026, by an agent, read against `main` at `2f655fa8b`. Evidence for the plan, not the
plan: where this page and `plan/` differ, `plan/` holds. Nothing here is built or taken yet.
polarzero approved the design of section 1 in conversation; the entries of section 2 still need
`plan take`.

Runs in parallel with `research/2026-12-11-onboarding-and-multihost-ux-plan.md` (multi-host
onboarding and SSH). Section 3 says which files are whose.

## Prompt for a fresh session

### Running inside a Linux Ravine VM (no access to the Mac or the `devbox` host)

```text
Read research/2026-12-11-recipes-model-a-and-tools-plan.md and AGENTS.md, then guides/engineering.md and guides/engine-checks.md.
You are running inside a Linux Ravine computer: you cannot reach the devbox host, and you cannot run macOS Xcode, Swift or RAVINE_TRACE app checks. Test natively on Linux: `cd engine && zig build test-recipes`, `zig build test-command`, `zig build check-source`, and `plan check` from the repository root. Never run tools/ci/check.sh.
List as pending verification, in your final report: the Swift checks of step 9 (`cd app && swift test --filter RavineAppTests`), and every live KVM recipe build and resolve of step 10. Write the Swift change anyway if its entry is taken, and say it was not compiled.
Start with step 0: write the entries of section 2 as files, run `plan check`, and show polarzero each one for a verdict. Do not code a step before the entries it rests on are taken.
You own only: plan/recipes/, engine/src/recipes/, engine/src/command/recipe*.zig, app/Sources/RavineAppCore/Recipe*.swift, app/Tests/RavineAppTests/RecipeCatalogTests.swift, and the recipe tests of engine/test/command_test.zig.
Another agent is executing research/2026-12-11-onboarding-and-multihost-ux-plan.md at the same time. In the shared files (engine/src/command/parse.zig, failure.zig, help.zig, plan/order.json, app/Sources/RavineAppUI/Shell/NewComputerPanel.swift) change only the recipe lines section 3 names, in one small commit each, and touch nothing else there. Stay out of every other file.
Every claim marked "unverified" is an inference: do not build on it as a fact.
```

### Running on the MacBook Pro (full Xcode + `ssh devbox` access)

```text
Read research/2026-12-11-recipes-model-a-and-tools-plan.md and AGENTS.md, then guides/engineering.md and guides/engine-checks.md, and execute the plan in order.
Start with step 0: write the entries of section 2 as files, run `plan check`, and show polarzero each one for a verdict. Do not code a step before the entries it rests on are taken.
You own only the files section 3 lists; another agent is executing research/2026-12-11-onboarding-and-multihost-ux-plan.md at the same time, so in the shared files change only the recipe lines section 3 names.
Run only the tests that prove each step (the commands under each step). Step 9 runs `cd app && swift test --filter RavineAppTests`. Step 10 is live: a resolve and a build on this Mac, then on devbox (`--host devbox`), measured and written into the notes of the entries.
Every claim marked "unverified" in section 6 is an inference: measure it in step 10 before relying on it, and correct this file's schema where the measurement disagrees.
```

## 1. The contract

Three things, each with one job. There is no fourth state.

| Thing | Holds | Written by | Moves when |
|---|---|---|---|
| **Recipe** (`recipe.toml`) | What you want: `"1.5.28"` pins, `"latest"` (or `"*"`) tracks | You, or a model | You edit it |
| **Lock** (`lock.json`) | What that is, exactly: one `nixpkgs-unstable` commit, the exact version of every package and tool, a SHA-256 for each tool and architecture | `ravine recipe add`, by resolving | Only `ravine recipe update <recipe> [tool]` |
| **Computer** | What the lock says, nothing else | The build, pure Nix | Never by Ravine. Inside, you install what you like |

Rules that follow, all in force together:

1. **A build reads only the lock.** No install script runs at build or at first start, no
   "latest" is looked up then, and every fetch is fixed-output and hash-checked. Two computers
   made from one lock hold the same files.
2. **`latest` is resolved once.** `recipe add` turns it into an exact version in the lock. It
   stays there until `recipe update`. `"*"` is read as `"latest"` and written back as `"latest"`.
3. **A pin is an assertion.** `zig_0_17 = "0.17.1"` means: the locked nixpkgs must hold exactly
   that. When it does not, `add` or `update` refuses and names the package and the version it
   found. There is one nixpkgs commit per lock, never one per package.
4. **`[tools]` is the one way in for vendor programs.** A package nixpkgs marks `unfree` is
   refused by name, with a line saying to write it under `[tools]`. No `allowUnfree`, no
   per-package opt-in.
5. **Zig knows no program and no package.** `catalog.Agent`, `catalog.agentUrl`,
   `catalog.codexMember`, `catalog.families` and `nix.default_nixpkgs_rev` are deleted. A
   package is a nixpkgs attribute. A tool is a URL the recipe writes.
6. **Build hosts are shown and approved.** Nix's own hosts stay a fixed list in Zig. Each tool
   adds the host of its `url`, of its `latest` and its declared `redirect_host`, and the plan
   lists them with the tool that asks for each. The build computer still holds no secret.
7. **Your own installs win, and stay yours.** In a computer, `~/.local/bin` comes before
   `/nix/var/nix/profiles/ravine/bin` on `PATH`. A tool that updates itself there, or that you
   install there, is what runs, and it is only on that computer.

What does not change: Ubuntu base (`recipe-shape`), each computer's own Nix store
(`nix-store-shared`), build in an isolated blank computer, the cache and the stamp
(`builder.zig`, `claim.zig`), `[computer]`, `[rules]`, `[secrets]`. `nix.default_nix_version`
stays in Zig: it is Ravine's build tool, not something a recipe names.

## 2. Plan entries to write first (step 0)

Verdicts are polarzero's, with `plan take <id>`. Each new decision gets a notes file starting
with `## The choice` (`plan/README.md`); the summaries below are its content, to be written out
in the notes' usual form (one case, the options with their cost, the one recommended).

`recipe-format`, `nix-under-recipes` and `claude-code-fetched-by-recipe` were taken by
polarzero, so they are not edited: a new decision names each in `replaces`
(`plan/README.md`, "Changing what was taken"). None of the three added a statement, so nothing
has to be set again. New ids go in `plan/order.json`, stage `after-mvp`, each right after the
entry it replaces; the two new questions go after `tools-fetched-by-recipe`.

### Entry A, decision: `plan/recipes/decisions/tools-fetched-by-recipe.json`

```json
{
  "asks": "Where do programs that nixpkgs cannot give, such as a vendor's coding agent, come from in a recipe?",
  "answer": "A recipe names such a program as a tool: a name, the version it wants, and the vendor's own download address with the version and the architecture as placeholders. Ravine knows no vendor and no program by name, and ships no copy of any. When the recipe is added, Ravine resolves each tool to an exact version and a SHA-256 for each architecture, and writes them in the recipe's lock. The build fetches each tool from that address inside the isolated build computer and holds it to the lock's checksum. If a download fails or its checksum differs from the lock, the recipe is not built and no computer is made from it, and Ravine says which download failed and why.",
  "replaces": ["claude-code-fetched-by-recipe"],
  "needs": ["nix-store-shared", "nix-under-recipes-v2"],
  "suggest": {
    "verdict": "take",
    "why": "One mechanism for every vendor program, with no list of coding agents in the engine."
  }
}
```

**The choice.** Your recipe wants Claude Code, the Antigravity CLI and `omp`. Today the engine
holds a list of two agents with their addresses (`catalog.zig`), so the Antigravity CLI cannot
be in a recipe at all.

- Tools the recipe describes (recommended). Any vendor's program, same checks for all. It costs
  three more lines per tool in a recipe, and the address is yours to get right.
- A longer list in the engine. Short recipes. It costs a Ravine release for each new program
  and each vendor that moves its downloads, and the engine takes sides between coding agents.
- Unfree packages from nixpkgs, allowed one by one. No address to write. It costs versions that
  lag the vendor (nixpkgs held `agy` 1.5.21 when the vendor served 1.5.28) and a second way in
  for the same programs.

### Entry B, decision: `plan/recipes/decisions/recipe-format-v2.json`

```json
{
  "asks": "In which format is a recipe written?",
  "answer": "A recipe is a short file in TOML. It names the system, the pieces it includes (once `recipes-of-pieces` is built), its packages, its tools, and the rules, secrets, channels and resources its computer needs. A package is written by its nixpkgs attribute, a tool by a name of its own, and each takes either an exact version, which pins it, or `latest`, which follows the newest when the recipe's lock is updated. The format is Ravine's own, in the shape devbox and Flox use for the same job, so that a person reads a recipe in a minute and a model writes one correctly. Before making or starting a computer, Ravine runs a fail-closed preflight plan that lists the exact versions and checksums the lock holds, every host the build reaches and which tool asks for it, and every requested host, secret, channel and resource, for your yes. It names any line it cannot use, and refuses to start if a required capability cannot be satisfied.",
  "replaces": ["recipe-format"],
  "needs": ["recipe-pieces"],
  "suggest": {
    "verdict": "take",
    "why": "The recipe says what you want in words you would use, and the plan shows exactly what that became before anything is built."
  }
}
```

**The choice.** You want Zig 0.17. Today you write `zig_0_17 = "latest"` because the engine only
knows how nixpkgs names six packages (`node = "22"` works, `zig = "0.17"` does not).

- The nixpkgs attribute as the key (recommended). One rule for every package, and what you
  write is what you can look up. It costs the friendly names: `node = "22"` becomes
  `nodejs_22 = "latest"`.
- A table of friendly names in the engine, as today. It costs a release for each package added
  to it, and two rules to learn.

### Entry C, decision: `plan/recipes/decisions/nix-under-recipes-v2.json`

```json
{
  "asks": "Is Nix the base of recipes?",
  "answer": "Ravine builds each recipe with Nix. A recipe has a lock: one commit of `nixpkgs-unstable`, the exact version of every package and tool, and a checksum for every tool, so the same recipe and lock make the same computer again. Ravine fixes no commit of nixpkgs of its own. A user does not write Nix: a recipe names packages, tools and pieces, and Ravine turns it into Nix, as devbox and Flox do. A package nixpkgs marks unfree is refused by name: such a program is written as a tool. Ravine builds a recipe inside an isolated, secret-free blank computer made for the build, never on the host, with Nix evaluated in pure mode. That computer reaches only Nix's own sources and the hosts of the recipe's tools, each shown in the preflight plan. Whoever writes a new piece may use Nix inside it. What Nix cannot describe, Ravine does as steps of its own. If Nix cannot build a recipe, no computer is made, and Ravine shows the package that failed and why.",
  "replaces": ["nix-under-recipes"],
  "needs": ["recipe-pieces"],
  "suggest": {
    "verdict": "take",
    "why": "A commit fixed in the engine goes stale with every release of every package; a lock per recipe stays exact and can move."
  }
}
```

**The choice.** You add a recipe with `nodejs_26` in December. The engine builds every recipe
from one nixpkgs commit written in its source (`nix.zig:32`, 30 June 2026), which holds no
`nodejs_26`.

- A lock per recipe, from `nixpkgs-unstable` (recommended). Each recipe is exact and current
  when added. It costs a resolve when a recipe is added, and two recipes added a month apart
  hold different commits, so they share less disk.
- One commit in the engine, moved at each release. Every recipe shares it. It costs waiting for
  a Ravine release to get a newer package, and every recipe changes under you on upgrade.
- A stable channel instead of unstable. Fewer surprises between updates. It costs the packages
  polarzero needed on 11 December (`zig_0_17`, `nodejs_26`, `omp`), found only on unstable.

### Entry D, decision: `plan/recipes/decisions/recipe-lock-moves-on-update.json`

```json
{
  "asks": "When does a recipe's lock change?",
  "answer": "Only when you ask. `ravine recipe update <recipe>` resolves the lock again: the newest commit of nixpkgs, and the newest version of every package and tool the recipe does not pin. `ravine recipe update <recipe> <tool>` moves that one tool and nothing else. Ravine shows what would change, old version beside new, and writes the new lock after your yes. Adding a recipe again after editing it resolves only the lines that changed. Nothing else moves a lock: not a build, not a new computer, not time. A pin the new lock cannot satisfy refuses the update and names the line; the old lock stays.",
  "needs": ["nix-under-recipes-v2", "tools-fetched-by-recipe"],
  "suggest": {
    "verdict": "take",
    "why": "You decide the day versions move, and you see the change before it is made."
  }
}
```

**The choice.** Your recipe says `claude = "latest"`. Three weeks later the vendor has released
six versions.

- Only on `recipe update` (recommended). A computer made today equals one made three weeks ago.
  It costs remembering to update.
- At every build. Always current. It costs the exact rebuild, which is what a lock is for.
- On a schedule. It costs a trigger that is not you changing what your computers hold
  (`less-sure-less-power`).

### Entry E, decision: `plan/recipes/decisions/computer-keeps-its-lock.json`

Recommended answer first; the other option is in the choice. This is the one entry where the
verdict is open in substance.

```json
{
  "asks": "When a recipe's lock moves, what happens to the computers already made from it?",
  "answer": "Nothing. A computer keeps what the lock held when it was made, and Ravine never changes the programs inside a computer after that. Ravine shows which lock a computer was made from and whether its recipe has moved since. To catch up, you make a new computer from the recipe, or you update a tool inside the computer yourself. In a computer, `~/.local/bin` comes before the recipe's programs, so what you or a tool's own updater installs there is what runs, and it is only on that computer.",
  "needs": ["recipe-lock-moves-on-update"],
  "suggest": {
    "verdict": "take",
    "why": "It needs no new way into a running computer, and a tool's own updater already does the job for the programs that change most."
  }
}
```

**The choice.** `main` was made in December and has lived since. In February you run
`recipe update`: the lock now holds a newer Claude Code and a newer Node.js. `main` still has
December's.

- **A. Existing computers keep their lock (recommended).** New computers get February's. In
  `main`, `claude update` installs into `~/.local/bin` and wins; Node.js stays December's until
  you make `main` again or install another yourself. It costs drift: `main` is no longer what
  its recipe says, and for packages (not tools) there is no one-command catch-up.
- **B. `ravine computers update <name>`: switch the computer's Nix profile to the new lock,
  with your yes.** Ravine builds the new profile in the isolated build computer, copies that
  closure into the running computer, and sets `/nix/var/nix/profiles/ravine` to it; the old
  generation stays for a rollback. `main` matches its recipe again. It costs a new path that
  writes into a running computer's store (import of a closure, trust of what is imported, disk
  for two generations, programs running from the old one), none of it built or measured.
- C. Catch up at the next start, without asking. Ruled out: programs change under running work
  with no yes from you.

Recommended: A now. B is a feature to propose later, on its own entry, once A is lived with:
nothing in A blocks it, since the profile path and the lock are already what B would switch.

### Entry F, feature: edit `plan/recipes/features/made-from-a-recipe.json`

Changing `what`, `needs` or `scenarios` removes the verdict in the same edit; polarzero takes
it again. Three edits:

1. In `what`, replace "(with coding agents fetched by pinned version and checksum)" by "(with
   tools fetched from their vendor at the version and checksum the recipe's lock holds)".
2. In `needs`, replace `nix-under-recipes`, `recipe-format` and `claude-code-fetched-by-recipe`
   by `nix-under-recipes-v2`, `recipe-format-v2`, `tools-fetched-by-recipe`, and add
   `recipe-lock-moves-on-update` and `computer-keeps-its-lock`.
3. In `scenarios`: in the first scenario's `given`, "naming Linux packages, tools, resources,
   and allowed hosts". Replace the second scenario and add two:

```json
{
  "id": "recipe-preflight-refuses-unknown-capability-or-unfree-package",
  "kind": "failure",
  "surfaces": ["cli", "engine"],
  "given": "A TOML recipe with an unsupported capability, an unknown key, an `[agents]` section, a tool whose address is not a plain https address of a public host, or a package nixpkgs marks unfree.",
  "when": "The user runs recipe preflight or attempts to add the recipe.",
  "contrast": "A valid recipe with free packages and well-formed tools passes preflight.",
  "then": [
    { "id": "refused-fail-closed", "check": "Ravine fails closed, names the offending line, and writes no lock and creates no computer." }
  ]
},
{
  "id": "tool-download-differs-from-the-lock",
  "kind": "failure",
  "surfaces": ["cli", "engine", "helper"],
  "given": "A registered recipe whose lock holds a tool's SHA-256, and a vendor address that now serves other bytes for that version.",
  "when": "The user builds the recipe.",
  "contrast": "With the bytes the lock names, the same build ends with a kept disk.",
  "then": [
    { "id": "no-disk-kept", "check": "The build fails at the fetch, no disk enters the cache and no computer is made." },
    { "id": "names-the-tool", "check": "Ravine names the tool and says its download does not match the lock." },
    { "id": "lock-unchanged", "check": "The lock is byte for byte what it was." }
  ]
},
{
  "id": "lock-moves-only-on-update",
  "kind": "use",
  "surfaces": ["cli", "engine"],
  "given": "A registered recipe with one tool at `latest` and one pinned, a computer made from it, and a vendor that has since released a newer version of both.",
  "when": "The user builds the recipe again, then runs `ravine recipe update`, approves, and makes a second computer.",
  "then": [
    { "id": "build-does-not-move-the-lock", "check": "Building again changes nothing in the lock and reuses the kept disk." },
    { "id": "update-moves-latest-only", "check": "After the update the lock holds the newer version and checksums of the `latest` tool; the pinned tool is unchanged." },
    { "id": "old-computer-untouched", "check": "The first computer still holds the old version; the second holds the new one." }
  ]
}
```

The first of these keeps the existing test's place: rename
`engine/src/recipes/builder_test.zig::recipe-preflight-refuses-unknown-capability-or-bad-checksum`
with the scenario and update `at`.

## 3. Who owns which file

**This plan owns** (the onboarding agent stays out):

- `plan/recipes/**`
- `engine/src/recipes/**` (all of `catalog`, `toml`, `preflight`, `nix`, `store`, `builder`,
  `helper_build`, `claim`, `recipes.zig` and their tests)
- `engine/src/command/recipe.zig`, and any new `engine/src/command/recipe_*.zig`
- `app/Sources/RavineAppCore/RecipeCatalog.swift`, `RecipeSetup.swift`,
  `app/Tests/RavineAppTests/RecipeCatalogTests.swift`
- the recipe tests of `engine/test/command_test.zig` (from `recipe_system`, line 4187, on)

**Shared, changed only on the lines named, one small commit per file:**

| File | This plan changes | Leave alone |
|---|---|---|
| `engine/src/command/parse.zig` | `RecipeArgs` (line 353): add `update`; `parseRecipe` (line 841): the `update` action and a `--yes` flag; the tests that switch over `What` only if a new variant forces it (none should: `.recipe` stays one variant) | Everything about `host`, `ssh_entries`, `computers` |
| `engine/src/command/failure.zig` | `RecipeFailure` (line 73): new cases, appended at the end of the enum, with their texts | Every other failure |
| `engine/src/command/help.zig` | `writeRecipeHelp` (called at line 125) | Every other help text |
| `plan/order.json` | The new ids of section 2, in stage `after-mvp`, next to `nix-under-recipes`, `recipe-format` and `claude-code-fetched-by-recipe` | Stage `later`, where the onboarding entries go |
| `app/Sources/RavineAppUI/Shell/NewComputerPanel.swift` | Only what a renamed `RecipeSummaryRow.Kind` case forces. No layout change | Hosts, SSH, everything else |
| `vm/image/guest-setup.sh` | Nothing. The `PATH` order is set by the recipe's own `/etc/profile.d/ravine-recipe.sh`, written from `nix.zig` | All of it |

Before editing a shared file: `git pull --rebase` (or read the orchestrator's current `main`),
edit, commit at once. Workers do not push (`AGENTS.md`).

The onboarding plan's step 3 reads `engine/src/recipes/helper_build.zig` as an example of a
pinned SSH session. It does not edit it. If step 6 below changes `SshDeliver`'s interface, say so
in the report.

## 4. Schemas

### The recipe

```toml
system = "ubuntu-26.04"

[packages]                  # key: a nixpkgs attribute (catalog.validAttr). value: "latest" or an exact version
zig_0_17 = "latest"
nodejs_26 = "latest"
lychee = "0.24.2"
omp = "latest"

[tools.claude]              # key: the tool's name, [a-z][a-z0-9-]{0,31}
version = "latest"          # or an exact version, in the form catalog.validAgentVersion takes today
url = "https://downloads.claude.ai/claude-code-releases/{version}/linux-{arch}/claude"
arch = { arm64 = "arm64", x86_64 = "x64" }     # what {arch} becomes; an architecture left out is not offered
latest = "https://downloads.claude.ai/claude-code-releases/latest"   # unverified: a page whose body is the version
# bin = "claude"            # the command it is installed as; default: the tool's name
# format = "binary"         # default. "tar.gz", "tar.xz" or "zip" need `member`
# member = "..."            # the one file taken out of an archive; may hold {version} and {arch}
# redirect_host = "..."     # the one other host the download may be answered from

[tools.agy]
version = "1.5.28"
url = "https://UNVERIFIED.example/antigravity-cli/{version}/agy-linux-{arch}.tar.gz"   # placeholder, see section 6
arch = { arm64 = "arm64", x86_64 = "x64" }
format = "tar.gz"
member = "agy"              # unverified

[computer]
cpus = 4
memory = "8G"
disk = "30G"

[rules]
allow = ["api.anthropic.com", "github.com"]
```

This is the Ravine-dev recipe: `zig_0_17`, `nodejs_26`, `lychee`, `omp` from nixpkgs, `claude`
and `agy` as tools. `omp` is taken to be free in nixpkgs (unverified; if it is unfree, it moves
to `[tools]`).

Reading rules, each a refusal that names its line (`toml.Reason`):

- `[agents]` is refused by name, with "write it under `[tools]`", the way `pieces` is today.
- A package value is `latest`, `*` or an exact version; `*` is written back as `latest` by
  `toml.writeCanonical`. The key is the attribute: `node = "22"` is refused when nixpkgs holds
  no `node` (at resolve, not at read).
- A tool with `version = "latest"` and no `latest` address is refused: nothing says where to
  look. A pinned tool needs none.
- `sha256` is not a key of a recipe any more. Checksums live in the lock.
- At most 16 tools (`limits.tools_max`, new).

### The lock (`lock_version` 2)

```json
{
  "lock_version": 2,
  "system": "ubuntu-26.04",
  "nix_version": "2.31.3",
  "nixpkgs": {
    "channel": "nixpkgs-unstable",
    "rev": "<40 hex>",
    "nar_hash": "sha256-<44 base64>"
  },
  "packages": [
    { "attr": "lychee", "asks": "0.24.2", "version": "0.24.2" },
    { "attr": "nodejs_26", "asks": "latest", "version": "26.1.0" }
  ],
  "tools": [
    {
      "name": "claude",
      "asks": "latest",
      "version": "2.1.345",
      "bin": "claude",
      "format": "binary",
      "arm64":  { "url": "https://downloads.claude.ai/claude-code-releases/2.1.345/linux-arm64/claude", "sha256": "<64 hex>" },
      "x86_64": { "url": "https://downloads.claude.ai/claude-code-releases/2.1.345/linux-x64/claude",   "sha256": "<64 hex>" }
    }
  ],
  "recipe_sha256": "<64 hex>",
  "content_hash": "<64 hex>"
}
```

Both architectures are resolved at `add`, so the lock made on an arm64 Mac builds on an x86_64
host (`buildOnHost` sends recipe and lock as today). Packages and tools are sorted by name, the
text is canonical, and `content_hash` is taken as today (`nix.lockAlloc`: domain line, the
recipe's canonical form, then the lock's other members) with domain `ravine recipe lock v2\n`.
It still names the cached disk (`store.CacheKey`).

**How a lock is held to its recipe** (`nix.verifyLock`, rewritten). Today the lock is made again
from the recipe and compared byte for byte, and "nothing else of a lock is ever trusted". A v2
lock holds facts the recipe does not (versions, checksums, the commit), so the rule becomes:

- Only four kinds of fact are read from a lock: the nixpkgs `rev` and `nar_hash`, each
  package's `version`, each tool's `version`, each tool's `sha256` per architecture. Each is
  held to its form before use.
- Everything else is made again from the recipe and those facts (attributes, `asks`, `bin`,
  `format`, every `url` from the recipe's template) and the result must be the lock's text,
  byte for byte. So a lock from another host cannot make a build fetch from an address, or
  install under a name, that the recipe does not write.
- An exact `asks` must equal `version`.

A `lock_version` 1 lock is refused as `recipe_lock_invalid`, with "add the recipe again". No
migration: the only registered recipes are polarzero's own.

## 5. Roadmap

Each step ends green on its own commands. Bugs found on the way are shown failing in a test
first (`AGENTS.md`).

### Step 0. Entries

- Write entries A to E with their notes, edit F, add the ids to `plan/order.json`.
- Show each to polarzero for a verdict. E is the one with a real open choice.
- Done when: `plan check` passes and the entries are taken. Steps 1 to 7 rest on A to D, step 8
  on E, steps 9 and 10 on F.

### Step 1. The recipe as text

`engine/src/recipes/catalog.zig`, `toml.zig`, `toml_test.zig`, `fixtures_test.zig`.

- `catalog.zig`: delete `Style`, `Family`, `families`, `resolvePackage`, `PackageProblem`,
  `Resolved`, `Agent`, `agent_count`, `agentUrl`, `codexMember`. Keep `System`, `Arch`,
  `validAttr`, `validSha256`, `latest`; rename `validAgentVersion` to `validToolVersion` and use
  it for exact package versions too (raise `version_max` to match). Add `validToolName`,
  `validUrlTemplate` and `expandUrl` (the invariants of section 5.1).
- `toml.zig`: `Package` becomes `{ attr, asks, line }`; `AgentPin` becomes `Tool`
  (`name, asks, url, latest, bin, format, member, redirect_host, arch_arm64, arch_x86_64,
  line`); `Recipe.agents()` becomes `Recipe.tools()`; `[tools.<name>]` as a table of its own
  and as an inline table, as `[agents.claude-code]` is read today; `Reason.unknown_agent`
  goes, `Reason.agents_section` and the tool reasons come.
- Check: `cd engine && zig build test-recipes` (the TOML fuzz target runs in it).

### Step 2. The lock

`engine/src/recipes/nix.zig`, `nix_test.zig`, `store.zig`, `store_test.zig`.

- Delete `default_nixpkgs_rev` and `Pin.pinned`. `Pin` gains `nar_hash`.
- New `nix.Resolved`: the four kinds of fact of section 4, as a bounded value.
  `lockAlloc(gpa, recipe, resolved)` writes v2; `verifyLock` follows the rule of section 4.
- `store.Registry.register` takes a `*const nix.Resolved` in place of a `*const nix.Pin`;
  `import` is unchanged in shape.
- A seam for resolving, like `builder.BuildRunner`: `recipes.Resolver` with one function,
  `resolve(recipe, previous: ?*const Resolved, what: all | one tool) -> Resolved`. Tests give a
  stand-in; no test needs a network.
- Check: `zig build test-recipes`. The registry tests on the simulated machine stopped at every
  call must still hold "a reader sees the old pair or the new pair".

### Step 3. The flake

`engine/src/recipes/nix.zig` (`writeFlake`, `writeAgent` becomes `writeTool`).

- `inputs.nixpkgs.url = "github:NixOS/nixpkgs/<rev>?narHash=<nar_hash>"` (unverified form, see
  section 6).
- One `writeTool` for every tool: `pkgs.fetchurl { url; hash; }` from the lock, then by format:
  `binary` installs `$src` as `$out/bin/<bin>`; an archive is unpacked in `$TMPDIR` and only
  `member` is installed, after `[ -f "$m" ] && [ ! -L "$m" ]`. No `switch` on a vendor.
- A tool with no entry for the architecture still writes a `throw`, as today.
- Check: `zig build test-recipes` (the flake's text for the Ravine-dev recipe is a fixture).

### Step 4. Build hosts and the plan

`engine/src/recipes/nix.zig` (`build_hosts`, `BuildHosts`, `buildHosts`, `isBuildHost`),
`preflight.zig`, `preflight_test.zig`, `builder.zig`, `builder_test.zig`.

- `nix.nix_hosts`, fixed: `cache.nixos.org`, `releases.nixos.org`, `github.com`,
  `codeload.github.com`, `api.github.com` (what `buildHosts` adds for every recipe today).
  `downloads.claude.ai` and `objects.githubusercontent.com` leave the Zig source.
- `BuildHosts` holds each host with who asks: `nix`, or a tool's name. Its bound is
  `nix_hosts.len + 3 * limits.tools_max`.
- `preflight.plan` adds, per tool: the host of `url`, of `latest`, and `redirect_host`. Each
  goes through `preflight.classifyHost`: loopback, private and address hosts are problems, as
  for `[rules] allow`.
- `PlannedAgent` becomes `PlannedTool`, with version and checksum from the lock when there is
  one. `writePlanText` and `writePlanJson` print, per build host, who asks for it.
- `builder.zig:457` asserts each launch host is one of the plan's, in place of
  `nix.isBuildHost`. The comment on `BuildLaunch.allow_hosts` follows.
- Check: `zig build test-recipes`.

### Step 5. `recipe add` with your yes

`engine/src/command/recipe.zig`, shared: `parse.zig`, `failure.zig`, `help.zig`;
`engine/test/command_test.zig`.

- Observed: `recipe add` asks nothing today. It prints the plan and registers
  (`recipe.zig:110-147`). With tools naming their own hosts, a yes is needed: on a terminal,
  `add` prints the plan and asks; without one it needs `--yes`. The app's dialog is its own
  yes.
- `add` resolves through the `Resolver` of step 2, then registers recipe and lock together.
  Adding again keeps every fact of the old lock whose line did not change (`previous`).
- `ravine recipe add <name> <file.toml> --lock <lock.json>` registers a lock that came with the
  recipe, checked by `verifyLock`, without resolving. This is what a test without a network
  uses, and what `recipe-source-in-repository` will need.
- New `RecipeFailure` cases, appended: `recipe_unfree_package`, `recipe_pin_unsatisfied`,
  `recipe_resolve_failed`, `recipe_not_approved`.
- Check: `zig build test-command`, `zig build test-recipes`.

### Step 6. The real resolver

`engine/src/recipes/` (new `resolve.zig`, `resolve_test.zig`), `helper_build.zig`, `nix.zig`.

Resolving needs Nix (a package's version, whether it is unfree) and downloads from addresses a
recipe wrote, so it runs where a build runs: in a blank computer with no secret, reaching only
the plan's build hosts, never on the host. One mechanism, the build's.

- `nix.writeResolveScript`: installs Nix as the build script does; reads the newest
  `nixpkgs-unstable` commit and its `narHash`; evaluates, for both architectures, each
  attribute's `version` and `meta.unfree`; reads each `latest` address; downloads each tool for
  each architecture and takes its SHA-256; writes `/var/lib/ravine/recipe/resolved.json`; powers
  off. The exact Nix commands are unverified (section 6).
- The host reads `resolved.json` from the disk as ext4, from outside, as `builder.checkDisk`
  reads the marker. `checkDisk` only asks whether a file is there (`holdsFile`): reading a small
  file's content is new there, bounded.
- What the resolve computer says is not trusted: every fact is held to its form, a `latest`
  body must be one version and nothing else (trailing newline allowed), an unfree package or an
  unmet pin is a refusal naming the line, and the result is shown for a yes before it is a
  lock. A checksum first seen at resolve is trust on first use; the plan says so on that line.
- The resolve computer's disk is thrown away. (A later saving, not now: keep it as the build's
  start, since Nix is already installed.)
- Check: `zig build test-recipes` with a stand-in computer, as `builder_test.zig` does.

### Step 7. `ravine recipe update`

`engine/src/command/recipe.zig`, shared: `parse.zig` (`RecipeArgs.update: struct { name, tool:
?[]const u8 }`), `help.zig`.

- `ravine recipe update <recipe>`: nixpkgs and every `latest` line. `ravine recipe update
  <recipe> <tool>`: that tool only; nixpkgs and the others keep their facts.
- Prints old beside new, asks (or `--yes`), then `store.Registry` puts recipe and new lock in
  place in one step. A refusal leaves the old lock.
- The old cached disk stays until the recipe is removed: computers made from it are copies and
  do not depend on it.
- `ravine recipe list` and `show` say the commit, and for each computer-facing line the exact
  version.
- Check: `zig build test-command`; scenario `lock-moves-only-on-update`.

### Step 8. `~/.local/bin` first (entry E)

`engine/src/recipes/nix.zig` (`writeBuildScript`), `nix_test.zig`.

- Today the script writes `export PATH="/nix/var/nix/profiles/ravine/bin:$PATH"` into
  `/etc/profile.d/ravine-recipe.sh` (`nix.zig:536`), so the recipe's programs come first.
- Write `export PATH="$HOME/.local/bin:/nix/var/nix/profiles/ravine/bin:$PATH"`. The folder
  need not exist: a tool's updater makes it later, and it then wins at the next shell.
- Shells that are not login shells: the base image sets `BASH_ENV=/etc/profile.d/ravine.sh`
  (`vm/image/guest-setup.sh:1158`), a file this plan does not own. Whether the recipe's script
  is read there too is unverified; step 10 checks `ravine-run` and a plain `ssh host command`.
- Check: `zig build test-recipes` (script text). Live order of `PATH`: step 10.

### Step 9. The app reads the v2 lock

`app/Sources/RavineAppCore/RecipeCatalog.swift`, `RecipeCatalogTests.swift`; shared:
`NewComputerPanel.swift` only if a rename forces it.

- `RecipeCatalog.Lock` (private, line 142) decodes `nix_version`, `nixpkgs_rev`, `packages`
  and `agents` by name and version. v2: `nixpkgs.rev`, `packages[].attr`, `tools[]`.
- `RecipeEntry.agents` becomes `tools`; `RecipeSummaryRow.Kind.agents` becomes `.tools`, titled
  "Tools". A v1 lock reads as no recipe, which `recipes()` already leaves out.
- No new screen. Showing the build hosts and an Update button in the app is a design question
  for the workbench (`guides/interface.md`), not part of this plan.
- Check, Mac only: `(cd app && swift test --filter RavineAppTests)`. Needs the engine's library
  first (`app/README.md`).

### Step 10. Live, on a Mac and on devbox

Mac and KVM only. Each result goes into the notes of the entry it is evidence for.

1. `ravine recipe add ravine-dev ravine-dev.toml`: time and build hosts of the resolve; the lock
   it writes.
2. `ravine recipe build ravine-dev`, then `--host devbox`: cold build time, final `/nix`, whether
   `omp` and `zig_0_17` come from `cache.nixos.org` or are compiled.
3. `ravine computers setup dev limited --recipe ravine-dev`: in the computer, `command -v` for
   each of the six; `echo $PATH` in a login shell, in `ssh dev 'echo $PATH'`, and through
   `ravine-run`.
4. In the computer: put a newer `claude` in `~/.local/bin`; a new shell runs it.
5. Change one byte of a tool's `sha256` in a copy of the lock: `add --lock` refuses. Point a tool
   at a host not in the plan through a redirect: the build fails at the fetch, no disk is kept.
6. `ravine recipe update ravine-dev claude`: only `claude` moves; the first computer is
   unchanged, a second one has the new version.

### 5.1 What holds for any `[tools]` address

Checked when the recipe is read (step 1), again when a lock is verified, and enforced by the
build computer's network:

| Invariant | Where it is kept |
|---|---|
| `https://` only. No user, password, port, query or fragment | `catalog.validUrlTemplate` |
| The host is a public DNS name: `toml.validHost`, then `preflight.classifyHost` refuses loopback, private names and addresses | `toml.zig`, `preflight.zig` |
| The path holds only `A-Z a-z 0-9 . _ ~ + - /` and the placeholders `{version}` and `{arch}`; no `..` segment; at most 256 bytes expanded | `catalog.validUrlTemplate`, `expandUrl` |
| `{version}` is a `validToolVersion`; `{arch}` values hold only `a-z 0-9 _ -` | `catalog.zig` |
| So no address, name or member holds `"`, `$`, `\`, `'` or a space: nothing needs escaping in the flake or the script, the rule `writeAttr` already relies on. `writeBuildScript`'s `FlakeEndsScript` check stays | `nix.zig` |
| A redirect is followed only to the tool's own host or its one `redirect_host`. Any other host is not in the launch's `allow_hosts`, so the connection is refused and the build fails | `builder.BuildLaunch.allow_hosts`, the helper's network rules |
| The bytes are a fixed-output fetch held to the lock's SHA-256 before anything reads them | `pkgs.fetchurl` in the flake |
| From an archive, one named file is installed, mode 0755, and it must be a regular file, not a link. `member` is relative, with no `..`. Nothing from the archive is run during the build | `nix.writeTool` |
| No tool runs at build or at first start. It runs when you or an agent run it, in a computer whose rules and secrets are that computer's | the contract, rule 1 |
| The build and the resolve computers hold no secret and nothing of your device | `builder.BuildLaunch` has no member for one |
| A lock cannot add an address, a host, a name or a member: those are made again from the recipe | `nix.verifyLock` |

What this does not give: it does not say the vendor's program is safe to run. The plan shows
its name, address and checksum; the yes is yours (`recipe-audit`).

## 6. Not verified

Read from the code at `2f655fa8b`, and true of it: every path and symbol cited above;
`recipe add` asks for no yes; the profile comes before `$PATH` in the recipe's profile script;
`verifyLock` re-derives the whole lock; `BuildHosts` is bounded by the fixed list; the app
decodes the v1 lock's member names.

Not run, measured or looked up for this page. Nothing below is a fact yet:

| Claim | Why it matters | Settled by |
|---|---|---|
| `zig_0_17`, `nodejs_26`, `lychee` 0.24.2 and `omp` are on `nixpkgs-unstable` | The example recipe. Taken from a note of 11 December in the onboarding plan's earlier text, not checked again | Step 10.1 |
| `omp` is free in nixpkgs, and is served by `cache.nixos.org` rather than compiled | If unfree it must be a tool; if compiled, the cold build time changes a lot | Step 10.2 |
| A live build from `nixpkgs-unstable` fits the tripwire measured on 10 December (under 5 minutes, under 6 GiB) | That measurement used six other packages at the June commit | Step 10.2 |
| The Antigravity CLI's download address, archive format and member name | The `agy` lines of the example are placeholders, not the vendor's | Look up the vendor's install script, then step 10.1 |
| `https://downloads.claude.ai/claude-code-releases/latest` answers with a bare version | The `latest` line of `claude` | One `curl` |
| GitHub answers a release download from `objects.githubusercontent.com` | `nix.zig:124-127` already calls it unverified; it may be another host, which is why `redirect_host` is declared per tool | One `curl -sIL` |
| How the newest `nixpkgs-unstable` commit and its `narHash` are read inside the resolve computer, using only the fixed Nix hosts | Step 6. `nix flake metadata --json github:NixOS/nixpkgs/nixpkgs-unstable` is the guess | Step 10.1 |
| `github:NixOS/nixpkgs/<rev>?narHash=…` is accepted with `--pure-eval --no-write-lock-file` on Nix 2.31.3 | Step 3 | Step 10.2 |
| Reading `meta.unfree` for an attribute evaluates without `allowUnfree` | Rule 4's refusal by name. If it throws, the refusal is read from the throw instead | Step 10.1 |
| Nix's build sandbox is on in the build computer (Nix run as root, `build-users-group =` empty) | Whether the unpack of an archive runs without network. The fetch is hash-checked either way | Step 10.2, `nix show-config` |
| A vendor's dynamically linked program installed in the Nix store runs on the Ubuntu base | `recipe-shape` says downloaded programs run as on any Linux; not tried from a store path | Step 10.3 |
| `/etc/profile.d/ravine-recipe.sh` is read by shells that are not login shells | Step 8 | Step 10.3 |
| The time and disk a resolve costs (a second computer start, Nix installed twice) | Whether keeping the resolve disk for the build is worth doing | Step 10.1 |
| Option B of entry E (switching a running computer's profile) works at all | Only described, never tried. Not to be built from this page | Its own entry, later |
| The Swift change of step 9 compiles | A Linux session cannot build the app | `swift test` on the Mac |
| No TLA+ model is needed | The cache protocol is unchanged (`RecipeBuildCache.tla`). The lock's replace-in-one-step is `store.Registry`'s existing one. If `update` and a build of the same recipe can interleave in a new way, read `guides/protocol-models.md` first | Step 7 review |
