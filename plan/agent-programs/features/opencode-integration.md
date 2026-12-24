# OpenCode as a client of Ravine

## The choice

An agent's part, 24 December 2026. You work in [OpenCode](https://github.com/anomalyco/opencode)
on your Mac. Today OpenCode attaches to one computer at a time over SSH (`ssh <computer>`). With
this, a Ravine integration in your own OpenCode lists every computer, shows boundary mode and open
asks, connects to OpenCode sessions inside any computer over Ravine's SSH entries, and renders
Mac-side visual identity per computer and boundary mode.

The options:

- Build it as an installable OpenCode plugin or upstream integration, later (recommended). A plugin
  or upstream integration talks to Ravine on your Mac and attaches to OpenCode running inside each
  computer over Ravine's SSH entries. Users keep their own OpenCode install and Ravine avoids
  maintaining a chat client fork. It costs checking what OpenCode's desktop and TUI plugin surfaces
  expose and keeping up as OpenCode evolves. If the plugin surface cannot express Mac-side session
  identity or needed controls, upstream PRs to OpenCode come before maintaining a fork.
- Fork OpenCode, later. Full control over OpenCode's desktop and TUI clients, at the cost of
  maintaining a coding-agent client fork and asking OpenCode users to switch binaries.
- Leave it out. OpenCode connects to each computer over SSH like any other client. It costs
  switching to Ravine's window to see computers, boundary state and asks.

Recommended: build it later, plugin- or upstream-first before considering a fork, alongside
`tern-integration` and `t3-code-integration`.

## polarzero's words (24 December 2026)

polarzero placed OpenCode (`https://github.com/anomalyco/opencode`) as a first-class client
integration candidate alongside `tern-integration` and `t3-code-integration`:

> so basically for first-class clients we have T3 code and turn, and I think we should basically add
> open code like it's a really good software and it would deserve to be a first-class client as well.

("turn" refers to Tern, `tern-integration`.)

## What is known about OpenCode (24 December 2026)

An agent's part, from public `anomalyco/opencode` documentation (not yet verified by running
OpenCode's remote SSH or plugin stack locally against Ravine):

- **Client-server split over SSH:** OpenCode separates its agent process (`opencode serve`) from its
  clients (Desktop app, TUI, CLI). OpenCode Desktop supports remote SSH attachment reading local
  `~/.ssh/config` entries and tunneling to the remote `opencode serve` process, while CLI clients
  can attach over an SSH local port forward.
- **Plugin system:** OpenCode supports user-installed plugins (`opencode plugin add`, configured in
  `~/.config/opencode/opencode.json`), including experimental desktop GUI plugin surfaces alongside
  agent-side plugins.

## Open questions for when this is designed

1. **What OpenCode's client plugin API covers.** Before designing or choosing between a plugin,
   upstream PRs or a fork, verify OpenCode's desktop and TUI plugin APIs directly:
   - Can a Mac-side plugin list Ravine computers, show boundary mode and surface open asks?
   - Can it apply per-computer badges, borders or tints from the Mac side so a compromised agent
     process inside a computer cannot spoof them?
   - Can it subscribe cleanly to live engine events instead of polling?
2. **How the integration talks to Ravine's engine.** Under `who-can-call-the-engine-v2` (taken),
   signed builds authenticate local peers against Ravine's own code requirement. Calling the signed
   `ravine` command (`--json`, plus a streaming watch subcommand if needed) from an OpenCode plugin
   avoids weakening engine authentication or linking Ravine's C client into OpenCode.
3. **Keeping the client integration outside the computer's trust boundary.** Under
   `what-an-agent-inside-may-do` and `computer-reached-over-ssh`, the OpenCode agent process runs
   inside each computer while Ravine's client integration runs strictly on your Mac. A guest agent
   must never control Mac-side window chrome, badges or ask controls, and OpenCode Desktop's remote
   SSH bootstrapping and port-forwarding flags must be checked against `engine/src/ssh/guard.zig` so
   nothing from your Mac leaks into a computer.
4. **Known OpenCode boundary behavior in `plan/`.** Earlier checks already recorded OpenCode
   behavior to align with during integration: `own-processes-in-a-denial` (offering OpenCode's
   `"snapshot": false` setting when a denied call would otherwise break it), `hold-limit-length`
   (OpenCode's retry behavior while a request waits at the boundary), and `logins` (keeping
   `~/.local/share/opencode/auth.json` isolated per computer under `login-handling`).

## To weigh against other entries

- `what-ravine-does-not-build` (undecided) proposes that Ravine builds no window for talking to an
  agent. Shipping an OpenCode plugin or upstream integration avoids maintaining a chat client fork.
- `mac-agent-not-the-main-path` (taken) stays intact: OpenCode's client UI runs on your Mac while
  the agent runs inside each computer.
- `agent-programs-terminal-from-a-run`, `tern-integration` and `t3-code-integration` share the same
  requirement for Mac-side visual identity per computer and boundary mode (`open`, `limited`,
  `closed`).
