# Carbon: Two-tier "Structured BPF" (boundary stream automaton + `libkrun` computer escalation)

Independent design analysis by Gemini 4 Carbon (8 December 2026).

## Direction and precedent

- **The direction in one sentence:** Move provider- and API-specific presets, wire decoding,
  synchronous boundary checks, and panels out of core Zig into readable, untrusted extensions under
  `mechanism-not-use` and `shipped-extensions-use-the-manifest`, without paying a Linux VM per
  lightweight extension or adding an opaque, memory-unsafe, or parser-divergent runtime to Ravine.
- **Known model and what differs:** Linux `seccomp-bpf` + `SECCOMP_RET_USER_NOTIF` (and
  `nftables`). Linux runs a small, statically verified, loop-free register automaton synchronously
  at the boundary in ~100 ns to classify, record, allow, or deny 99.9% of traffic, and wakes an
  isolated user-space supervisor *only* when arbitrary stateful computation is required. **What
  differs:** classic BPF indexes raw packet byte offsets and loads binary bytecode, whereas
  encrypted API traffic arrives compressed and framed (HTTP/1.1, JSON, SSE, WebSocket, URL-encoded
  forms, GraphQL, Git `pkt-line`). Ravine's automaton therefore runs over **canonical structural
  events from the boundary's own streaming parsers** and compiles **human-readable manifest files**
  in memory at load time.

## 1. What `engine/src/helper/decoders/` actually needs computationally

Inspecting all files in `engine/src/helper/decoders/` and
`engine/src/helper/adapters/decoders_adapter.zig` reveals a clean split that already exists in the
code:

1. **Pure format mechanisms (~1,320 LoC, zero vendor logic):**
   - `engine/src/helper/decoders/sse.zig:12` (`Reader`, ~20 B state): BOM handling,
     `\r`/`\n`/`\r\n` framing, multi-`data:` joining.
   - `engine/src/helper/decoders/json.zig:95` (`Tokenizer`, `depth_max = 128`, `number_max = 64`):
     streaming piece-by-piece JSON tokenization, `\uXXXX` escape resolution (so `"mod\u0065l"`
     canonicalizes to `"model"`), and lone UTF-16 surrogate replacement + counting (`lone_halves`).
   - `engine/src/helper/decoders/walk.zig:51` (`Walker`): array-elided key path stack (`<= 128`
     enum keys), `u128` per-object bitmask catching duplicate keys (`twice`), `indexAt(depth)` array
     counters, `keyText()` dynamic key access, and zero-copy `captureRaw()` subtree byte streaming.
   - `engine/src/helper/decoders/shown.zig:55` (`Shown`): terminal/record-safe escaping of C0/C1,
     bidi, zero-width, and non-UTF-8 bytes.

2. **Vendor-specific logic (~2,620 LoC across `anthropic.zig`, `responses.zig`, `chat.zig`,
   `gemini.zig`, `tools.zig`, plus hardcoded hosts/claims in
   `engine/src/helper/runner/managed_net.zig:37` and
   `engine/src/helper/adapters/decoders_adapter.zig:204`):**
   Every computation across all four decoders reduces to **five strictly non-Turing operations**
   over `walk.Walker` events with **0 heap allocations** and **< 2 KiB of fixed struct state**:
   - **Route & path-template matching:** URL path suffix (`/v1/messages`, `/responses`,
     `:generateContent`) and path segment capture (`/models/{model}:generateContent` in
     `gemini.zig:459`).
   - **Envelope path unwrapping:** Treating `.message.*` in Anthropic `message_start`
     (`anthropic.zig:141`) or `.response.*` in OpenAI/Gemini streams (`responses.zig:153`,
     `gemini.zig:114`) as root paths.
   - **Bounded string classification (`O(len)`):** Exact set membership (`isOneOf`), prefix/suffix
     (`startsOneOf`, `endsWith`), prefix + digits (`versioned(w, "bash_")` in `tools.zig:157`), and
     ASCII case-insensitive substring/suffix (`searchModel` in `tools.zig:264`).
   - **Per-container reduction with fail-closed ambiguity tracking:** Accumulating 2–4 sibling
     fields inside an array element (`tools[]` reading `type` + `name` + `environment.type`;
     `messages[].content[]` reading `type == "tool_result"` + `tool_use_id` + `raw_bytes`; Gemini
     `parts[]` adding `text_bytes` to `reasoning` on container end iff `thought == true` in
     `gemini.zig:153`). Crucially, `tools.zig:75-140` tracks whether a field was written twice,
     given a non-string, or truncated (`cut`), forcing classification to `.unknown` (fail-closed).
   - **Cross-event stream registers (fixed size):** Dedup slots (`said_id`, `said_model`,
     `said_stop` — `Text(128)`), monotonic `u64` counters (`reasoning`, `messages`, `declared`),
     and a 64-bit open-call bitmask (`open: u64` in `anthropic.zig:65`, `chat.zig:63`) to correlate
     interleaved streaming tool-call deltas by `index`.

**Verdict on computational power:** Lightweight extensions never need Turing-completeness,
unbounded loops, heap allocation, or raw wire parsing:

1. Unbounded loops are an anti-feature in a wire decoder (every chunk must run in statically
   bounded O(1) steps per token).
2. DOM-based evaluators fail on real agent traffic: `engine/src/helper/boundary/relay.zig:60`
   supports **32 MiB** held model requests (`request_hold_max`, e.g. multimodal turns carrying
   base64 screenshots) and **1 GiB** streaming replies. `walk.Walker` streams 32 MiB in zero heap
   allocations.
3. Letting extensions bring their own JSON/HTTP parsers creates **parser-differential bypasses**
   (`{"type":"custom","ty\u0070e":"web_fetch_20250910"}` or lone UTF-16 surrogates read differently
   by extension vs upstream API).

## 2. Architectural comparison (top 4 contenders)

Critical threat boundary in `ravine-helper`: `engine/src/helper/boundary/relay.zig:94` (`Applied`)
holds that computer's plaintext secret values in memory for placeholder swapping and reply
redaction, and `engine/build.zig:102-111` mandates Zig runtime safety (`-Doptimize=safe`).

| Dimension | A. Boundary Stream Automaton + VM Tier 2 *(Recommended)* | B. Out-of-Process Seatbelt WASM (`sandbox_init` + Pure-Zig / C WASM) | C. Bounded DOM Expression VM (CEL / Cedar / Starlark) | D. Minimal / Shared Linux Micro-VM (`libkrun`) |
|---|---|---|---|---|
| **How it works** | Canonical wire tokenizers in `boundary/` feed a load-time-verified, loop-free (DAG), zero-alloc Zig register bytecode VM; heavy stateful extensions still use `libkrun` VMs | Dedicated macOS `kSBXProfilePureComputation` helper (zero secrets in RAM) running fuel-metered WASM over SHM ring / socketpair | Evaluate non-Turing expressions (CEL/Cedar) or frozen Starlark over parsed request/event JSON ASTs | Alpine/busybox `libkrun` VM per extension (or multi-tenant shared VM) over vsock |
| **True security boundary** | Mathematical + `--release=safe`: zero pointers in VM state (integer slot indices into fixed `[4096]u8` struct), DAG-proven termination (`<= 256` ops/event), sees only pre-swap/post-redaction placeholders, last-mile `valuesSet` scan on outputs, 0 parser differentials | Strong OS address-space isolation from secrets (if out-of-process; in-process C/JIT WASM breaks W^X `MAP_JIT` and exposes `Applied` secrets), **but vulnerable to parser differentials** because each `.wasm` bundles its own JSON/HTTP parser | Safe from infinite loops, **but** DOM materialization of 20–32 MiB requests creates severe allocation/GC DoS inside `ravine-helper` | Hardware hypervisor boundary (`Hypervisor.framework`), zero secret exposure, **but** still suffers parser differentials if parsing wire formats inside guest |
| **Streaming latency & RAM** | ~50–150 ns/event (0 ns on skipped JSON subtrees via `u128` key bitmask); ~2–4 KiB fixed RAM/stream, 0 heap allocs | ~15–40 us/chunk IPC + SHM ring backpressure; 64 KiB–1 MiB linear memory per stream; cross-process protocol requires crash/timeout recovery | 5–40 ms and 40–100 MiB transient heap on a 20 MiB multimodal request; awkward state threading across SSE chunks | 100–500 us/call vsock + guest schedule; 40–80 MiB idle RAM per VM (10 extensions = 400–800 MiB) |
| **Zig 0.17.1 & repo fit** | ~1,500 LoC pure `.libc = false` Zig, 0 external dependencies, compatible with `source_check.zig`, `oom_test.zig`, `fuzz_test.zig` | C WASM (WAMR/wasm3) adds 50k–150k LoC unsafe C; pure-Zig WASM interpreter is ~3,500 LoC + host ABI + SHM IPC supervisor | 5k–15k LoC Zig interpreter + dynamic AST arena allocator | 0 new engine deps, reuses `libkrun`, high operational weight |
| **Ravine plan invariants** | 100% readable plain files (`shipped-as-readable-files.md:28`); preserves exact `Fact`/`Rule` vs `Opinion`/`Precaution` line | Violates `shipped-as-readable-files` (`.wasm` binaries are unaudited binary content) unless `Ravine.app` ships a compiler toolchain; blurs `Fact` vs `Opinion` | Readable text, weak fit for streaming SSE transducers | Readable files; shared VM breaks `extension-registration` (identity = computer) |
| **Author ergonomics** | 25–60 lines of declarative spec; hostile-JSON duplicate-key/type smuggling handled automatically by VM slot types | Multi-file Rust/TinyGo/Zig project + WASM SDK + build step + manual streaming JSON parser & smuggling defense | Easy for 1-line header predicates; painful for interleaved SSE tool deltas | Easy for 40-line Python/Node classifiers; overkill for presets/decoders |

## 3. Architectural blueprint: Two-tier "Structured BPF"

Ravine keeps **one** execution sandbox for arbitrary code — a `libkrun` Linux **computer** — and
makes **declarative specifications** expressive enough to handle all wire decoding, synchronous
fact rules, presets, and panels with **zero VM and zero WASM**:

1. **Five canonical zero-alloc wire readers in `boundary/` (100% `mechanism-not-use`):**
   `boundary/` owns decompression, TLS, secret swap/redaction, and five small `.libc = false`
   streaming tokenizers that emit the same `walk.Event` stream (`begin`, `end`, `scalar`, `twice`,
   `raw`, `doc_end`, `unreadable`):
   - `http_head` (already in `engine/src/helper/boundary/http1.zig`, plus strict path-segment
     normalization)
   - `json` / `sse` / `ws_json` (already in `json.zig`, `sse.zig`, `walk.zig`)
   - `jwt_claim` (~90 LoC generalized from `decoders_adapter.zig:218-310`: canonical base64url JWT
     payload -> `walk.Walker`)
   - `form_urlencoded` (~100 LoC streaming `key=value&...` -> `walk.Event`, covering Stripe & AWS
     Query APIs)
   - `git_pktline` (~110 LoC reading `application/x-git-receive-pack-request` ref-update lines
     `<old> <new> <ref>` up to `0000` without buffering the binary packfile) and `graphql_op`
     (~250 LoC extracting de-aliased root fields from `query` + `operationName`).

2. **Load-time verified stream-transducer VM (`vm.zig`, ~1,500 LoC `.libc = false` Zig 0.17.1):**
   When an extension is loaded, Zig compiles its readable `decoder` spec into an immutable
   `Program` and statically verifies:
   - **Dynamic `u8` key interning + subtree skip mask:** Maps the extension's named field keys
     (`<= 128`) directly onto `walk.Walker`'s `u128` duplicate-key bitmask. While walking a 30 MiB
     request body, any JSON subtree whose key path cannot match a handler is skipped in native Zig
     without entering the VM.
   - **First-class 4-state `TextSlot` lattice (`absent -> one(slice, cut) -> unclear`):** Writing a
     slot twice in the same container (duplicate JSON keys) or receiving a non-string JSON token
     automatically transitions the slot to `unclear`. Every `classify` block requires an `else /
     unclear` arm (defaulting to `.unknown` / fail-closed), giving any extension the exact
     hostile-JSON smuggling immunity of `tools.zig:75-140`.
   - **DAG-only control flow & static bounds:** Forward-only jumps (`target > pc`), max 256
     instructions per matched event, fixed per-stream `StreamState` (`<= 4 KiB`: scalar
     `u64`/`bool`/`bitset64` slots + `[2048]u8` text pool), zero pointers, zero heap allocation at
     runtime.
   - **Secret isolation by dataflow + last-mile check:** Runs strictly on pre-swap request bytes
     (placeholders only) and post-redaction reply bytes, with all emitted record lines still
     passing `relay.zig:101`'s `valuesSet` scanner.

3. **Synchronous fact rules & `USER_NOTIF` escalation to Tier 2 VMs:**
   - Request decoding emits typed items (`model_call.tool_declared`, `git.ref_update`,
     `graphql.root_field`, or `ext.<id>.*`) before `finishRequest()`, so synchronous boundary
     checks execute as exact rules (`allow | hold | deny`) in < 1 us before a single byte is
     forwarded.
   - For heavy Tier 2 extensions that ship a `libkrun` Linux VM (`transaction-guard`,
     `whose-instruction-a-call-follows`), a Tier 1 filter in the same manifest acts as a
     `seccomp-bpf` pre-filter — waking `transaction-guard`'s VM only when
     `rpc.method == "eth_sendRawTransaction"` instead of on every `eth_call`.

4. **Engine-side declarative panel projections (zero VM, App + CLI parity):**
   - `ravine-helper` writes the decoded items to `record.sock`.
   - `ravine-engine` evaluates the manifest's declarative `panels` fold (`count`, `sum`, `last`,
     `ratio`, static lookup-table join for token pricing) over the record, serving typed widget data
     (`summary`, `table`, `list`) identically to `Ravine.app` and `ravine` CLI.

## Concrete example: The shipped `anthropic` extension

### `extensions/anthropic/manifest.json`

```json
{
  "id": "anthropic",
  "name": "Anthropic",
  "presets": {
    "hosts": ["api.anthropic.com"],
    "read": ["api.anthropic.com"],
    "secrets": [
      {
        "template": "anthropic-api-key",
        "hosts": ["api.anthropic.com"],
        "places": ["header:x-api-key", "authorization:Bearer"],
        "known_prefix": 13
      }
    ]
  },
  "decoders": ["messages.rvn"],
  "rules": [
    {
      "id": "allow-anthropic-web-search",
      "when": {
        "host": "api.anthropic.com",
        "fact": "tool_declared",
        "kind": { "versioned_prefix": "web_search_" }
      },
      "action": "allow"
    },
    {
      "id": "hold-anthropic-web-fetch",
      "when": {
        "host": "api.anthropic.com",
        "fact": "tool_declared",
        "kind": { "versioned_prefix": "web_fetch_" }
      },
      "action": "hold",
      "ask": "Allow provider-side web_fetch on api.anthropic.com?"
    }
  ],
  "panels": [
    {
      "id": "anthropic-traffic",
      "title": "Anthropic Calls",
      "where": "traffic",
      "from": { "format": "anthropic-messages" },
      "widgets": [
        {
          "kind": "summary",
          "items": [
            { "label": "Calls", "value": { "op": "count" } },
            { "label": "Input", "value": { "op": "sum", "field": "tokens.input" } },
            { "label": "Cache Read", "value": { "op": "sum", "field": "tokens.cache_read" } },
            { "label": "Output", "value": { "op": "sum", "field": "tokens.output" } }
          ]
        },
        {
          "kind": "table",
          "group_by": "model_answered",
          "order_by": { "column": "output_tokens", "dir": "desc" },
          "columns": [
            { "id": "model", "label": "Model", "value": { "op": "key" } },
            { "id": "calls", "label": "Calls", "value": { "op": "count" } },
            { "id": "cached", "label": "Cached", "value": { "op": "sum", "field": "tokens.cache_read" } },
            { "id": "output_tokens", "label": "Output", "value": { "op": "sum", "field": "tokens.output" } },
            { "id": "provider_tools", "label": "Provider Tools", "value": { "op": "count_where", "field": "tool_call.runs", "eq": "provider" } }
          ]
        }
      ]
    }
  ]
}
```

### `extensions/anthropic/messages.rvn`

```text
decoder anthropic-messages {
  route path ends_with "/v1/messages" framing [json, sse]

  request {
    state doc {
      messages: counter
      declared: counter
      tool_kind: text(64)       # 4-state lattice: absent | one | cut | unclear
      tool_name: text(128)
      blk_type: text(32)
      blk_id: text(128)
      blk_bytes: counter
    }

    twice [model, stream, max_tokens, thinking, output_config, effort,
           speed, service_tier, messages, tools, budget_tokens, mcp_servers, plugins]

    on string "model" -> {
      emit fact model_asked(value)
      if value.cut        -> declare_tool(unknown, "model", "")
      if is_search(value) -> declare_tool(provider, "search_model", "")
    }
    on bool   "stream"                 -> emit fact stream(value)
    on uint   "max_tokens"             -> emit fact max_output(value)
    on string "thinking.type"          -> emit fact thinking(value)
    on uint   "thinking.budget_tokens" -> emit fact thinking_budget(value)
    on string "output_config.effort"   -> emit fact effort(value)
    on string "speed" | "service_tier" -> emit fact speed(value)
    on string "metadata.user_id"       -> emit account client_tag(value)

    # Tool declarations: non-objects, duplicate `type`, or cut `type` fail closed to `unknown`.
    on element_malformed "tools"      -> declare_tool(unknown, "", "")
    on begin_object "tools[]"         -> reset [tool_kind, tool_name]
    on value  "tools[].type"          -> slot tool_kind = value
    on string "tools[].name"          -> slot tool_name = value
    on end_object "tools[]" -> {
      let runs = classify tool_kind {
        absent                                                       => program
        eq ["custom"]                                                => program
        versioned ["bash_", "text_editor_", "computer_", "memory_"]  => program
        prefix ["web_search_", "web_fetch_", "code_execution_",
                "mcp_toolset", "tool_search_tool_"]                  => provider
        unclear | cut | else                                         => unknown
      }
      declare_tool(runs, tool_kind.or_empty, tool_name)
    }

    on begin_object "messages[]"                 -> add messages 1
    on begin_object "messages[].content[]"       -> reset [blk_type, blk_id, blk_bytes]
    on string "messages[].content[].type"        -> slot blk_type = value
    on string "messages[].content[].tool_use_id" -> slot blk_id = value
    on raw_bytes "messages[].content[].content"  -> add blk_bytes raw.len
    on end_object "messages[].content[]" -> {
      if blk_type == "tool_result" -> emit account tool_result(blk_id, blk_bytes)
    }

    on doc_end -> {
      emit account messages(messages)
      emit fact tools(declared)
    }
  }

  reply {
    unwrap_prefix "message"
    state stream { open: bitset(64), reasoning: counter }
    state doc    { ev: text(40), idx: uint, kind: text(32), id: text(128), name: text(128), told: flag }

    on root string "type" -> slot ev = value
    on root uint   "index"-> slot idx = value
    on string "id"                                               -> emit fact reply_id(value)
    on string "model"                                            -> emit fact model_answered(value)
    on string "stop_reason" | "delta.stop_reason"                -> emit fact stop(value)
    on string "usage.service_tier"                               -> emit fact tier_answered(value)
    on string "error.type"                                       -> emit fact failure(value)
    on uint   "usage.input_tokens"                               -> emit fact tokens(input, value)
    on uint   "usage.output_tokens"                              -> emit fact tokens(output, value)
    on uint   "usage.cache_read_input_tokens"                    -> emit fact tokens(cache_read, value)
    on uint   "usage.cache_creation_input_tokens"                -> emit fact tokens(cache_write, value)
    on uint   "usage.cache_creation.ephemeral_5m_input_tokens"   -> emit fact tokens(cache_write_5m, value)
    on uint   "usage.cache_creation.ephemeral_1h_input_tokens"   -> emit fact tokens(cache_write_1h, value)

    on begin_object "content[]" | "content_block"      -> reset [kind, id, name, told]
    on string "content[].type" | "content_block.type"  -> slot kind = value
    on string "content[].id"   | "content_block.id"    -> slot id = value
    on string "content[].name" | "content_block.name"  -> slot name = value

    on raw_bytes "content[].input" -> {
      tell_call_once(array_index(1), kind, id, name)
      emit fact tool_input(array_index(1), raw)
    }
    on string_piece "delta.partial_json" -> emit fact tool_input(idx, piece)
    on string_piece "delta.thinking" | "delta.signature" | "content_block.thinking"
                  | "content_block.signature" | "content_block.data"
                  | "content[].thinking" | "content[].signature" | "content[].data" -> add reasoning piece.len

    on doc_end -> {
      if ev == "content_block_start" and kind ends_with "tool_use" -> tell_call_once(idx, kind, id, name)
      if ev == "content_block_stop"  and open.clear(idx)           -> emit fact tool_call_end(idx)
    }
    on stream_end -> if reasoning > 0 -> emit fact reasoning_bytes(reasoning)
  }
}
```

## Migration proof and honest limits

- **Lockstep differential-fuzz proof before deleting core code:** Before removing `anthropic.zig`,
  `responses.zig`, `chat.zig`, `gemini.zig`, `tools.zig`, `managed_net.zig:37`, and
  `isOpenAiHost` in `decoders_adapter.zig:278`, run `engine/src/helper/decoders/fuzz_test.zig`
  asserting byte-for-byte identical outputs between the current Zig structs and `vm.zig` executing
  the four shipped extension manifests.
- **Not general compute (by design):** Tier 1 cannot check Git fast-forward ancestry (requires
  commit graph on disk), simulate EVM state (`transaction-guard`), or run LLM semantic checks
  (`said-compared-with-done`). Those belong in Tier 2 (`libkrun` Linux VMs), optionally
  pre-filtered by Tier 1.
- **New wire encodings require a core tokenizer once:** JSON/SSE/WS, URL-encoded forms, JWT claims,
  GraphQL, and Git `pkt-line` cover ~98% of developer/agent HTTPS APIs. Binary wire protocols (e.g.
  gRPC Protobuf over HTTP/2 or Postgres v3 wire) require adding a generic framing reader to
  `boundary/` once.
- **Fixed per-stream capacities:** String slots truncate at fixed sizes (`128`–`256` B with
  `cut=true`), and open concurrent tool calls per reply cap at 64 (`u64` bitmask) — identical to
  the limits Ravine's hand-written decoders already enforce.
