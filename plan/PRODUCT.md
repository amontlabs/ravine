# Ravine

What Ravine is for, and what holds in every part of it. The parts are listed in
[`parts.json`](parts.json); each has its own page. This page names statements and decisions by id
and does not repeat them: `plan show <id>` gives each one.

## Thesis

Agents are inherently non-deterministic, yet most agent tooling treats them like semi-trusted
teammates: it interrupts every step for approval, runs uncertain classifiers inside the user's
laptop to police the agent live, or trusts hooks and logs that live inside the same environment the
agent controls. Stacking probabilistic guesses on top of a probabilistic agent yields unpredictable
behavior; placing deterministic hooks inside the guest still leaves them within reach of an agent
with full access. Neither gives ground truth or a boundary that holds.

| | Probabilistic (guesses) | Deterministic (rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt rules, agent self-summaries | In-guest hooks, local command allowlists, repo-local tests, linters and CI configs |
| **Outside** (agent cannot reach or alter) | External LLM classifiers watching logs | **Ravine**: isolated computers with untamperable, deterministic primitives outside |

Ravine treats agents as untrusted tools and separates full autonomy inside from deterministic
control outside. Agents get full access inside isolated macOS and Linux computers
(`full-access-inside`, `computers-are-peers`), while Ravine controls the network and virtual disk
boundary from outside the VM where nothing inside can read or alter it (`one-position`). From that
position, Ravine exposes composable primitives: isolated computers, an outside record that separates
facts from inside reports and opinions, boundary rules, off-computer secrets, and copy-on-write
checkpoints and forks (`record`, `boundary`, `the-shape`).

## Positioning

Ravine is an open-source app and CLI that manages AI agents in isolated computers across Macs and Linux servers, built around an outside record of disk and network activity and isolated extensions.

Isolated VMs, outside network rules and off-computer secrets are the base layer that lets agents run with full autonomy inside. What sets Ravine apart sits on top of that base:

- **Reproducible computers, forks and receipts across machines and teams.** Agents run inside peer computers built from plain-text recipes (`computers-are-peers`, `full-access-inside`, `where-computers-run`). Whole-computer checkpoints and forks let you branch, share or rewind files, packages and databases together, and the outside record exports verifiable receipts separating observed facts from guest reports and opinions (`one-position`, `facts-before-reports`).
- **Build anything on top as an isolated extension.** Ravine's core contains only mechanisms and no domain policy (`mechanism-or-use`, `mechanism-not-use`). Declarative extensions add rules, protocol reading maps and panels with zero code execution; executable extensions run in their own isolated computers on top of the record, boundary holds and disposable offline check forks. Because extensions can never loosen rules or erase state (`less-sure-less-power`, `grant-needs-a-fact-or-you`, `precaution-grants-nothing`), anyone can inspect and run someone else's budgets, audits, prompt-injection guards or deploy checks without trusting it.
- **Checked properties around non-deterministic agents.** Deterministic rules match facts at the boundary, while Ravine's own state machine is a pure deterministic core tested under fault simulation.

## For

The first users are the owner on a Mac and small teams or individual developers giving AI agents
real credentials without a security team (`who-ravine-is-for`). The MVP starts with a Linux computer
on the Mac, one settled engine API driving the Swift Mac app and the `ravine` command, boundary
secret placeholders, the outside record, disk checkpoints and forks, model calls at the boundary,
and receipts with copy and export (`mvp-scope`). Where computers run beyond the user's first machine:
`where-computers-run`. The sentence for the home page: `one-sentence`. What Ravine cannot see from
outside is still to decide: `what-ravine-cannot-see`.

## Why it is so

- **The agent is treated as hostile** (`security-framing`). Inside its computer:
  `full-access-inside`. All computers are peers (`computers-are-peers`). Where limits are set:
  `where-limits-are-set`, `boundary`.
- Whatever would give a computer more than it has: `what-an-agent-inside-may-do`.
- **The record is the core of the product** (`the-shape`, `facts-before-reports`). Ravine tells apart
  what it saw, what it was told and what is only an opinion (`fact`, `report`, `opinion`).
- **What Ravine does by itself depends on how sure it is** (`less-sure-less-power`). Only a fact or
  you can grant (`grant-needs-a-fact-or-you`), and a precaution can only protect
  (`precaution-grants-nothing`).
- **The core holds the mechanism, and a use of it is an extension** (`mechanism-or-use`,
  `mechanism-not-use`). Spend and budgets ship with Ravine as an extension
  (`spend-and-budgets-ship-as-an-extension`). Which others do is still to decide
  (`what-ships-with-ravine`, `first-extensions-that-ship`).
- **Each thing is done in the most reliable way that can do it**, a rule wherever a rule can do it
  (`which-way-first`, still to decide).
- **Every addition answers the same questions** (`questions-for-an-addition`): what kind each of
  its actions is (`kind-before-design`), what triggers it, and what its bad paths are
  (`bad-paths-principle`, still to decide).
- **Boundary testing and outside audit:** `when-security-hardening-comes`.

What Ravine is not: `what-ravine-is-not`. What it does not build is still to decide:
`what-ravine-does-not-build`.

## Two examples

You let an agent run inside a computer with every approval off. It ends its turn with "All tests
pass." Ravine read the model calls at the boundary and compared the disk between checkpoints. The
receipt shows the failing test command and the files that actually changed beside the agent's own
words, and the `ravine` command prints the same record as JSON lines for you, another agent or an
extension to read.

You want an agent to try a tool you do not trust yet. You fork your computer from a checkpoint
(`computers-are-peers`, `git-words`), where the agent has `sudo` and nothing asks for approval
(`full-access-inside`). Checkpoints are taken on their own (`the-shape`). If the try goes wrong,
you restore a checkpoint, or you drop the fork and it waits in the bin (`git-words`,
`drop-and-bin`).
