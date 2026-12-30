# Ravine

Ravine is an open-source app and CLI for running AI agents inside reproducible computers you can rewind, fork and share across your Mac and your own Linux servers. Instead of trusting an agent's word, Ravine records disk writes and network traffic from outside the virtual machine so you and your team can verify what happened and run isolated extensions on top.

This page defines the **intended product** and is owned by the project owner. Any change to what Ravine does for users goes through this page first. For what is actually built today, how to try it and the current roadmap, see [`docs/`](../docs/). For the engineering contract ledger that binds agents (settled decisions, checked properties and scenario tests), see [`plan/README.md`](README.md).

## The problem

Running AI agents directly on your machine encourages bad habits. You get bombarded with approval prompts, stop reading them, and eventually turn on full access while hoping nothing breaks. In Anthropic's [Claude Code study](https://claude.com/blog/auto-mode-default-in-claude-code) of 1,053 testers, human review caught only **13.6%** of planted dangerous commands, and Anthropic's auto-mode classifier still missed **11%**.

Prompt instructions rely on self-policing. Classifiers guess what to allow and can still be tricked. Same-machine hooks, allowlists, logs and keys live inside the system the agent controls, where it can read, alter or bypass them. Host-process tools enforce kernel rules outside the agent, and some inject credentials or roll back a project folder, yet the agent still shares your kernel, ports and local databases with you and with every other agent, rules still have to list which of your files and commands it may use, and rolling back a folder leaves installed packages and system configuration behind. Plain VM tools isolate a shell, yet they still leave keys on disk or leave you trusting an agent's summary of its work and give teams no way to share the burden of auditing what happened.

| | Probabilistic (guesses) | Deterministic (rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt instructions, agent summaries | Same-machine hooks, local allowlists, repo-local checks |
| **Outside** (agent cannot read or alter) | External classifiers watching logs | **Ravine**: isolated computers with deterministic rules and an outside record |

## Who it is for

Solo developers, open-source maintainers and small teams who want to give AI agents real shell access and credentials without running a dedicated security team or handing their machines over to a vendor cloud.

## The base layer and what sits on top

Isolated virtual machines, off-computer secrets and outside network rules form the base layer. They let an agent run inside a computer with full access (`sudo`, packages, local databases, build tools, browsers) and every approval prompt turned off, while keeping your host files, host ports and local network out of reach. Nothing of yours is inside a computer unless you put it there, so the only rules you write are for what crosses the boundary, regardless of which command or script sends the request.

The product sits on top of that base:

- **Solo daily work:** Spin up a Linux (and later macOS) computer from a plain-text recipe, connect your usual terminal, editor or coding agent over SSH, let it work without approval prompts, fork the whole machine for parallel or risky tries (each with its own ports, local databases and display so runs never collide), rewind the entire computer when something breaks, and push a branch or open a PR under your boundary rules.
- **Across your own machines:** Manage computers on your Mac and on your own Linux servers from the same app, on macOS, on Linux or in your browser, and the `ravine` CLI, using the same rules, secrets and outside record with no vendor cloud in between.
- **Teams and reviews:** Share plain-text recipes so everyone starts from the same environment, share whole-computer checkpoints or forks, and export outside-recorded receipts showing what actually ran and changed on disk and over the network.
- **Extensions on top of the record:** Ravine puts only the core primitives into the engine and leaves domain checks and guardrails to extensions that anyone can write and share (e.g. spend budgets, package-age checks, prompt-injection guards, claim-vs-reality audits or dry-running deploys in an offline fork). Because extensions can never widen access beyond what you confirmed at install or erase state, you can inspect and run someone else's extension without trusting it.

## Core building blocks

### Computers
Peer virtual machines managed from one app and CLI across your Mac and your own Linux servers. Every computer has full access inside and zero access to your host files, host ports or local network unless you open an explicit channel. A fork is a peer computer with the same status and controls as the computer it came from.

### Outside record and receipts
Ravine logs disk writes and network calls (including model calls on the wire) from outside the virtual machine as untamperable, hash-chained facts. It also collects process and command context from inside to help explain what happened, kept strictly separate and marked unverified since anything inside can be altered or spoofed.

A receipt compares two checkpoints on a computer (or across a fork) and packages the outside-recorded facts, file changes and gaps so you, a teammate or another tool can verify what changed on disk and over the network without relying on the agent's summary. Restoring a checkpoint leaves the outside record intact, so you can rewind a broken attempt and still investigate what happened.

### Rules and off-computer secrets
Network modes (`open`, `limited`, `closed`) and boundary rules (`allow`, `hold`, `deny`, where deny beats hold and hold beats allow) run outside the computer. A held call pauses at the boundary until you approve or deny it, or until its hold window times out and denies the call while keeping the ask open.

Secrets stay on the host. Inside the computer, the agent sees only a placeholder token. When the computer calls a permitted host whose traffic Ravine reads, Ravine swaps in the real secret on the wire and scrubs it from replies before they enter the VM.

### Checkpoints, rewind and forks
Copy-on-write checkpoints capture the entire virtual disk, covering files, system packages, config edits and local databases that Git leaves out. Rewind any time when an attempt goes wrong, or fork a checkpoint into a parallel computer with its own scoped network rules and secrets.

### Extensions
Ravine supports two tiers of extensions on top of the same manifest format:

1. **Declarative extensions:** Plain readable manifests that bundle host presets, boundary rules, protocol reading maps and record panels with zero code execution.
2. **Executable extensions:** Extensions that run code (e.g. classifiers, audits, spend guards or offline fork checks) run inside their own isolated virtual machine. Before install, Ravine shows every rule, trigger, tool and network path the extension requests, and lets you replay it against past local records before turning it on.

## Trust model

Ravine separates what it observed itself from everything less certain:

- **Fact:** Observed directly outside the virtual machine (disk writes, network calls, boundary actions). Exact rules match facts and can allow, hold or deny requests.
- **Report:** Sent from inside the computer (such as process launches). Always marked unverified.
- **Opinion:** A judgment from a classifier or a person about the record (such as matching a report to a fact, or flagging a mismatch). Stored apart from the record.

What Ravine does automatically depends on how certain the input is. Only a fact or your explicit action can grant access. A precaution triggered by an unverified report or a classifier opinion can only protect (e.g. hold a request, take a checkpoint, pause a computer or alert you) and can never widen access beyond what you confirmed or destroy state.

## What Ravine does not do

- **No vendor cloud:** Your computers, secrets and records stay on your Mac and your own Linux servers.
- **No silent host sharing:** Repositories are cloned inside your computer or copied in once explicitly, never silently mounted from your Mac into an untrusted computer.
- **No inside-the-VM security promises:** Ravine assumes an agent with `root` inside a computer can tamper with anything inside that computer. Every rule, secret and fact lives outside.
- **No domain policy baked into core:** Budgets, provider presets, package rules and audits live as inspectable extensions, not hidden logic inside the engine.

## Where everything else lives

- **What works today, walkthroughs, screenshots and roadmap:** [`docs/`](../docs/) (the main developer-facing guide to the real built app and CLI).
- **Engineering contracts for agents:** [`plan/`](README.md) (settled technical decisions, checked properties, scenario contracts and verification links enforced by `plan check`).
- **Writing and voice standards:** [`guides/writing.md`](../guides/writing.md).
