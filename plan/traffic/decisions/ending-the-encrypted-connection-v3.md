# Ending the encrypted connection (v3)

## The choice

An agent's part, 8 December 2026, from polarzero's review. Replaces
`ending-the-encrypted-connection-v2`.

The case: you launch a computer in `open` mode and sign in to Claude or ChatGPT on a personal
subscription, with no secret attached and no rule turned on. Under `ending-the-encrypted-connection-v2`,
Ravine automatically ends TLS for a hardcoded list of four model provider hosts
(`api.anthropic.com`, `api.openai.com`, `chatgpt.com`, `generativelanguage.googleapis.com`).

The options:

- Read only hosts explicitly marked `read` on that computer (recommended). Nothing is decrypted
  silently in `open`, `limited`, or `closed` mode. Turning reading on happens explicitly: by
  toggling `Read traffic` on a host, confirming a preset or rule that asks to read a host, or
  confirming secret attachment (which explains that swapping the key requires reading traffic to
  that host). It costs one explicit click before model traffic appears in the Traffic view when
  using a subscription with no preset.
- Keep auto-reading the hardcoded four provider hosts. It violates `mechanism-not-use`, forces
  special-case overrides for subscriptions you do not want read (`claude-key-or-plan`), and leaves
  custom gateways or self-hosted endpoints as second-class citizens.

Recommended: explicit per-host opt-in for reading encrypted traffic, keeping all TLS, HTTP/3, and
WebSocket safety properties of `ending-the-encrypted-connection-v2` unchanged.
