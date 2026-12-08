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
