# Ravine

### Computers for agents, built on deterministic primitives.

Give your agents full autonomy in isolated macOS and Linux computers you can rewind and fork, while Ravine controls traffic and secrets, keeps untamperable logs and lets you build any workflow on top.

https://github.com/user-attachments/assets/0bf6ae2b-795c-490a-8985-52c551e2cca6

[Website](https://ravine.sh) · [Workshop](https://ravine.sh/workshop) · [Product overview (2:40)](https://ravine.sh/?watch=overview) · [Technical overview (4:19)](https://ravine.sh/?watch=architecture)

## Why Ravine

In Anthropic's [Claude Code study](https://claude.com/blog/auto-mode-default-in-claude-code), users approved **97%** of permission prompts, and human review caught **13.6%** of dangerous commands. Prompt instructions rely on self-policing; auto-mode classifiers guess what to allow and can be tricked; same-machine hooks, logs and keys live in the system the agent controls, where it can read, tamper with or bypass them.

| | Probabilistic (guesses) | Deterministic (rules and facts) |
|---|---|---|
| **Inside** (agent can reach or bypass) | Auto-mode classifiers, prompt instructions, agent summaries | Same-machine hooks, local allowlists |
| **Outside** (agent cannot read or alter) | External classifiers reading logs | **Ravine**: isolated computers with deterministic primitives outside the VM |

Ravine separates autonomy inside from deterministic control outside. Agents get `sudo` and full access in isolated virtual machines, while Ravine enforces network and secret rules, logs disk and wire facts, and takes whole-computer checkpoints from outside the VM.

## Primitives & extensions

- **Computers** — Isolated macOS and Linux VMs built from plain-text recipes. Agents get `sudo` and a dedicated display to run any software (like Docker, browsers or Xcode) without touching your host files, ports or local network.
- **Outside record** — Disk writes (parsed from the virtual disk journal outside the VM) and network calls (including model traffic on the wire) are logged as untamperable, hash-chained facts and exported as JSON lines and receipts. Process reports from a small guest `probe` stay separate and marked unverified.
- **Rules & secrets** — Rules match facts at the boundary to allow, hold for your approval or deny requests (`deny > hold > allow`). Secrets never enter the VM; agents see only placeholders that Ravine swaps on the way out for permitted hosts and scrubs from replies.
- **Rewind & forks** — Copy-on-write checkpoints capture files, packages and local databases that Git leaves out. Rewind any time, or fork a checkpoint into parallel runs, each scoped to its own secrets.
- **Small composable core, isolated extensions** — Ravine's core contains only these primitives. It includes built-in extensions, and anyone can build and share their own — adding rules or running code in a dedicated VM with a scoped manifest API for any workflow (spend budgets, package-age checks, auditing agent claims, testing deploys in a disposable fork) so faulty code can't widen access or break state.

## Architecture & verification

https://github.com/user-attachments/assets/0d387720-795c-4daf-9f7f-a6de843104e2

Assume prompt injection or a hostile install script gets `root` inside a computer. Reading `.env` returns a placeholder; probing your host or local network fails; a held call waits at the boundary; a wiped workspace rewinds to a checkpoint.

Two host-side processes enforce that boundary around each guest VM:

1. **Per-computer helper (`ravine-helper`)** — Runs outside the guest and owns its VM (`libkrun` for Linux; Apple's Virtualization framework planned for macOS), userspace network stack (`gvproxy`), virtual disk interception, TLS inspection (only for model providers, secret hosts, registries and inspected endpoints), and the secrets attached to that computer. A helper crash stops only its computer.
2. **Core engine (`ravine-engine`)** — Single-threaded Zig daemon driving `Ravine.app` and the `ravine` CLI over an authenticated protocol. Its pure state-machine `core` performs zero I/O, keeps drivers/clock/RNG behind interfaces, and excludes secret values from core inputs at compile time ([`SecretMeta`](engine/src/core/input.zig)).

Every boundary fails closed: certificate or decoding errors drop traffic, a full disk pauses with checkpoints intact, and timed-out holds deny.

Verification runs alongside the code:

- **Fault simulators ([`engine/sim/`](engine/sim/))** — Deterministic Zig simulators drive the real core, event loop, recorder, storage, report-to-fact matcher and helper across crashes, OOM, full disks, dropped facts, lying reports and floods.
- **Fuzzing & hostile tests** — Guest-facing parsers are fuzzed ([`engine/test/fuzz_test.zig`](engine/test/fuzz_test.zig)), and hostile suites ([`engine/test/auth_hostile.zig`](engine/test/auth_hostile.zig)) attack the boundaries directly.
- **Upfront TLA+ checks (`tools/tla/tlc`)** — Multi-process recovery protocols are model-checked before implementation, with specs and counterexample reports archived in [`research/`](research/2026-12-01-linux-vm-hostile-design-and-tla/README.md) while permanent checks run in Zig.

## What works today

Ravine is in **heavy development**. Expect rough edges, breaking changes, no security guarantees and no data migration between versions — do not keep anything in Ravine that is not backed up.

- **Built (MVP, 18 features):** Linux VMs on Apple Silicon Macs (`libkrun` + arm64 Linux 6.12 + `gvproxy`), `ravine-engine`, `ravine-helper`, `ravine` CLI, native Swift `Ravine.app`, open/limited/closed network modes, off-computer secret placeholders, automatic copy-on-write checkpoints/restore/forks, outside disk & model-traffic recording, probe report matching, and JSON-lines receipts.
- **Planned next:** macOS guest VMs, plain-text recipes, boundary rules & held calls, classifiers & precautions, isolated extensions. Track every item in the [Workshop](https://ravine.sh/workshop#built).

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
| [`design/`](design/README.md) | Single-source UI tokens, optical geometry, copy fixtures and HTML workbench synced to Swift |
| [`plan/`](plan/README.md) | Public design: [product thesis](plan/PRODUCT.md), vocabulary, principles, properties, decisions and roadmap |
| [`website/`](website/README.md) | Public site at [ravine.sh](https://ravine.sh), walkthroughs and [Workshop](https://ravine.sh/workshop) |
| [`films/`](films/README.md) | Narrated explainer recordings for entries of the plan |
| [`guides/`](guides/) | Engineering, writing and interface guides |
| [`tools/`](tools/) | `plan` CLI, Workshop GitHub tooling, design sync, TLC wrapper and CI checks |
| [`research/`](research/README.md) | Dated engineering reports, TLA+ trial logs, audits and prototypes cited by the plan |

Follow what is [built](https://ravine.sh/workshop#built), [planned](https://ravine.sh/workshop#planned), and [proposed by the community](https://ravine.sh/workshop#proposed) in the Workshop (signed-in visitors can upvote, comment and propose ideas); full properties, verification links and architecture decisions live in [`plan/`](plan/README.md).

## Sponsors

Amont Labs is independent. If Ravine is useful to you, [sponsor it](https://github.com/sponsors/amontlabs).

<!-- sponsors-partners --><!-- sponsors-partners -->

<!-- sponsors-teams --><!-- sponsors-teams -->

<!-- sponsors-companies --><!-- sponsors-companies -->

## Contributing, security & license

Pull requests require a Developer Certificate of Origin sign-off (`git commit -s`; see [`CONTRIBUTING.md`](CONTRIBUTING.md)). Report vulnerabilities privately through [GitHub private vulnerability reporting](https://github.com/amontlabs/ravine/security/advisories/new) (see [`SECURITY.md`](SECURITY.md)). Ravine is licensed under [Apache-2.0](LICENSE) (see [`NOTICE`](NOTICE)); use of the Ravine name and logo is governed by [`TRADEMARK.md`](TRADEMARK.md).
