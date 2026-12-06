# Zean and Zig code-level proofs (6 December 2026)

An agent's technical note, 6 December 2026. This report evaluates code-level deductive verification for Skerne's Zig `0.17.1` engine, taking Rust's Verus (`verus-lang/verus`) as the baseline and comparing the two current Zig tools, **Zean** (`okcontract/zean`) and **KERN** (`newmathphys/kern`). It records why Skerne does not adopt any of them right now, why Zean is the one tool worth watching, and the specific functions and conditions that would justify a future Zean trial.

## What was found

### Where code-level proof sits in Skerne's checking plan

Skerne already separates five ways of checking in [`plan/checking/decisions/four-ways-to-check.json`](../../plan/checking/decisions/four-ways-to-check.json) and [`plan/checking/decisions/protocol-model-before-code-v2.json`](../../plan/checking/decisions/protocol-model-before-code-v2.json) (both taken under the earlier working name Silo):

- runtime assertions in `engine/src/core/invariants.zig` (`State.check()`) and directory rules enforced by `engine/check/source_check.zig`;
- deterministic simulation testing (`sim`, `sim-tiny`, `loop-sim`, `storage-sim`, `helper-sim`, `matcher-sim`), allocation-failure sweeps (`engine/test/oom_test.zig`, `engine/test/server_oom_test.zig`), hostile OS tests and fuzzing (`engine/test/fuzz_test.zig`);
- bounded exhaustive testing in Zig (`engine/sim/explore.zig`), running the real core over every sequence of calls up to a small bound where call order matters;
- upfront TLA+ and TLC models for cross-process protocols, multi-step crash recovery, racing actors and temporal liveness, committed as frozen dated evidence under `research/` and never run in CI;
- code-level proof, explicitly parked as "at most one small function, later".

Every permanent check of `engine/` is written in Zig and runs the real code. Nothing in a second language is maintained beside `engine/` or run in CI (`protocol-model-before-code-v2`), and results are stated as the runs covered rather than as "proven" (`how-results-are-said`).

### Verus, Zean and KERN compared

| | **Verus** (`verus-lang/verus`) | **Zean** (`okcontract/zean`) | **KERN** (`newmathphys/kern`) |
| --- | --- | --- | --- |
| **Target language** | Rust | Zig `0.17.1` | Multi-language comments (Zig `0.17`, C, Python, Rust) |
| **Mechanism** | Inline Rust specs (`requires`/`ensures`), linear ghost types and lemmas discharged by Z3 | Captures Zig `ReleaseFast` AIR from an instrumented Zig compiler, translates supported functions into executable Lean 4 models, and checks `Std.WP`/`vcgen` proof obligations in Lean 4 | Translates `@kern:requires` and `@kern:ensures` comments on straight-line branches (`if`/`else` to SMT `ite`) into Z3 queries, and re-checks Z3 proof DAGs natively in Zig |
| **Loops and memory** | Full support: loop invariants, aliasing via Rust ownership, `unsafe`, concurrency | Supported only inside narrow translation profiles (`scalar`, `memory`, `loops`, `aggregate`, `word-bytes`, `word-byte-loops`, `calls`, `call-loops`, `nested-calls`) | Reports `SKIP` on loops (even simple ones like `sum_to_n`); no general slice/heap memory model; `--xray` skips 60–80%+ of unannotated functions on real repositories |
| **Spec and proof workflow** | Inline in Rust; Z3 automates routine steps (typically ~5:1 to 6:1 lines of proof to code in systems evaluations) | Separate handwritten Lean 4 files (`leanprover/lean4:v4.35.0`); manual contracts, loop invariants and proof tactics (`air_vcgen`, `air_finish`) | Inline comment annotations plus `contracts.lock.json` contract-fingerprint locking |
| **Toolchain cost** | Custom Verus driver plus Z3 | Instrumented Zig compiler to capture AIR on edited code (retained captures avoid it only for checked-in demos), plus pinned Lean 4 via `elan` | Single Zig binary plus Z3 |
| **Maturity and real use** | Mature research and industry tool (Microsoft Research, AWS Nitro components, Asterinas OS kernel modules) | Open-sourced November 2026 by OKcontract Labs (from `oksolc`, a Solidity compiler in Zig). Explicitly described as an incomplete model. Already used by `evmts/guillotine` on isolated kernels (`src/core/verified_ops.zig` via `zig build verify-zean`, noted in [`2026-12-03-guillotine-transaction-guard`](../2026-12-03-guillotine-transaction-guard/README.md)) | Early AI-agent verification gateway; not a general systems verifier |

### Why Verus and KERN do not fit Skerne

- **Verus is Rust-only.** Skerne's engine is Zig `0.17.1` (`engine/build.zig.zon`). The only Rust code Skerne carries is its patch stack on upstream `libkrun` (`vm/libkrun/patches/`), which is hypervisor and C-FFI glue that Verus cannot drop onto without rewriting around upstream code.
- **KERN skips real Skerne functions.** Concrete examples from `engine/src/helper/boundary/`:
  - `namesInside`, `gives`, `stillAllows` and `digestOf` in `engine/src/helper/boundary/policy.zig` all iterate over slices (`[]const u8`, `[]const Held`, `[]const Secret`) and call `std.mem`, `std.ascii` or SHA-256.
  - `Redactor.content`, `Redactor.release` and `Redactor.viewFloor` in `engine/src/helper/boundary/redact.zig` loop over ring buffers and slice extents.
  KERN reports `SKIP` on loops and cannot model these functions. The loop-free arithmetic and bounds checks KERN can discharge are already handled in Skerne by Zig `ReleaseSafe`, `engine/src/core/checked.zig`, `engine/check/source_check.zig` and the simulators, without adding Z3.

### Why Zean is not adopted right now

Zean is the only real Zig code-level verification tool found in this survey because it operates on Zig's actual compiler AIR rather than regexes or comment scraping, and because it targets the exact Zig version Skerne uses (`0.17.1`). Three concrete gaps keep it out of Skerne today:

1. **Real Skerne functions sit outside its current AIR profiles.** Even small boundary functions such as `policy.decide` (`engine/src/helper/boundary/policy.zig`) and `Redactor.release` / `viewFloor` (`engine/src/helper/boundary/redact.zig`) rely on `std.mem`, `std.ascii`, tagged unions, error unions, slices of structs and callbacks (`ViewFeed`, `ViewSink`). Feeding them to Zean today would require extracting and rewriting restricted sub-kernels.
2. **Toolchain and maintenance cost.** Checking modified Zig code requires building or carrying an instrumented Zig compiler plus a pinned Lean 4 toolchain (`v4.35.0`) and maintaining handwritten Lean proofs as code changes. That directly conflicts with `protocol-model-before-code-v2` (no second language maintained beside `engine/` or run in CI).
3. **Skerne's recent bugs sit elsewhere.** The bugs caught in the December 2026 audits and TLA+ trials were cross-process crash-recovery orderings (such as scrubbing a forked disk before rather than after laying checkpoint deltas, in `plan/going-back/features/forking-a-computer.md`, or source-to-recorder line counting in `protocol-model-before-code-v2.md`) and OS edges outside any pure function (closed standard file descriptors, removed lock files, FIFOs in place of files and `SIGTERM` mid-start in `core-and-its-loop-simulated.md`). Code-level proofs do not catch wrong OS assumptions, missing crash transitions or incomplete specs.

## Why Zean stays interesting for Skerne later

Zean matches the exact slot `four-ways-to-check` left open ("at most one small function, later") and has one strong reference point in the ecosystem Skerne already watches: `evmts/guillotine` isolates small, pure, frozen arithmetic kernels into one dedicated file (`src/core/verified_ops.zig`) and proves them with Zean and Lean 4 (`zig build verify-zean`) without asking Zean to swallow the whole codebase.

That pattern fits Skerne only on small, pure, high-consequence functions whose inputs are unbounded (so bounded exhaustive tests cannot cover every byte sequence and fuzzers can miss crafted inputs), once their behavior freezes:

| Candidate in Skerne | Target file | Property an unbounded proof would add beyond fuzzing and bounded search |
| --- | --- | --- |
| **Rule evaluation** | Not built yet (`plan/rules/`) | `deny-beats-hold-beats-allow`, default-deny and `rule-order-never-matters` for arbitrary rule sets, not only bounded tables. |
| **Streaming redactor hold-back window** | `engine/src/helper/boundary/redact.zig` (`release`, `viewFloor`, `holdFrom` arithmetic) | Proving that for every chunking pattern and escape expansion, `release` never discards an extent a live match can still reach (`lost == false`). |
| **Secret placeholder swap** | `engine/src/helper/boundary/swap.zig` | `secret-swap-keeps-the-request`: every byte outside declared edit spans leaves unchanged, and no secret value is substituted for a wrong computer, host or undeclared place. |
| **Boundary connection policy** | `engine/src/helper/boundary/policy.zig` (`decide`, `namesInside`) | Exhaustive case coverage over all `NetworkMode`, `Ask` and suffix combinations without relying on bounded tables. |

### Conditions for running a first Zean trial

Revisit Zean only when **both** of the following hold:

1. **The target function is frozen.** The rule evaluator is built and settled, or the boundary redactor / swap core has stopped changing week to week.
2. **The proof stays bounded in scope.** Either Zean supports normal Zig structs, slices and unions cleanly enough to ingest a small isolated kernel (following Guillotine's `verified_ops.zig` pattern) without distorting `engine/`, and the first trial is run as a one-off dated evidence study under `research/` (like upfront TLA+ trials) before ever proposing a change to `protocol-model-before-code-v2` to put Lean in CI.

## What this changes in the plan

Nothing changes in `plan/` today.

| Entry id | Relationship |
| --- | --- |
| `four-ways-to-check` | Already holds the right position ("Proof for at most one small function, later"). Zean is the candidate to try if and when Skerne exercises that slot. |
| `protocol-model-before-code-v2` | Stays in force: no Lean files under `engine/` and no Zean/Lean step in `tools/ci/check.sh`. A future trial would land as dated evidence under `research/` first, and would need a new decision replacing `protocol-model-before-code-v2` only if Skerne ever wanted CI-enforced Lean proofs. |
| `how-results-are-said` | Stays in force: even if one isolated kernel is checked with Zean later, Skerne states the exact function and assumptions checked rather than claiming the product is "proven". |

## What was not verified

- Repository files read directly on 6 December 2026: `plan/checking/decisions/four-ways-to-check.{json,md}`, `plan/checking/decisions/protocol-model-before-code-v2.{json,md}`, `plan/checking/decisions/model-tool.md`, `plan/checking/decisions/engine-checks-in-zig.md`, `plan/checking/decisions/core-simulator.md`, `plan/checking/decisions/core-and-its-loop-simulated.md`, `plan/checking/decisions/how-results-are-said.md`, `guides/engineering.md`, `engine/build.zig.zon`, `engine/src/core/moves.zig`, `engine/src/helper/boundary/{policy,swap,redact}.zig`, `vm/libkrun/patches/`, and `research/2026-12-03-guillotine-transaction-guard/README.md`.
- Every claim about Verus (`verus-lang/verus`), Zean (`okcontract/zean`), KERN (`newmathphys/kern`) and Guillotine's `src/core/verified_ops.zig` / `zig build verify-zean` setup came from web searches of their public GitHub documentation, blog posts and papers on 6 December 2026.
- Neither `okcontract/zean` nor `newmathphys/kern` was cloned, built or executed locally against Skerne's Zig `0.17.1` source files, and Guillotine's `src/core/verified_ops.zig` was not read line by line. Before starting any future Zean trial, clone `okcontract/zean` and test its AIR capture directly on one small extracted Skerne function (such as `policy.decide` or `redact.zig`'s extent release math) to measure real proof-to-code effort and compiler friction.
