# What keeps a Linux computer answering when it is full

## The choice

An agent's part, 14 December 2026. An agent in a fork with 8 GB runs a test suite that starts 16
workers of 700 MB each. The computer has no swap, as Ubuntu's image ships. When memory runs out,
the kernel frees the only pages it can drop: the code of running programs, read again from disk
each time it is needed. Every program then spends its time reading its own code back. The terminal
you opened stops echoing, `ssh` times out, and nothing is killed, because the kernel still finds a
page to free each time. The second case is a script that calls itself in a loop: the process table
fills, and neither `sshd` nor the probe can start a process.

`low-memory` says that inside a computer "the system inside handles it as on any machine". On any
machine with no swap, that is the freeze above.

The options:

- **Both settings, as defaults (recommended).** Ravine's kernel is built with the multi-generation
  LRU, and the computer's boot switches it on with `min_ttl_ms` at 1000: a page used in the last
  second is never dropped, and when that cannot hold, the kernel's out-of-memory killer ends the
  largest process. In the case above one worker dies with an error the agent can read, and your
  terminal still answers. The second setting is one control group for everything started over SSH
  or by an agent program, with a `pids.max` under the kernel's own limit. It costs a build that
  could have finished slowly and now loses a process, and one more thing Ravine sets in a system
  that is otherwise Ubuntu's.
- **Add swap.** The computer slows down and does not freeze as early. It costs disk for each
  computer, writes that every checkpoint then carries, and the freeze is later, not gone.
- **Leave it to the system inside**, as `low-memory` says today. It costs the two cases above, each
  ended by a restore or a stop from outside.

Recommended: both settings. A process that ends with an error is something an agent can act on,
and a frozen computer is not.

## Notes

An agent's part, 14 December 2026.

- **Not a limit on the agent.** `full-access-inside` gives agents `sudo`, so an agent can switch
  either setting off, or end `sshd` itself. Nothing Ravine promises rests on them
  (`holds-when-known`). They are for the runaway build and the test that forks, and what Ravine
  does from outside (stop, pause, restore a checkpoint) never needs the computer to answer.
- **The reserve.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14 December
  2026) keeps a quarter of the process table out of the workload's group, and uses the same
  `min_ttl_ms`. Neither number was measured in a Ravine computer; both are to check on the real
  thing, with the case above as the test.
- **Linux computers only.** A macOS computer has its own memory compression and swap.
- **With `low-memory`.** That decision is about the Mac running short and which computer Ravine
  pauses. This one is about a computer that has used what it was given. If both are taken,
  `low-memory`'s last sentence should point here.
