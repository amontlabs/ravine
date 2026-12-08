# Declarative reading maps for lightweight extensions (8 December 2026)

Design research by two independent agents — Fable ([`fable.md`](fable.md)) and Carbon
([`carbon.md`](carbon.md)) — on the lightest, zero-best-effort architecture for running
lightweight extensions (presets, traffic decoding, synchronous boundary request checks, and app
panels) in Ravine's Zig 0.17.1 engine on macOS.

## What was found

Both reports inspected all four existing model decoders under `engine/src/helper/decoders/`
(`anthropic.zig`, `responses.zig`, `chat.zig`, `gemini.zig`, `tools.zig`) and converged on the
same conclusion: **no untrusted code, no WebAssembly runtime, and no Linux VM is needed on the
traffic path.**

1. **The decoders are already finite-state reading tables, not general programs.**
   Every decoder runs over Ravine's zero-allocation streaming JSON/SSE walker (`json.zig`,
   `sse.zig`, `walk.zig`) with fixed registers (`<= 2–4 KiB` per stream, zero heap allocation, no
   unbounded loops). All four reduce to: route/path matching, envelope path unwrapping (`.message`,
   `.response`), bounded string classification (exact, prefix/suffix, versioned prefix), per-object
   field reduction with fail-closed ambiguity tracking, and fixed stream registers (counters,
   dedup text slots, 64-bit open-call bitmask).
2. **WebAssembly is worse on security, performance, and plan invariants.**
   - **Parser-differential attacks:** Each `.wasm` module bundles its own JSON/HTTP parser, so
     duplicate keys or unicode escapes (`"ty\u0070e"`) can be read differently by the extension and
     upstream server.
   - **Binary opacity:** `.wasm` binaries break `shipped-as-readable-files`.
   - **Streaming overhead:** Copying and re-parsing 20–32 MiB multimodal requests across an IPC
     boundary adds latency and megabytes of memory per live stream.
3. **Recommended split: grammars in core, vocabularies in readable extensions.**
   - **Core (`boundary/`)** owns generic, fuzzed, zero-allocation streaming wire tokenizers
     (`http_head`, `json`, `sse`, `ws_json`, plus later `jwt_claim`, `form_urlencoded`,
     `git_pktline`, `graphql_op`) and a ~1–1.5k-line `.libc = false` Zig reading-map compiler and
     loop-free evaluator.
   - **Declarative extensions** (plain readable files, zero computer created) supply four data
     parts: **presets**, **reading maps**, **rules** on extracted items, and **panel projections**.
   - **Fail-closed by construction:** A 4-state text slot lattice (`absent -> one(slice, cut) ->
     unclear`) automatically marks duplicate JSON keys, wrong value types, and truncated fields
     unclear so rules fail closed without each extension author re-implementing parsing defenses.
   - **Single-pass, bounded, auditable:** Key interning + `u128` duplicate-key bitmasks skip
     unmatched subtrees in native Zig; one streaming pass serves all installed extensions; memory,
     fields read, and worst-case grants are computed statically at import time.
   - **Tier 2 stays `libkrun` Linux computers:** Heavy stateful/networked extensions
     (`transaction-guard`, `said-compared-with-done`, `whose-instruction-a-call-follows`) keep
     their own Linux computer and can use a Tier 1 reading map as a free pre-filter so their VM
     wakes only on matching requests.

## Where Fable and Carbon differ slightly

- **Fable (`fable.md`)** favors a strictly flat reading table ("no row runs another row") and marks
  `chat.zig` (interleaved tool calls) and `gemini.zig` (dynamic key names) as the acid test; if
  either needs branching, forward-only bytecode is the fallback.
- **Carbon (`carbon.md`)** compiles the same readable manifest/decoder spec at load time into a
  statically verified, forward-only (DAG, no-loop) register bytecode VM (`<= 256` ops/event,
  `<= 4 KiB` per stream, zero pointers), explicitly modeling `seccomp-bpf` + `USER_NOTIF`.

Both produce the same readable author-facing extension format, the same zero-VM / zero-WASM
boundary, and the same lockstep proof bar.

## What this changes in `plan/`

- `declarative-extensions-need-no-computer` (new decision): clarifies the four declarative
  computer-less parts (presets, reading maps, rules, panel projections) while keeping
  `extension-ships-a-computer` intact.
- `grammars-in-core-vocabularies-in-extensions` (new decision, replaces `adapters-follow-formats`
  and `tools-the-provider-runs`): moves provider hostnames, vocabularies, and tool rules out of
  core into shipped readable extensions, making `web_search` vs `web_fetch` configurable.
- `extension-manifest-and-presets` (new feature): Step 3 — data-only manifest, presets, and rule
  packs.
- `reading-maps-and-provider-extensions` (new feature): Step 4 — reading-map engine, declarative
  panel projections, and porting all four AI decoders into shipped extensions.

## Verification required before deleting core decoders (not yet built)

- Neither report built or benchmarked the reading-map compiler/VM yet; latency (~50–150 ns/event)
  and memory (~2–4 KiB/stream) are design estimates grounded in `walk.zig`'s existing footprint.
- **Acid test:** Port all four existing decoders (`anthropic.zig`, `responses.zig`, `chat.zig`,
  `gemini.zig`, `tools.zig`) to readable extension specs and run `decoders_test.zig` and
  `fuzz_test.zig` in lockstep, asserting byte-for-byte identical outputs (whole and chunked) before
  removing the hardcoded Zig handlers.
- **Secret ordering invariant:** Verify in `relay.zig` that reading maps run strictly on pre-swap
  request bytes (placeholders only) and post-redaction reply bytes, with emitted record lines still
  passing `valuesSet` scanning.
