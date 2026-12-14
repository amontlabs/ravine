# When security hardening and an outside audit come

Decided on 14 December 2026, replacing `security-is-not-the-focus`.

`security-is-not-the-focus` was taken on 15 November 2026 before the engine, hostile boundary tests,
SSH certificate authority, and encrypted secret storage were built. Its wording ("not the current
focus") conflicted with how Ravine is actually built: every boundary is designed against a hostile
agent and tested with deterministic fault simulation, fuzzing, and hostile test suites as it is
built, while further hardening and an independent outside audit wait until the product's shape is
settled.
