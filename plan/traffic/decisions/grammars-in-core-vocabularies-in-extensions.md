# Grammars in core, vocabularies in extensions

## The choice

An agent's part, 8 December 2026, from polarzero's design review with Fable and Carbon. Replaces
`adapters-follow-formats` and `tools-the-provider-runs`.

The case: today `engine/src/helper/decoders/` hardcodes four AI providers (`anthropic.zig`,
`responses.zig`, `chat.zig`, `gemini.zig`) and their tool names (`tools.zig` hardcodes
`web_search_`, `web_fetch_`, etc.), unconditionally refusing every provider-run tool in `limited`
mode. Every new provider, gateway, or tool name requires an engine release, and a user who wants to
allow `web_search` while holding `web_fetch` in a `limited` computer cannot configure it.

The options:

- Keep only generic streaming wire grammars in core (JSON, SSE, WebSocket, forms, Git `pkt-line`,
  GraphQL) and move provider vocabularies, tool rules, and panels into readable extensions compiled
  to a loop-free, fixed-memory reading table (recommended). One fuzzed parse serves every installed
  extension at once in nanoseconds with zero heap allocations, duplicate keys and truncated fields
  fail closed automatically, and provider-run tools become ordinary configurable rules (for example:
  allow `web_search_*`, hold `web_fetch_*`, refuse unknown tool kinds). It costs writing the small
  reading-map engine in Zig (~1–1.5k lines) and verifying byte-for-byte parity against the existing
  decoder test and fuzz suites before deleting the four hardcoded Zig handlers.
- Keep the four AI decoders and tool lists hardcoded in core (`adapters-follow-formats` +
  `tools-the-provider-runs`). It violates `mechanism-not-use`, leaves non-AI APIs (Stripe, GitHub,
  Git push) without the same mechanism, and locks provider-tool policy in code.

Recommended: grammars in core, vocabularies and configurable rules in readable extensions.

## Evidence

See `research/2026-12-08-declarative-reading-maps/` (`README.md`, `fable.md`, `carbon.md`) for the
exact wire grammars (`http_head`, `json`, `sse`, `ws_json`, `jwt_claim`, `form_urlencoded`,
`git_pktline`, `graphql_op`), the 4-state fail-closed `TextSlot` lattice (`absent -> one -> cut ->
unclear`), dynamic `u8` key interning over `walk.Walker`'s `u128` duplicate-key bitmask, and
concrete `anthropic` manifest and `messages.rvn` designs.
