# Reading maps, data panels and shipped AI provider extensions

## The choice

An agent's part, 8 December 2026. You want Ravine's Traffic view, AI provider decoding, and
provider-tool rules (`web_search` vs `web_fetch`) to work through the exact same readable extension
mechanism that Stripe, GitHub, or community extensions use — with zero VMs on the traffic path.

The options:

- Build the reading-map engine and declarative panel projections now, and prove them by porting all
  four existing model decoders into shipped readable extensions (recommended). Before removing the
  hand-written Zig handlers (`anthropic.zig`, `responses.zig`, `chat.zig`, `gemini.zig`,
  `tools.zig`), run the existing `decoders_test.zig` and `fuzz_test.zig` corpus in lockstep to
  verify byte-for-byte identical outputs (including interleaved tool calls in `chat.zig` and dynamic
  tool keys in `gemini.zig`). The reading maps also give `ravine-engine` the data for declarative
  summary and table panels rendered natively by `Ravine.app` and `ravine` CLI. It costs building
  the reading-map compiler/evaluator (~1–1.5k lines of `.libc = false` Zig) and porting the four
  formats before VM-based extensions ship.
- Keep the four hardcoded AI decoders in core and build VM-based extensions first. It leaves core
  tied to four specific vendors and delays the declarative mechanism that eliminates VMs for ~98%
  of network extensions.

Recommended: build reading maps, declarative panels, and the shipped AI provider extensions as Step
4, proving byte-for-byte parity before removing core's hardcoded decoders.

## Build reference and verification bar

Full architectural blueprints, illustrative `anthropic` manifest + `messages.rvn` spec, and
engine-side panel projection details are recorded in
`research/2026-12-08-declarative-reading-maps/` (`README.md`, `fable.md`, `carbon.md`).

Required checks before deleting hardcoded core decoders (`anthropic.zig`, `responses.zig`,
`chat.zig`, `gemini.zig`, `tools.zig`):

1. Lockstep differential testing and fuzzing against `decoders_test.zig` and `fuzz_test.zig`
   asserting byte-for-byte identical outputs (whole and chunked, including interleaved tool calls
   in `chat.zig` and dynamic key names in `gemini.zig`).
2. Secret-ordering verification in `relay.zig`: reading maps see only pre-swap request bytes
   (placeholders) and post-redaction reply bytes, with all emitted record lines still passing
   `valuesSet` scanning.

## From handz

Agent, 8 December 2026. Observation from `N0xMare/handz` (`v0.0.1`) that applies to porting the
OpenAI Responses decoder into a shipped provider extension.

- **WebSocket `response.steer` frames.** OpenAI Responses clients that support mid-turn steering
  send client WebSocket frames with `"type": "response.steer"`, `"previous_response_id"` and
  `"input"`, answered by `"response.steer.accepted"` or `"response.steer.failed"`. Today
  `engine/src/helper/decoders/responses.zig` sets `other_message = true` on any client frame whose
  `type` is not `"response.create"` and skips extraction. When authoring the shipped OpenAI
  Responses reading map, check whether `response.steer` frames should be extracted into the
  program's account alongside `response.create` (lockstep parity against `responses.zig` will not
  surface this gap on its own).
  ([source](https://github.com/N0xMare/handz/blob/97b77b184650258bcd5e3418a7decb3eb6d93934/src/core/providers/responses.zig#L1368))

## Reusable wire-format reading maps and context-window fill (9 December 2026)

An agent's part, 9 December 2026. Two capabilities belong on top of the shipped reading maps and declarative panels:

- **Attaching shipped reading maps to any user-allowed read host.** Any shipped wire-format reading map — Anthropic Messages, OpenAI Responses, OpenAI Chat Completions, and Ollama NDJSON once added — can be attached to any host you allow with `read: true` (such as zero-data-retention gateways or open-weight inference endpoints) directly in configuration, without writing a custom extension.
- **Live conversation context-window fill.** Declarative Traffic panels and `Now` project each conversation's live context-window fill by comparing the latest turn's wire prompt token count against the answering model's context limit carried in the provider extension's model table, showing it as unknown whenever the model's limit is absent (`how-spend-is-shown`).

## Local Model preset and host-service reading maps (9 December 2026)

An agent's part, 9 December 2026. The shipped **Local Model** declarative preset runs with zero VMs (`declarative-extensions-need-no-computer`) on top of `host-service-channel` and this reading-map engine. It combines default local-server ports, NDJSON and OpenAI-compatible reading maps, inference route allowlists (`/api/chat`, `/v1/chat/completions`, `GET /api/tags`), and explicit model-name allowlists, denying over-limit, admin (`/api/pull`, `/api/delete`, `/api/create`) or cloud-relay (`*-cloud`) requests rather than rewriting JSON request bodies (`no-silent-change-to-traffic`).

## Protocol model

An agent's part, 9 December 2026. None of the four binary triggers in `guides/engineering.md`
applies to a new TLA+ trial:

1. **Cross-process or cross-machine protocol:** Compiled reading maps are immutable data loaded
   with the boundary policy over the existing monotonic `policy_epoch` / lease / confirmation
   protocol already verified in `RavineBoundary` and `HoldsAndUnlistedHosts`. Panel projections are
   pure stateless folds in `ravine-engine` over the existing append-only record stream served over
   the existing authenticated engine API.
2. **Multi-step crash recovery or reconciliation:** None added; extension manifests and files on
   disk use single-step atomic `renamePreserve` + `fsync` (`engine/src/extensions/registry.zig`),
   and enabling/disabling an extension applies through a single monotonic policy epoch.
3. **Racing external actors on shared state:** None added; reading maps execute per connection in
   bounded zero-allocation helper memory strictly on pre-swap request bytes and post-redaction reply
   bytes, and panel folds read immutable record lines.
4. **Non-trivial temporal liveness:** None added; every reading map is statically verified
   loop-free with bounded per-event work and step counts, and every panel fold is strictly bounded
   in groups, rows, and steps.

## Provider tool rule rulings (9 December 2026)

**polarzero's rulings (9 December 2026):**

- **OpenAI `web_search` default:** Keep OpenAI `web_search` set to `allow` in the shipped pack, matching Anthropic and Google (`web_fetch` remains `hold`).
- **Scope of `tool_declared` rules:** Keep `tool_declared` rules enforced on `limited` computers only; `open` computers stay hands-off (recording calls without blocking provider tools).
