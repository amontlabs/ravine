# Declarative extensions need no computer

## The choice

An agent's part, 8 December 2026, from polarzero's design review with Fable and Carbon.

The case: you want four extensions installed at once — Anthropic, OpenAI, Stripe, and a Git push
guard — to supply host presets, decode traffic, hold risky requests (`web_fetch`, `git push` to
`main`), and draw summary panels in the app.

The options:

- Keep `extension-ships-a-computer` intact and define four declarative, computer-less manifest parts
  — presets, loop-free reading maps, rules, and panel projections — read directly by Ravine's Zig
  engine (recommended). Zero untrusted code executes on the traffic path, zero parser mismatches
  between extensions and Ravine's own tokenizer, ~2–4 KB fixed memory per stream, 100% readable
  files, and zero external dependencies in Zig. Heavy extensions that run arbitrary code (LLM
  judges, blockchain simulators) still run in their own Linux computer and can use a reading map as
  a pre-filter so their computer wakes only on matching requests. It costs keeping the reading-map
  language strictly loop-free and bounded, and adding a new core wire grammar once whenever a truly
  new binary wire protocol is needed.
- Run lightweight extension code in WebAssembly inside an empty helper process. It costs adding a
  WASM runtime and cross-process IPC on every 20–30 MB streaming request, breaks
  `shipped-as-readable-files` with compiled `.wasm` binaries, and introduces JSON parser-differential
  bypasses because each extension bundles its own parser.
- Spawn one Linux computer per extension even for traffic decoders. Four extensions eat hundreds of
  megabytes of RAM and add a VM round-trip to every streaming chunk just to read JSON fields.

Recommended: declarative presets, reading maps, rules, and panel projections with no computer,
reserving a Linux computer strictly for extensions that execute arbitrary programs. This also
supersedes `built-in-classifiers-run-inside`, since shipped extensions need no special exception.

## Evidence

See `research/2026-12-08-declarative-reading-maps/` (`README.md`, `fable.md`, `carbon.md`) for the
full analysis of `engine/src/helper/decoders/`, comparison against WebAssembly and micro-VMs,
memory/latency bounds, and illustrative specs.
