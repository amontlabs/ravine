# Which costs of Ravine's own processes have a target

## The choice

An agent's part, 22 November 2026. Claude Code in main makes 200 model calls in an hour, and each
one passes through Ravine, which reads it. Ravine's own programs on your Mac use memory and processor
all the while, even when every computer is idle.

The options:

- Targets that hold (recommended). Each program Ravine adds gets a target for its memory, processor,
  disk writes and the wait it adds, written before it is built and measured on a named machine. A
  change that misses a target does not go in. When a target cannot be met without you seeing less or
  waiting longer, you choose. It costs slower work on Ravine, and features that wait until they meet
  their target or are redesigned.
- Targets as a guide. The same targets are measured and shown, and a change that misses one goes in
  with a note, to be tuned later. It costs weight that grows a few milliseconds at a time: each
  model call and each idle hour cost a little more, and nobody chose it.

Recommended: targets that hold. polarzero asked on 21 November that anything of Ravine's be as light as
possible, and a target holds the weight down only if missing it stops the change.

## Notes

Agent, 22 November 2026, from Guillotine and guillotine-mini (evmts), two Zig codebases by one
maintainer.

- `speed-budgets` covers fork, start, checkpoint and an idle computer's memory. This covers the
  processes Ravine adds on top, as `ravine-is-light` asks.

## Single interface PASS targets (R6)

| Gate | PASS target |
|---|---|
| **G2 (macOS memory)** | Settled `phys_footprint` <= 200 MiB (<= Blood + 120 MiB); fling peak <= 700 MiB, settled within 15 s; tray <= 30 MiB; cycle-100 minus cycle-5 <= 5 MiB; 8 h slope after hour 1 <= 0.5 MiB/h |
| **G3 (macOS smoothness)** | 120 Hz: >= 115 fps, p99 <= 10 ms; 60 Hz or missing preference: >= 58 fps, p99 <= 18 ms; both: late <= 0.2%, 0 stalls > 33 ms, 0 blank rows |
| **G4 (start and idle)** | Warm launch <= 400 ms Mac / <= 600 ms Linux; 0 white frames; idle CPU <= 0.1% Mac / <= 0.5% Linux; <= 5 wakeups/s; 0 animation frames at rest |
| **G6b (optional Linux WebKitGTK)** | <= 320 MiB PSS; p99 <= 20 ms; idle <= 0.5%; overlay error < 1 px |
| **G7 (`appcore.wasm`)** | <= 1.5 MiB gzipped; 100,000-row index <= 150 ms; hard <= 128 MiB budget (`memory_budget_exceeded` on exhaustion, 0 traps) |

## From Guillotine

Agent, 22 November 2026. Lessons from Guillotine and guillotine-mini (evmts) that apply to this
entry, for
whoever builds it.

- **Pay fixed costs once per batch.** Add up known costs for a whole batch and handle variable costs
  apart. Gather several statistics in one pass. The recorder writes lines in batches, compresses in
  blocks and counts sizes as it goes.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/docs/dev/GAS-METERING.md?plain=1#L594))
- **Hot fields together, cold ones apart.** Group the fields read on every step, put rarely read
  ones after them, and mark only truly rare branches as cold. `engine-shape` leaves memory layout
  out of the core, rightly at its size. This belongs in the helper and the recorder, where data
  flows.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/src/evm.zig#L134))
- **Memory by lifetime, with a cap on what is kept.** Use an arena for allocations that end
  together, give a nested call its own, clear while keeping capacity, and cap what is kept for
  reuse. For the helper, the recorder and the client, which allocate. The core allocates nothing
  after start.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/src/evm.zig#L211))
- **Allocate nothing until it is needed.** An empty container allocates nothing until used, and an
  empty source is never copied. An idle computer's helper holds no buffers it is not using. The core
  is the exception: it allocates everything at start.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/src/storage/journal.zig#L45))
- **Bounded caches that report their hit rate.** A cache of external fetches has a fixed size, and
  exposes hit and miss counts so its size can be tuned.
  ([source](https://github.com/evmts/guillotine-mini/blob/edafd394bc0aa48a9691b037da36b6f36525121a/src/storage_injector.zig#L9))

## From Uphill

Agent, 30 November 2026. Lessons from Uphill (wevm/uphill) that apply to this entry, for whoever
builds it.

- **Derive each target from hardware physics first.** Estimate the floor from the four resources
  (network, storage, memory and compute, each in bandwidth and latency) before setting a target
  number, so targets reflect what the machine can do rather than a guess.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/SKILL.md#L20))
- **Never benchmark time alone, and never collapse surfaces into one total.** Measure latency,
  memory, disk writes and size in the same run so a speedup cannot hide a memory or disk regression,
  and report each operation or surface as its own item rather than one sum.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/SKILL.md#L128))
- **Plant a fault in every benchmark once.** Apply `check-must-catch-a-fault` to benchmarks too:
  inject a deliberate sleep or extra allocation once and confirm the benchmark fails its target
  before trusting it.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/SKILL.md#L24))
