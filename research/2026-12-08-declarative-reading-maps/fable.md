# Fable: Extensions name what Ravine's readers keep, and run no code on the traffic path

Independent design analysis by Claude Fable 5.2 (8 December 2026).

WebAssembly answers "how do we run untrusted code cheaply", and the decoders show that decoding and
request checks need no code at all. The lightest design is a table that Ravine's own format readers
follow. A Linux computer stays for the heavy, stateful extensions.

## 1. What the current decoders compute

None of the four decoders needs general code. Each one is a streaming JSON walker plus a list of
"at this path, do this" with a fixed set of small registers.

- **State**: bounded texts (`facts.Text(32…256)`), `u64` counters, a few booleans, one index and
  one 64-bit set of open tool calls. Nothing allocates or grows with input
  (`engine/src/helper/decoders/decoders.zig:20`).
- **Triggers**: a path match on a value, the end of a document, the end of the body.
- **Actions**: append a string piece to a register, add a byte count, emit a fact from registers,
  pass a subtree's raw bytes on, set or clear a bit, classify a string against literal lists
  (exact, prefix, suffix, prefix plus digits).
- **Control flow**: none. The only loop in any handler is `closeAll` in
  `engine/src/helper/decoders/chat.zig:91`, which walks 64 bits.
- **It is already a table, at compile time**: `engine/src/helper/decoders/walk.zig:51` takes each
  format's keys as an enum, and the handlers are chains of `is(p, &.{ .usage, .input_tokens })`.

In automata terms this is a finite-state transducer with bounded registers. It is weaker than
classic BPF, let alone Turing-complete code.

The security-critical work is not in the per-format handlers. It is in the shared tokenizer: a key
written twice, a lone UTF-16 half, a type that is not a string, a text cut at its limit, and
failing closed on each. That work must never move into extension code.

## 2. The strong candidates

Speed and memory figures are estimates, not measured here. WebAssembly runtime compatibility with
Zig 0.17.1 was not tested.

| | Reading table in Ravine's own parse | Verified bounded bytecode in the helper | WebAssembly interpreter in an empty process | Small Linux computer (today) |
|---|---|---|---|---|
| **Security boundary** | No extension code exists. Bytes are read only by Ravine's fuzzed tokenizer. Input is what the computer already has (placeholders, not secrets). | Sound only if the verifier is; the verifier is new trusted code. Runs beside the secrets. | Sound with a process boundary. Each extension brings its own JSON parser, so two readers can disagree. A JIT needs the `allow-jit` entitlement and adds codegen bugs. | Strongest and already built. |
| **Denial of service** | Impossible by construction: no row runs another row, and state size is fixed at import. | Bounded if jumps only go forward. | Needs fuel counting and a memory cap. | Needs a timeout per wake. |
| **Latency and memory** | No extra pass; one parse serves any number of extensions. About 5 KB per call side, as today. | Small, but one run per extension. | A copy and a hop per chunk, then a second parse at perhaps 10–50x slower. A multi-megabyte request body, re-sent every turn, waits for it. About 1 MB or more per live stream. | A round trip into a VM per chunk; tens of MB or more each. |
| **Weight in the engine** | About 1–1.5k lines; the four handlers (about 600 lines each) become data. The engine keeps zero dependencies. | Table cost plus a verifier and an assembler. | The engine's first dependency, or 10k+ lines of interpreter and validator. | None new. |
| **Author's work** | Write rows, ship samples. No toolchain. Limited to what rows can say. | Needs a compiler or hand-written bytecode. | Any language, but a toolchain, an ABI and hard debugging. | Anything at all. |

Two others ruled out:

- **An expression language over a built document (CEL, jq)**: needs the whole document in memory,
  and replies are streams that pass in pieces.
- **macOS's JavaScriptCore in a sandboxed process**: no shipped bytes, but a very large attack
  surface, Mac-only, and the same second-parser problem.

## 3. The design

**A reading** is a table in the manifest that says where in a format's parse something lies and
what to keep of it. Ravine's readers follow it; nothing of the extension executes.

- **The core holds grammars**: JSON, server-sent events, WebSocket messages, forms, Git's
  pkt-line, later GraphQL and protobuf. They are few, standard and fuzzed.
- **Extensions hold vocabularies**: which paths are the model, the token counts, the tools.
  `held-calls-ship-as-an-extension` already proposes this split.
- **Rules act on the items a reading names.** They are ordinary rules, shown at import.

Properties a hand-written engine or WebAssembly cannot match:

- **One parse for all extensions.** At import the rows compile into one key trie, so ten extensions
  cost the same per byte as one.
- **Everything is known at import.** Ravine can show what the extension reads, what it is never
  handed, its memory per call and what its rules let leave, all derived from the table.
  `rule-states-its-worst-case` already asks for this.
- **Ambiguity is the mechanism's job.** A key written twice or a cut text makes a capture
  "unclear", and unclear matches no allow list. An author cannot get this wrong.
- **Shipped and third-party are the same.** The four built-in formats become four tables under the
  same limits, so `built-in-classifiers-run-inside` is not needed.
- **Samples are checked.** The extension ships bytes and the items they give; Ravine runs them at
  import. Today's `sample_stream` and `sample_stream_facts` become that data.

### Illustrative Anthropic extension

The syntax is illustrative; the row shape is what matters. The reply's non-streamed form is left
out for length.

```text
extension anthropic 1.0

host api.anthropic.com                               # preset: data
  secret ANTHROPIC_API_KEY in header x-api-key

reading request   on POST path-ends /v1/messages   grammar json
  model          -> item model_asked  text 256
  max_tokens     -> item max_output   number
  tools[]        -> item tool_declared { kind: .type text 64, name: .name text 128 }
  mcp_servers[]  -> item tool_declared { kind: "mcp_servers", name: .name text 128 }
  messages[]     -> count messages

reading reply     grammar sse of json
  per event: $type <- type text 40; $i <- index; $kind <- content_block.type text 32
             $id <- content_block.id text 128; $name <- content_block.name text 128
  [message.]model               -> item model_answered text 160
  [message.]usage.input_tokens  -> item tokens { kind: input }
  [message.]usage.output_tokens -> item tokens { kind: output }
  delta.partial_json            -> pass tool_input { index: $i }
  delta.thinking, delta.signature -> add size to $reasoning
  event end, $type = "content_block_start", $kind ends "tool_use"
        -> item tool_call { index: $i, kind: $kind, id: $id, name: $name }; open $i
  event end, $type = "content_block_stop", $i open -> item tool_call_end { index: $i }; close $i
  body end -> item reasoning_bytes $reasoning

rules                                                # shown at import, on at install
  allow request when every tool_declared.kind is none | "custom" | "bash_"N
                     | "text_editor_"N | "computer_"N | "memory_"N | "web_search_"N
  hold  request when any tool_declared.kind starts "web_fetch_"

panel "Model calls"  rows: model calls
  columns: model_answered, tokens.input, tokens.output, count(tool_call)

samples  request.json -> request.items;  stream.sse -> reply.items
```

**How it runs.** The helper reads the request body with its own tokenizer, as today, and the trie
fires rows as keys pass. When the body ends, the rules see the items:

- a request with `web_fetch_20250910` is held, and the ask shows that item;
- a request with only `bash_…` or `web_search_…` leaves;
- a kind no rule lists is allowed by nothing, so it is refused, as today.

The reply is forwarded untouched while the same walker emits items into the record. The panel is a
query over those items, drawn with the app's own components.

**What a hostile table can do.** It can write wrong items and it can deny or hold. Anything it
allows is a rule the user saw at import. It cannot reach a secret, send anything, run long or
allocate.

## Limits

- **Items are the extension's reading, not Ravine's facts.** The record must mark each with the
  extension and its digest. Ravine's own facts stay the bytes, the host, the status and "read
  cleanly".
- **Nothing that computes on values**: hashing, ABI decoding, schema-less protobuf, diffing turns.
  Those need a computer.
- **A new wire grammar needs a Ravine release.** That is the right place for the cost: grammars
  change over decades, vocabularies monthly.
- **Shell commands are out of reach.** "Hold `git push` to main" is exact only at the network: a
  pkt-line reading of `git-receive-pack` over HTTPS. Inside a bash tool call it is an opinion, and
  Git over SSH is unread.
- **The table language must stay frozen small.** The line to hold is that no row runs another row.
  Without it, this becomes a bad programming language.
- **If a pure-code tier is ever needed**, the place for it is a WebAssembly module with no imports,
  interpreted in its own empty process, fed only what a reading selects. Do not build it until a
  real extension needs it.

## Decisions this touches

- **`adapters-follow-formats` (taken) should be replaced**: grammars stay in the boundary, and the
  four model formats ship as readings. The concrete case is
  `engine/src/helper/decoders/tools.zig:172`, which holds Anthropic's tool list (`web_search_`,
  `web_fetch_`, …) in the engine, against `mechanism-or-use`. Every new provider tool needs an
  engine release.
- **`extension-ships-a-computer` (taken) holds as written.** A reading "picks among choices Ravine
  itself offers". Clarify: something is read, not executed, when Ravine can compute from it alone,
  at import, its time per byte, its memory, what it reads and what it emits.
- **`built-in-classifiers-run-inside` (open)**: drop it.
- **`operation-of-a-request` and `rule-may-count` (open)**: both become uses of this one mechanism.

## The check that settles it

Port all four decoders to tables and run the existing sample and fuzz expectations in
`decoders_test.zig` and `fuzz_test.zig`. The fact lines must be identical, whole and in pieces.
`chat.zig` (interleaved tool calls) and `gemini.zig` (tool kinds given as key names) are the hard
ones. If either needs control flow, the design fails and forward-only bytecode is the fallback.

Also trace where the reply side masks secrets relative to the decoder: the design requires that a
reading sees only the computer's side of the swap.
