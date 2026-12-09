# Secrets from a host command and declarative store presets

## The choice

An agent's part, updated 9 December 2026 (original choice 24 November 2026, updated 2 December
2026). A team's credentials live in 1Password, HashiCorp Vault, Doppler or Infisical, or come from
short-lived CLI helpers such as `gh auth token` and cloud CLIs. A recipe names `GITHUB_TOKEN`, and
each member's Ravine should resolve its value on the host with that member's own access.

The options:

- Build one generic host-command resolver in core plus declarative secret presets (recommended), as
  `secret-from-a-store` says. Core holds only `--command` and optional JSON key extraction using
  core's JSON grammar, with zero vendor SDKs (`mechanism-not-use`). Declarative secret presets
  (`declarative-extensions-need-no-computer`) prefill the host-command template for 1Password
  (`op read`), HashiCorp Vault (`vault kv get`), Doppler, Infisical, `gh auth token` and cloud CLI
  helpers. It costs spawning a bounded host command on resolve or refresh and relying on the store's
  CLI on the host.
- Embed bespoke vendor SDK clients in core alongside host commands. It costs maintaining vendor
  clients and authentication flows inside core for each secret store.
- Leave it out. Values are typed into Ravine's prompt. It costs a copy per member and per rotation.

Recommended: build it with one generic host-command resolver in core and declarative secret presets,
so every CLI secret store works with zero vendor SDKs in core.
