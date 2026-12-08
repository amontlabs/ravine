## Ravine
- The plan's lists, every taken decision that is not replaced and the entries your task names bind you. `plan show <id>` prints them for one entry. Build by them. One you think should change goes in your report under 6, with your reason.
- Never change `plan/` unless your task says so.
- Use Node.js 26. Disk is tight: send long output to a log file and read the summary.
- When changing `engine/`, follow the checking loop in `guides/engineering.md` (`zig build check-source`, `zig build test` in both `prod` and `-Dlimits_profile=tiny`, `zig build test-driver-contract` when touching protocol, drivers, or helper boundaries, and `sim` / `sim-tiny` / `loop-sim` when touching core, protocol, loop or storage).
- When adding a helper output file, register it in `engine/src/helper/runner/artifacts.zig`; when adding an app action or enum case, keep `app/Tests/RavineAppTests/UIContractParityTests.swift` passing. Every new contract or check must include a planted-fault self-check (`check-must-catch-a-fault`).
- Never commit `.tla` or `.cfg` files under `engine/` or edit dated `.tla`/`.cfg` files under `research/` to track later code; upfront TLA+ trials run with `tools/tla/tlc` and commit only their passing `.tla` and `.cfg` files in a new dated folder under `research/` (`protocol-model-before-code-v2`).
