# Ravine

> [!WARNING]
> Ravine is in **early preview**, and not all features described below are implemented yet. See the [roadmap](docs/src/pages/roadmap.mdx) for what works today.

### Isolated computers for agents. Outside the machine, Ravine enforces deterministic controls and records disk writes and network calls.

Ravine handles isolation, boundary enforcement, and an untamperable record outside the VM, so agents work with approval prompts off in reproducible computers you can rewind, fork, and share across Macs and Linux servers. On top of that core, its API and isolated extensions let teams build custom workflows without starting from scratch.

https://github.com/user-attachments/assets/956afdd9-d73b-4d36-b254-5399af09c780

[Website](https://ravine.sh) · [Workshop](https://ravine.sh/workshop) · [Product overview (2:40)](https://ravine.sh/?watch=overview) · [Technical overview (4:19)](https://ravine.sh/?watch=architecture)

## Why Ravine

In Anthropic's [Claude Code study](https://claude.com/blog/auto-mode-default-in-claude-code) of 1,053 testers, human review caught only **13.6%** of planted dangerous commands, and Anthropic's auto-mode classifier still missed **11%**. Prompt instructions rely on self-policing; classifiers guess what to allow and can still be tricked; same-machine hooks, logs and keys live in the system the agent controls, where it can read, tamper with or bypass them.

| | Probabilistic (guesses) | Deterministic (rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt instructions, agent summaries | Same-machine hooks, local allowlists |
| **Outside** (agent cannot read or alter) | External classifiers reading logs | **Ravine**: isolated computers with deterministic primitives outside the VM |

Running agents inside isolated virtual machines with off-VM keys and outside network rules is the base layer. Nothing of yours is inside a computer unless you put it there, and anything an agent breaks inside rewinds to a checkpoint. That is why approval prompts stay off while you set rules only for what crosses the edge, such as holding `DELETE` requests to `api.github.com` whether the agent uses `gh`, `curl` or its own script.

Tools that confine an agent as a process on your own machine enforce rules in the kernel too, and start faster than a VM. The agent still shares your kernel, ports and local databases with you and with every other agent, and the rules still have to list which of your files and commands it may use.

On top of that base, Ravine gives you an app and CLI to manage your agents' computers across your Mac and your own Linux servers, and an outside record of what each one wrote to disk and sent over the network, so you can walk away and check afterwards what changed.

## How you use it

- **Solo work** — Spin up a Linux computer from a recipe, connect your usual terminal, editor or agent over SSH and turn agent approval prompts off. Fork a checkpoint to run two approaches in parallel (each with its own port `3000` and local database), or rewind the entire computer when a database migration or upgrade breaks.
- **Across your own machines** — Manage computers on your Mac and your own `x86_64` Linux KVM servers from the same app and CLI, without a vendor cloud. Each host keeps its own rules, secrets, checkpoints and outside record.
- **Teams and reviews** — Share plain-text recipes so everyone starts from a reproducible setup, share checkpoints or forks, and export outside-recorded receipts showing file changes, hosts reached, model calls and gaps.
- **Extensions on top of the record** — Ravine builds only the core primitives and leaves everything else to extensions anyone can write and share. Extensions add rules or run code in their own isolated VM on top of the outside record (e.g. spend budgets, package-age checks, prompt-injection guards, claim-vs-reality audits or testing deploys offline in a disposable fork). Because they can never loosen your rules or erase state, you can inspect and run someone else's extension without trusting it.

## The four building blocks

- **Computers** — Peer macOS and Linux VMs made from plain-text recipes. Agents get `sudo` and a dedicated display to run Docker, local databases, browsers or build tools without touching your host files, ports or local network, plus isolated Preview windows. Two agents in separate computers can both listen on port `3000`.
- **Outside record** — Ravine logs disk writes (parsed from the virtual disk journal outside the VM) and network calls (including model traffic on the wire) as untamperable, hash-chained facts and exports them as JSON lines and receipts. Process and command context from a small guest `probe` stays separate and marked unverified.
- **Rules & secrets** — Boundary rules match facts to allow, hold for your approval or deny requests (`deny > hold > allow`). Real secrets stay on the host; agents see only placeholders that Ravine swaps on outbound calls to permitted hosts and scrubs from replies.
- **Rewind & forks** — Copy-on-write checkpoints cover files, packages, `/etc` and local databases that Git leaves out. Rewind any time, share a checkpoint, or fork it into parallel runs, each scoped to its own secrets and starting with zero outbound access.

Extensions build on these four. Declarative extensions (presets, rules, loop-free protocol reading maps and panels) run zero code; isolated VM extensions and disposable offline fork checks build on the same manifest model.

## Architecture & verification

https://github.com/user-attachments/assets/c1b00adc-d882-4b40-99b6-4c6e6f4cbf4b

Assume prompt injection or a hostile install script gets `root` inside a computer. Reading an attached API key from the environment returns a placeholder; probing your host or local network fails; a held call waits at the boundary; a wiped workspace rewinds to a checkpoint.

Two host-side processes enforce that boundary around each guest VM:

1. **Per-computer helper (`ravine-helper`)** — Runs outside the guest and owns its VM (`libkrun` for Linux; Apple's Virtualization framework planned for macOS), userspace network stack (`gvproxy`), virtual disk interception, TLS inspection (only for model providers, secret hosts, registries and inspected endpoints), and the secrets attached to that computer. A helper crash stops only its computer.
2. **Core engine (`ravine-engine`)** — Single-threaded Zig daemon driving `Ravine.app` and the `ravine` CLI over an authenticated protocol. Its pure state-machine `core` performs zero I/O, keeps drivers/clock/RNG behind interfaces, and excludes secret values from core inputs at compile time ([`SecretMeta`](engine/src/core/input.zig)).

Every boundary fails closed: certificate or decoding errors drop traffic, a full disk pauses with checkpoints intact, and timed-out holds deny.

Verification runs alongside the code:

- **Fault simulators ([`engine/sim/`](engine/sim/))** — Deterministic Zig simulators drive the real core, event loop, recorder, storage, report-to-fact matcher and helper across crashes, OOM, full disks, dropped facts, lying reports and floods.
- **Fuzzing & hostile tests** — Guest-facing parsers are fuzzed ([`engine/test/fuzz_test.zig`](engine/test/fuzz_test.zig)), and hostile suites ([`engine/test/auth_hostile.zig`](engine/test/auth_hostile.zig)) attack the boundaries directly.
- **Upfront TLA+ checks (`tools/tla/tlc`)** — Multi-process recovery protocols are model-checked before implementation, with specs and counterexample reports archived in [`research/`](research/2026-12-01-linux-vm-hostile-design-and-tla/README.md) while permanent checks run in Zig.

## Status

Ravine is an **early preview** (Linux computers on Apple Silicon Macs, with x86_64 Linux KVM host support on `main`; macOS computers planned) and has not had an outside security audit yet. Expect breaking changes without migrations between versions, and back up anything you keep in it.

See what is built and planned in the [roadmap](docs/src/pages/roadmap.mdx), or download the latest preview from [Releases](https://github.com/amontlabs/ravine/releases).

## Build from source

```sh
# Build the Zig engine, helper, CLI and C client library
(cd engine && zig build)

# Run tests and deterministic fault simulators
(cd engine && zig build test)
(cd engine && zig build sims)

# Build and launch Ravine.app (macOS, traced with mock engine)
app/Scripts/bundle-app.sh debug
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

To prepare the Linux VM kernel, `libkrun`, `gvproxy` and Ubuntu arm64 base image, see [`vm/README.md`](vm/README.md).

## Repository layout

| Path | Holds |
|---|---|
| [`engine/`](engine/) | Zig `ravine-engine`, `ravine-helper`, `ravine` CLI, C client library, fault simulators and tests |
| [`app/`](app/README.md) | Native Swift Mac app (`Ravine.app`), tracing and UI scripts |
| [`vm/`](vm/README.md) | Arm64 Linux 6.12 kernel patches, patched `libkrun` & `gvproxy`, and base image scripts |
| [`docs/`](docs/README.md) | Product guide, walkthroughs, screenshots, [roadmap](docs/src/pages/roadmap.mdx) and feature backlog |
| [`plan/`](plan/README.md) | Public design: [product thesis](plan/PRODUCT.md), vocabulary, principles, properties, decisions and contracts |
| [`website/`](website/README.md) | Public site at [ravine.sh](https://ravine.sh), walkthroughs and [Workshop](https://ravine.sh/workshop) |
| [`films/`](films/README.md) | Narrated explainer recordings for entries of the plan |
| [`guides/`](guides/) | Engineering, writing and interface guides |
| [`tools/`](tools/) | `plan` CLI, Workshop GitHub tooling, TLC wrapper and CI checks |
| [`research/`](research/README.md) | Dated engineering reports, TLA+ trial logs, audits and prototypes cited by the plan |

Follow what is [built](https://ravine.sh/workshop#built) and [planned](https://ravine.sh/workshop#planned) in the Workshop. Feature proposals are [GitHub issues](https://github.com/amontlabs/ravine/issues?q=is%3Aissue+is%3Aopen+label%3Aworkshop%3Asuggestion) labelled `workshop:suggestion`, where anyone can propose, discuss and upvote. Full properties, verification links and architecture decisions live in [`plan/`](plan/README.md).

## Sponsors

Amont Labs is independent. If Ravine is useful to you, [sponsor it](https://github.com/sponsors/amontlabs).

<!-- sponsors-partners --><!-- sponsors-partners -->

<!-- sponsors-teams --><!-- sponsors-teams -->

<!-- sponsors-companies --><!-- sponsors-companies -->

## Contributing, security & license

Pull requests require a Developer Certificate of Origin sign-off (`git commit -s`; see [`CONTRIBUTING.md`](CONTRIBUTING.md)). Report vulnerabilities privately through [GitHub private vulnerability reporting](https://github.com/amontlabs/ravine/security/advisories/new) (see [`SECURITY.md`](SECURITY.md)). Ravine is licensed under [Apache-2.0](LICENSE) (see [`NOTICE`](NOTICE)); use of the Ravine name and logo is governed by [`TRADEMARK.md`](TRADEMARK.md).
