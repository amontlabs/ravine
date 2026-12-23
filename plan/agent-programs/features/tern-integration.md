# Tern as a client of Ravine

## The choice

An agent's part, 22 December 2026. You work in [Tern](https://github.com/stencil-hq/tern) on your
Mac. Today Tern connects to one computer at a time over SSH (`ssh <computer>`). With this, a Ravine
plugin installed in your own Tern lists every computer, shows boundary mode and open asks, opens
terminals into computers with Mac-side visual identity per computer and boundary mode, and renders
Ravine views inside Tern panes.

The options:

- Build it as an installable Tern plugin, later (recommended). A plugin installed with
  `tern plugin install` talks to Ravine on your Mac and connects into computers over Ravine's SSH
  entries. It lets users keep their own Tern setup and avoids Ravine maintaining a terminal fork. It
  costs discovering what Tern's Luau plugin API and Surface Protocol allow, and maintaining the
  plugin as Tern evolves. If Tern's plugin surface cannot express host-side pane identity or needed
  controls, upstream PRs to Tern come before maintaining a fork.
- Fork Tern, later. Full control over Tern's Rust UI and daemon integration, at the cost of
  maintaining a terminal fork and asking Tern users to switch binaries.
- Leave it out. Tern connects to each computer over SSH like any terminal. It costs switching to
  Ravine's window to see computers, boundary state and asks.

Recommended: build it later, plugin-first (and upstream before forking), prioritized ahead of
`t3-code-integration`.

## polarzero's words (22 December 2026)

polarzero placed Tern (`https://github.com/stencil-hq/tern`) as a first-class integration candidate
alongside and ahead of `t3-code-integration`, noting that the design is open and not ready to decide
yet:

> This needs to be a first-class integration candidate alongside T3 Code and I'd say even before:
> https://github.com/stencil-hq/tern
>
> Bonus point if we can make it an extension-like way as in bring it into their tern. Otherwise we'd
> fork it I guess. This is not to decide really tho because we have no idea what the integration
> would look like and how it would build on top

## What is known about Tern (22 December 2026)

An agent's part, from public `stencil-hq/tern` documentation and repository metadata (not yet
verified by running Tern locally or reading `tern.d.luau` directly):

- **License and stack:** MIT-licensed Rust-native terminal and workspace with a persistent per-user
  session daemon and native GPU UI.
- **Plugin runtime:** Supports user-installable Luau plugins (`plugin.toml`, installed via
  `tern plugin install github.com/OWNER/REPO`, typed via `tern plugin types .` / `tern.d.luau`).
  Plugins split across a daemon/host half (background state surviving window close) and a window
  half (sidebars, status/tab segments, panes, keybinds, timers, `tern.process.run`).
- **Tern Surface Protocol (TSP):** SDKs in Rust, Go, Python and TypeScript (`sdk/` in
  `stencil-hq/tern`) let CLI commands render native cards, tables, diffs and interactive actions
  inside a Tern pane with plain-text fallback outside Tern.

## Open questions for when this is designed

1. **What Tern's plugin API actually covers.** Before designing or deciding between a plugin,
   upstream PRs or a fork, inspect `tern.d.luau` and Tern's plugin docs directly to check:
   - Can a Luau plugin draw a custom sidebar or picker for Ravine computers and open asks?
   - Can a Luau plugin apply per-pane badges, borders or background tints from the Mac side so a
     guest inside SSH cannot spoof them?
   - Can a plugin run or subscribe to a long-lived local process cleanly, or is it bounded to short
     `tern.process.run` calls and timers?
2. **How the plugin talks to Ravine's engine.** Under `who-can-call-the-engine-v2` (taken), once
   signed builds are provisioned the engine authenticates local peers against Ravine's own code
   requirement. Calling the signed `ravine` command (`--json`, and potentially a streaming event
   subcommand such as `ravine watch --json`) from the Tern plugin avoids weakening engine
   authentication or linking Ravine's C client into Tern.
3. **Keeping Tern outside the computer's trust boundary.** Tern supports `tern remote serve` (a
   remote daemon running inside a machine over QUIC) and community agent bridges (such as
   `tern-omp-bridge`) that execute Luau inside a Tern window. Under `what-an-agent-inside-may-do`
   and `computer-reached-over-ssh`, a Ravine integration for Tern must run strictly on your Mac
   outside every computer and attach into computers over Ravine's SSH entries, never giving an agent
   inside a computer control over your Mac's Tern window or pane styling.
4. **Surface Protocol for CLI output.** Independent of a full Luau plugin, `ravine` commands run in
   a Mac Tern pane (for example receipts, diffs or ask prompts) could emit Tern Surface Protocol
   blocks when Tern is detected and fall back to plain text everywhere else.

## To weigh against other entries

- `what-ravine-does-not-build` (undecided) proposes that Ravine builds no window for talking to an
  agent. Shipping a Tern plugin instead of a fork avoids maintaining a terminal emulator.
- `mac-agent-not-the-main-path` (taken) stays intact: Tern on your Mac is the interface, and agents
  run inside computers.
- `agent-programs-terminal-from-a-run` and `t3-code-integration` share the same requirement for
  Mac-side visual identity per computer and boundary mode (`open`, `limited`, `closed`).
