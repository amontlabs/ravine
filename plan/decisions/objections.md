# Objections to expect

## The choice

An agent's part, 22 November 2026. Ravine is posted on Hacker News, and the first reply is "A virtual
machine per agent is too heavy."

The options:

- Seven prepared answers (recommended). Each objection gets one or two factual sentences, the same
  on the site, from you and from agents. Here: one main holds all your agents, and a fork is for the
  exception. It costs upkeep: each answer is a claim about Ravine or about others, and has to be
  checked again when either changes.
- No prepared answers. Each objection is answered as it comes. It costs answers that differ from one
  place to the next, and the weak ones are found in public.

Recommended: the seven answers. The objections are known from the research, and a short true answer
is better found now than under a post.

## Notes

Proposed in the design record:

| Objection | Answer |
|---|---|
| "I run agents with every check off and take backups." | A backup returns files. It does not show what was sent out, what was spent, or what was done elsewhere. |
| "A virtual machine per agent is too heavy." | One main holds all your agents. A fork is for the exception. |
| "I can build this myself." | Some do, repeatedly. Ravine is one command, and the parts they do not build: the record, and going back for the whole machine. |
| "Session timelines already exist." | Those are an agent program's view of itself. Ravine's is the computer's view, under any program. |
| "Watching agents is easy to do yourself." | For logs, yes. Not for the disk, the network and the past of a whole machine. |
| "The built-in sandbox of my agent program is enough." | Its rules live next to the agent, and the agent gets around them. |
| "Sandbox products already exist." | They give a boundary. They do not say what happened inside or take you back. |

The answer of this decision is worded by whoever wrote the plan: the design record has only the
table.

## Checked against the market, 24 November 2026

An agent's part. Agents read about 70 products for agents from their own pages. Two answers were
reworded to stay true:

- "Sandbox products already exist." The old answer said they do not take you back. Several
  restore or fork a machine, and one takes disk checkpoints on its own. None found records what
  happened inside from outside the machine, and none found enforces a budget on model spend for any
  agent program. The answer now says that they do not stop what the agent spends.
- "The built-in sandbox of my agent program is enough." A public case of March 2026 backs the
  answer: an agent got past a deny rule on `npx` by calling it through `/proc/self/root`, and when
  the sandbox stopped that, it asked for approval to run outside the sandbox.

## Checked against Docker Sandboxes, 2 December 2026

An agent's part, from `research/2026-12-02-docker-sandboxes-comparison`. Docker Sandboxes (`sbx`)
now ships local Linux microVMs with host-side network policies (including Layer-7 HTTP method and
path rules), held network approvals, placeholder credential injection with OAuth refresh and cloud
snapshots, while omitting prompts, outputs and tool calls from its audit logs by design, relying on
in-guest mixins (such as Chainloop) for session receipts, supporting Linux guests only, and shipping
a closed-source runtime that requires a Docker account login locally. The "Sandbox products already
exist." answer is updated to state the actual differences that still hold.

## Checked against peer computers and DIY microVM setups, 9 December 2026

An agent's part. Updated the "A virtual machine per agent is too heavy." wording to match
`computers-are-peers` (dropping the obsolete singleton `main` wording), and tightened "I can build
this myself." against public Apple Silicon and Linux DIY setups (such as Lima + Apple `container`
wrappers and `libkrun` + Nix flakes), which still leave real agent credentials inside the VM,
live-mount `$PWD` (reopening `.git/hooks` host execution), and lack an outside record of model
traffic, disk diffs, and automatic whole-machine rollback.

## Checked against harness-scoped host credential proxies, 9 December 2026

An agent's part, 9 December 2026. Distinguished Ravine from harness-scoped host credential proxies that intercept tokens for a single agent CLI on the host: moving credentials into one harness's proxy still leaves arbitrary shell commands, build scripts, and other agent programs running on the host without virtual-machine isolation, without untamperable disk and network facts recorded outside the machine, and without whole-machine checkpoints and rollback.

## Checked against host-process sandboxes (`nono` and `sandlock`), 27 December 2026

An agent's part, 27 December 2026. Checked `nono` (`nolabs-ai/nono`) and `sandlock`
(`multikernel/sandlock`, arXiv:2605.26298) from their public docs, repositories, issues and paper
(neither binary was run or audited line by line). Both are Apache-2.0 open-source local engines
with no account gate, making the prior "open-source local engine with no mandatory account" claim
too broad on its own. `nono` runs on macOS (deprecated Seatbelt `sandbox_init`) and Linux/WSL2
(Landlock), with proxy credential injection, L7 HTTP rules, project-directory rollback snapshots,
Sigstore skill attestation and a genuinely tamper-evident out-of-sandbox supervisor audit trail
(hash-chained events, Merkle root, P-256 signature and offline `nono audit verify`). `sandlock`
runs on Linux 6.12+ only (Landlock ABI v6, `seccomp-bpf` and `seccomp-notify`; no native macOS
support), with ~5 ms startup, supervisor credential injection, HTTP/HTTPS MITM ACLs, async
approval callbacks and CoW workspace branching (`BranchFS` / seccomp COW). Both confine an
unprivileged host process on a shared kernel rather than giving an agent an isolated virtual
machine with `sudo`, local databases and whole-machine checkpoints and forks, and on macOS `nono`
inherits Seatbelt compromises (no arbitrary remote-port filtering, localhost-vs-proxy exposure
tradeoffs and `mDNSResponder` DNS edge cases). Updated the "Sandbox products already exist."
answer to distinguish host-process tools from VM tools accurately and dropped the unbuilt "run
macOS computers" claim from the current-state contrast.
