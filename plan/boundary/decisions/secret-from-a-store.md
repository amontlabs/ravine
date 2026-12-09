# A secret from a host command or the team's secret store

## The choice

An agent's part, updated 9 December 2026 (original choice 24 November 2026, updated 2 December
2026). A team keeps its GitHub token and staging credentials in 1Password, or issues short-lived
tokens through CLIs such as `gh auth token`, `op read`, `vault kv get`, Doppler, Infisical, `aws`
or `gcloud`. Today each member would copy each value into Ravine's prompt and copy it again after
each rotation.

How the vendors do it in 2026. Docker Sandboxes (`sbx secret set github --command 'gh auth token'`,
documented in `research/2026-12-02-docker-sandboxes-comparison`) resolves a secret on the host by
running a user-configured local command, covering every CLI credential helper and password manager
CLI through one general mechanism. Separately, 1Password's OpenShell, Infisical's Agent Vault and
TRM Labs' Vault broker resolve store references on the host and keep placeholders inside the agent's
environment, matching Ravine's placeholders (`secret-placeholder-v2`).

The options:

- Generic host-command resolver in core plus declarative secret presets (recommended). Core holds
  only `--command` plus optional JSON key extraction using core's JSON grammar, with zero vendor
  secret-store SDKs (`mechanism-not-use`). Vendor stores and token CLIs — 1Password (`op read`),
  HashiCorp Vault (`vault kv get`), Doppler, Infisical, `gh auth token` and cloud CLI helpers —
  ship as declarative secret presets (`declarative-extensions-need-no-computer`) that prefill the
  host-command template. The engine runs the command on the host when a request uses the secret,
  under a timeout, keeps stdout in memory only, extracts the named JSON key if configured, and swaps
  the value at the boundary. Bad paths: the command is configured strictly by you on the host (never
  read from a repository, recipe or guest), standard error is never treated as a secret value, a
  non-zero exit or timeout refuses the outbound request and writes the refusal to the record, and
  the resolved bytes are never written to disk or the record. It costs spawning a host process when
  a secret is resolved or refreshed and requiring the store's CLI on the host.
- Direct vendor SDK integrations in core. The engine embeds and maintains separate clients for
  1Password, HashiCorp Vault, Doppler and Infisical. It costs four vendor SDKs, auth flows and
  upgrade tracks inside core while still leaving CLI helpers such as `gh auth token` or `pass`
  uncovered, violating `mechanism-not-use`.
- Values copied into Ravine. It costs a copy per member and per rotation, and a revoked value that
  still works in Ravine until someone notices.
- Values put in the computer with the store's own tool (`op run`). It breaks the property that a
  secret's value never enters a computer (`secret-values-v2`).

Recommended: one generic host-command resolver in core (`--command` plus optional JSON key
extraction using core's JSON grammar) and declarative secret presets for vendor stores and CLIs,
with zero vendor SDKs in core. Caching TTL, refresh on 401, and headless sign-in on an unattended
host are details settled when it is built.

## Caching and field extraction from `iron-proxy` (8 December 2026)

An agent's part, 8 December 2026, from
[`research/2026-12-08-iron-proxy-audit/README.md`](../../../research/2026-12-08-iron-proxy-audit/README.md).
`paradigmxyz/iron-proxy` (`v0.62.0`, `78b5833`, `internal/transform/secrets/resolver.go`) gives three
caching details worth adopting when this is built:

- Keep `failure_ttl` (default 1 minute) separate from success `ttl` so a transient store failure is
  not pinned for a long success TTL.
- After a first successful load, serve the cached value on a refresh error and back off the next
  retry by `ttl / 2` so a brief store outage does not break running tasks.
- Detach the store fetch timeout from the calling request's cancellation so one aborted request does
  not poison the failure cache (while still letting other waiters cancel their own wait, avoiding
  `iron-proxy`'s single mutex held across the 30-second fetch).
- Offer a composable `json_key` extractor across every source, including the host command resolver,
  so one JSON secret or CLI output can supply individual fields cleanly.
