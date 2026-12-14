# Every reader of a computer's bytes, listed

## The choice

An agent's part, 14 December 2026. `fuzz-untrusted-parsers` says "every parser of bytes a computer
controls is fuzzed". A later feature adds a reader: the helper starts parsing the names in a
WebSocket upgrade so that a rule can match them. Its author writes tests and no fuzz target.
Nothing fails, because nothing knows the full set of readers. The word "every" holds only as long
as each author remembers it.

One row of the list, for the report ring:

| Bytes | First reader | Runs as | A bug there reaches | Fuzzed by |
| --- | --- | --- | --- | --- |
| Records the probe writes to the report ring | the ring reader in the helper | the helper of that computer | that computer's secrets and boundary | the ring reader's fuzz test |

The options:

- **A list that a check holds to the source (recommended).** The list is a data file. The check
  finds the calls that bring a computer's bytes into code outside it (a read of the ring, of a
  socket of the boundary, of the disk image) and refuses one that no row names. A row without a
  fuzz test is refused too. It costs the check itself, which has to know those calls, and a row to
  write with each new reader.
- **A page written by hand.** It costs the case above: the page is right on the day it is
  written.
- **No list.** Reviewers find readers by reading the code, as today.

Recommended: the checked list. It turns a sentence that agents took into something a build can
refuse.

## Notes

An agent's part, 14 December 2026.

- **What an auditor reads first.** The column "a bug there reaches" is where an outside audit
  starts, since it ranks the readers by what they hold. `pages-for-an-outside-audit` builds on this
  list.
- **Readers Ravine does not write** have rows too: libkrun's virtio devices, gvproxy, `sshd` on the
  Mac side of a session, Git in a fetch (`commits-checked-before-your-git`). Their row names the
  pinned version in place of a fuzz test, and `versions-above-known-fixes` watches that version.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) generates such a table, "Guest-byte channels", in
  `docs/security-threat-model.md`, and its source check refuses a file that gains a read of guest
  bytes outside the declared owners.
