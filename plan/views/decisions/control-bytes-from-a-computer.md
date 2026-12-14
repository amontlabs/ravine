# What Ravine does with terminal control bytes a computer chose

## The choice

An agent's part, 14 December 2026. An agent in a fork creates a file whose name ends with the bytes
`ESC ] 52 ; c ; <base64> BEL`. You run `ravine record query` in your terminal, and the name is printed with
its line. If the bytes reach the terminal as they are, they are a command to it: in a terminal app
that allows it, this one writes your clipboard, so the next thing you paste into a shell is a line
the agent chose. Others move the
cursor up and write over the lines above, so a denied request reads as allowed, or rename the
window.

`ravine record query` already escapes these bytes; its test is in `ravine-command`. The console
log has them removed (`computers-linux-main-on-a-mac`). No decision says it for every place, so
the next command that prints a name from a computer has nothing to follow.

The options:

- **Escaped everywhere Ravine prints, passed in a session you open (recommended).** One function
  writes any text a computer chose, in the command and in the app, and shows a control byte as
  `\x1b`. A test feeds every such output the case above. A session over SSH is left alone. It costs
  colour in the output of a command Ravine ran inside for you, which prints as escapes unless you
  ask for the raw bytes.
- **Escaped where a test asks for it**, as today. It costs the next place nobody thought of.
- **A terminal of Ravine's own for sessions too**, which refuses the sequences that write the
  clipboard, answer back into your input or rename the window. It costs the terminal app you
  already use, which `terminal-from-a-run` and `computer-reached-over-ssh` chose to keep.

Recommended: escaped everywhere Ravine prints, passed in a session you open.

## Notes

An agent's part, 14 December 2026.

- **What a session leaves open.** In `ssh main`, the agent's programs write to your terminal app
  directly, and Ravine is not between them. Terminal apps differ: some let a program write the
  clipboard by default, others ask. Ravine's own marks do not depend on it, since it sets the
  window's title and tint from the Mac side before attaching
  (`agent-programs-terminal-from-a-run`).
- **JSON output.** `--json` escapes control bytes by the format's own rules, so it is already
  covered.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) escapes terminal control bytes in the output of commands its launcher runs in the
  guest, and lists the terminal session as a channel it leaves to the operator's terminal.
