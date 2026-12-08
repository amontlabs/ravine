# Network modes (v4)

## The choice

An agent's part, 8 December 2026, from polarzero's review of the built network boundary. Replaces
`network-modes-v3`.

The case: you set a computer to `limited` with an empty allowlist — the app tells you *"None: the
computer reaches nothing"*. Today, `policy.zig` checks `isRead(host)` before `allow`, and
`managed_net.zig` puts four hardcoded model hosts (`api.anthropic.com`, `api.openai.com`,
`chatgpt.com`, `generativelanguage.googleapis.com`) and every attached secret's hosts into
`isRead`. So a limited computer with zero allowed hosts can still resolve and connect to all four
providers, and an open computer silently decrypts traffic to those four hosts without asking.

The options:

- Keep reachability and traffic reading strictly separate, with no hardcoded special hosts, and let
  `limited` choose between immediate refusal or holding unlisted hosts for approval (recommended).
  In `limited`, the allowlist is checked first — no exceptions. In every mode (including `open`),
  reading encrypted traffic is off until explicitly turned on per host (or confirmed when attaching
  a secret or enabling a preset). It costs one explicit click when setting up a provider or
  attaching a secret.
- Keep `network-modes-v3` with implicit model-host exceptions. It contradicts `security-framing`
  ("No destination is special") and `mechanism-not-use`, leaves a reachability gap in empty
  `limited` computers, and silently decrypts subscription traffic in `open` mode.

Recommended: separate reachability from reading, remove all hidden host exceptions, and support
optional holds on unlisted hosts in `limited` mode. Every other rule of `network-modes-v3` stays
unchanged.
