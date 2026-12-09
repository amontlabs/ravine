# A channel to a named service on your Mac

## The choice

An agent's part, 9 December 2026. You run a local model server on `127.0.0.1:11434` on your Mac so
an agent in `main` or a classifier extension can use Apple Silicon GPU weights, or you run a host
MCP server bound to loopback. A computer cannot dial `127.0.0.1` over its network
(`network-modes-v4`, `device-out-of-reach`), and running a 4B parameter model on Linux VM CPU takes
around 40 s per turn while duplicating multi-gigabyte model weights into each VM disk.

The options:

- Build one generic, opt-in host-service channel in the boundary and ship service-specific routes
  and reading maps as declarative presets (recommended). The channel is off by default, granted one
  computer (or extension) and one named Mac loopback port at a time, and never inherited by a fork
  without a fresh grant. The boundary dials the Mac's loopback port itself, pins the `Host` header,
  strips `Origin` against cross-site requests, parses traffic through Ravine's streaming HTTP, JSON
  and NDJSON grammars with fail-closed operation rules (`operation-of-a-request`), and writes every
  call to the record as a fact. The shipped **Local Model** declarative preset pairs this channel
  with inference routes (`/api/chat`, `/v1/chat/completions`, `GET /api/tags`) and an explicit
  model-name allowlist, denying admin or cloud-relay calls (`/api/pull`, `/api/delete`,
  `/api/create`, `*-cloud` models) with zero JSON body rewriting (`no-silent-change-to-traffic`).
  It costs implementing one narrow host-service channel in the helper and landing
  `device-not-shared-v2` and `device-out-of-reach`.
- Hardcode Ollama or LM Studio routes inside Ravine's core. That bakes vendor endpoints into the
  engine against `grammars-in-core-vocabularies-in-extensions` and `mechanism-not-use`, and still
  leaves host MCP servers and other local services without a general channel.
- Keep Mac loopback unreachable and run local models on CPU inside Linux computers. That pays ~40 s
  per turn for a 4B model on VM CPU and duplicates weights across computers, making local models
  impractical for interactive coding or classifier extensions.

Recommended: build the generic host-service channel and keep all vendor routes, allowlists and
reading maps in declarative presets and extensions.
