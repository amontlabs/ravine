# Engine checks and feature contracts

Read this before changing `engine/`, writing seam contracts, or marking a feature `built`.

## Engine checking loop

What is added to the engine meets every check it already has. `tools/ci/check.sh engine` runs
them in order, and each one reaches new code by itself:

- a field or an id added to the state does not compile until `core/invariants.zig` classes it,
  and `State.check()` holds every state between two inputs to it;
- `zig build sim` and `zig build sim-tiny` run the core on random histories and bounded state-space
  search, checking exact transition, refusal, accepted-reply and liveness laws against a zero-hit
  coverage gate; `sim-tiny` uses limits so small that every table fills;
- `zig build loop-sim` runs the server's own runtime (`loop/runtime.zig`: the store, the
  record, the vault, and the order every input goes through) on a simulated disk. It fails,
  drops or crashes each call the runtime makes in a scripted history, runs random histories,
  and runs histories twice with two values of each secret. It checks nine properties, among
  them that nothing acknowledged is lost, that no write holds a value the running process was
  given, as it is, JSON-escaped or in base64 of either alphabet with or without padding, and
  that the record is the same byte for byte whatever the values;
- `test/oom_test.zig` fails in turn every allocation of the entry points its first comment
  names, a test of `loop/server.zig` does the same for its answers to reads and exports, and
  `test/server_oom_test.zig` for the server on its socket, each step's allocations failed one
  at a time and from one on;
  `test/fuzz_test.zig` fuzzes the parsers and the redaction its first comment names, and runs
  each on its corpus in every `zig build test`;
- `zig build check-source` holds each file of `src/` to the rules of its directory, and fails
  on a test that nothing runs;
- `tools/ci/check.sh engine` fails when a module whose tests run ran none, or when the number
  of test steps that ran is not the number of such modules in `build.zig`.

Other rules:

- **A test runs only when something runs its file.** A file's tests run when `build.zig` lists
  the file as a module whose tests run, or when a test of a file that runs names it with
  `_ = file;`, through an `@import` of its path, in the same module. For example,
  `core/core.zig` holds `test { _ = invariants; }`. A file of another module named through
  `@import("module")` runs none of its tests. The source check fails on a file whose tests
  nothing reaches.
- **A check counts once it has caught a fault put in on purpose.** A new rule of the source check
  comes with its file in `check/planted/`, and a new property of a simulator with its planted
  fault.

## Feature contracts, scenarios, and parametric checks

Ravine verifies features in five layers so subsystem unit tests and `MockDriver` checks never hide
broken cross-component seams:

1. **Protocol models (upfront TLA+).** Multi-process protocols, crash recovery, racing actors, and
   temporal liveness run through `tools/tla/tlc` before implementation and freeze under
   `research/` ([`guides/protocol-models.md`](protocol-models.md)).
2. **Subsystem invariants and fuzzing.** `zig build test`, `zig build check-source`, the six DST
   simulators (`engine/sim/`), OOM sweeps, and parser fuzzers prove each component in isolation.
3. **Parametric seam contracts.** Exhaustive compile-time and runtime tables bind surfaces together:
   - `engine/test/driver_contract_test.zig` (`zig build test-driver-contract`) enumerates every
     `api.MutationCall`, `api.ReadCall`, `core.Effect`, `PortKind`, and `NetworkMode` and runs
     shared contract cases against both `MockDriver` and `HelperDriver` (`fakes-share-contract-tests`).
   - `engine/src/helper/runner/artifacts.zig` registers every file, directory, and socket written by
     `ravine-helper` or `HelperDriver` with its writer and consumer, preventing silent orphan outputs.
   - `app/Tests/RavineAppTests/UIContractParityTests.swift` classifies every `UserAction.Kind`,
     `PortKind`, and `NetworkMode` against engine capabilities.
   - Pre-existing audited gaps use self-expiring quarantines that fail once fixed so waivers never
     linger.
4. **Structured feature scenarios and stage journeys.** A `property` (`plan/**/properties.json`)
   states a universal invariant across every run. A `scenario` on a feature (`scenarios[]`) or a
   whole-stage journey (`plan/scenarios.json`) states a concrete end-to-end journey (`id`,
   `kind: "use" | "failure"`, `surfaces`, `given`, `when`, `contrast`, `then: [{ id, check }]`,
   `at: "<file>::<test-name>"`). Every `failure` scenario requires an explicit `contrast` proving
   the matching healthy or permitted path works (non-vacuity). Real-stack VM acceptance runs through
   `engine/test/acceptance/harness.zig` and `tools/ci/check.sh acceptance`, emitting
   `executed-checks.jsonl` with verified clause IDs and contrast flags.
5. **Proof binding and strict `built` gate.** `tools/plan/` enforces scenario schema, Rule 11 on
   ruled scenario text (while allowing builders to populate or move `at`), and the strict `built`
   gate (`--strict-contracts`, or automatically once `feature-contracts-and-scenarios` is taken).
   `tools/ci/verify-checks.mjs` (run by `tools/ci/check.sh plan` and `check.sh acceptance`)
   verifies statically that every `<file>::<test-name>` exists uncommented and dynamically (with
   `--manifest`) that every test, every `then[].id` clause, and every failure `contrast` executed
   and passed. Every contract check includes a planted-fault self-check (`check-must-catch-a-fault`).
