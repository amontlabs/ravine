## The choice

An audit of all 18 built MVP features ([2026-12-08 MVP contract audit](../../../research/2026-12-08-mvp-contract-audit/README.md)) found that every subsystem had strong local unit tests and simulators, yet 20 integration defects slipped across seams between components:

- Zero of the 18 built MVP features declared `adds`, so `plan check` enforced zero property checks before allowing `built`. Four of seven `keeps` properties referenced by MVP features had no `at`.
- `api.placeholder(1)` (`"ravine-secret-1"`) collides as a prefix with `api.placeholder(10)` (`"ravine-secret-10"`), causing `boundary/swap.zig` to reject secret sets once 10 secrets exist.
- `secrets.attach.env_var` is accepted in the engine protocol and shown in the Mac app, yet never sent to `ravine-helper` or injected into the guest.
- `ports.open` succeeds on `MockDriver` for both port kinds while failing on `HelperDriver` for both (`forward` refused in `core.zig`, standalone `oneshot_callback` refused in `helper.zig`).
- Helper output files (`opinions.jsonl`, `authority.pem`) were written on disk with no production consumer reading them, and `TrafficLensView.swift` parsed fixture field names instead of real `model_call` JSONL records.

### Options

1. **Keep the current `built` gate and add ad-hoc integration tests by hand.**
   - Cost: cheap to document, zero enforcement. Every future feature can still mark `built` with `MockDriver`-only checks, missing `keeps` proofs, unexercised failure paths, or orphaned UI/helper outputs.
2. **Require structured feature scenarios, parametric seam contracts, and verified `file::test_name` execution proof before `built` (recommended).**
   - A `property` states a universal invariant across every run (`plan/properties.json`, `plan/<part>/properties.json`).
   - A `scenario` on a feature (`scenarios[]`) or stage (`plan/scenarios.json`) states a concrete end-to-end journey: `id`, `kind` (`use` or `failure`), `surfaces`, `given`, `when`, `contrast` (required for `failure` to prevent vacuous pass), `then` (`[{ id, check }]`), and builder-filled `at` (`<repo-file>::<test-name>`).
   - Rule 11 locks scenario text under the feature verdict while letting builders add or move `at`.
   - `plan check` refuses `built` unless the feature has at least one `use` and one `failure` scenario (each with `at`), every `adds` and `keeps` property has `at`, and every stage scenario whose `covers` are all built has `at`.
   - `tools/ci/verify-checks.mjs` verifies statically that every `<file>::<test-name>` exists uncommented in the repository and dynamically (with `--manifest executed-checks.jsonl`, produced by `check.sh acceptance`) that every test, every `then[].id` clause, and every failure `contrast` executed and passed.
   - Parametric contracts (`engine/test/driver_contract_test.zig`, `engine/src/helper/runner/artifacts.zig`, `app/Tests/RavineAppTests/UIContractParityTests.swift`) enforce `MockDriver` vs `HelperDriver` parity, UI-to-engine action parity, and zero silent orphan helper files, using self-expiring quarantines for the audited MVP gaps so waivers cannot linger once fixed.
   - Cost: writing scenarios before taking each feature and running real-stack acceptance on macOS before marking a feature `built`. Existing MVP features fail `plan check` once polarzero takes this decision until their scenarios and audited fixes land (or scope-creep items split to `after-mvp`).

### Recommendation

Take option 2. It turns `plan/` from prose summaries into executable contracts checked by `plan check`, `verify-checks.mjs`, parametric driver/UI tests, and `check.sh acceptance`. Once polarzero runs `plan take feature-contracts-and-scenarios`, `plan check` immediately enforces the strict `built` gate with no manual toggle.
