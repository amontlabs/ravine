# What reads the commits fetched from a computer before Git on your Mac uses them

## The choice

An agent's part, 14 December 2026. A fork has finished a fix, and you run
`git fetch ravine-fork-3` in `~/code/app` on your Mac, the fetch `what-a-fork-is-given` proposes.
The other end of that fetch is `git upload-pack` in the fork, a program the agent can replace. It
chooses every byte of the pack your Git reads and the name of every branch. Git has had bugs there
that run code or write outside `.git`: a tree with an entry named `.git`, a `.gitmodules` whose URL
starts with a dash, a branch name with a newline in it. Your Git also runs as you, with your
`~/.gitconfig`, your credential helper and your hooks.

`tasks-with-a-receipt` already keeps Git on the Mac away from a computer's `.git` folder. This is
the other crossing, where only objects travel.

The options:

- **A scratch repository first (recommended).** Ravine runs the fetch itself into an empty
  repository, with `GIT_CONFIG_NOSYSTEM=1`, no global configuration, and `-c` settings that switch
  off `core.fsmonitor`, hooks, credential and SSH helpers, LFS, submodule recursion and every
  transport but the one in use. `git index-pack --strict --fsck-objects` reads the pack, under a
  size limit and a time limit. Ravine checks each branch name. Your repository then takes the
  objects from the scratch one, and `git update-ref --stdin -z` moves the branches in one
  transaction that is aborted on the first error. It costs a second copy of the pack while it is
  checked, and a fetch that goes through a `ravine` command, since a plain `git fetch` typed by you
  skips the check.
- **Your Git fetches directly, with `fetch.fsckObjects` set.** It costs the settings: the fetch
  runs with whatever your configuration holds, and the check is one option that a line in
  `~/.gitconfig` turns off.
- **Ravine's own reader of Git's format**, as for a task's commit (`task-gets-one-commit`). No Git
  program touches the bytes. It costs a full reader of packs, deltas included, to write and fuzz.

Recommended: a scratch repository first. It uses Git's own strict check and takes away what that
check does not cover, the programs a fetch can start.

## Notes

An agent's part, 14 December 2026.

- **What the check does not say.** The objects are well formed. The code in them is still code an
  agent wrote: a `Makefile`, a `package.json` script or a `.gitattributes` in the branch acts when
  you build or check it out with filters of your own. You read the diff before you run it.
- **Confinement of the checking process** (its own account, no network) is part of hardening, as
  `when-security-hardening-comes` orders it; on a Linux server, `helper-confined-on-a-linux-server`
  is the same question for the helper.
- **The same holds for a parent computer** that pulls a fork's commits: there the Git that reads
  them is inside a computer, and no Git of yours is involved.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) admits a guest's Git bundle this way in `sandbox/export/admit_bundle.py`. Its
  settings list is the starting point; none of it was run here.
