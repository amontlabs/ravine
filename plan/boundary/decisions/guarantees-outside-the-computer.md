# Where is what Ravine guarantees done

## The choice

An agent's part, 22 November 2026. A rule says main never reaches paste.rs. An agent in main uses
sudo to stop the part of Ravine that runs inside main, changes Claude Code's own settings, and tries
paste.rs.

The options:

- Only what Ravine keeps from outside (recommended). The connection is still denied and the attempt is
  still in the record, because both are done outside main. What comes from inside main, such as
  which process made the attempt, is shown as unverified and promised nothing. Each promise an agent
  with root could break is tested with a hostile program before Ravine makes it. It costs the promises
  Ravine could make if agents behaved: which process or which agent did something is never one of
  them.
- Also what holds while the agent does not fight it. Ravine also promises what its parts inside the
  computer keep, and what the agent program's own settings keep. It costs the promise itself, since
  an agent with sudo breaks it with one command, at the moment it matters.

Recommended: only what Ravine keeps from outside. The agent is treated as hostile and has sudo, so it
can break anything Ravine keeps inside the computer.
