# Whether the engine's code is ever checked against the TLA+ model written before it

## The choice

An agent's part, 14 December 2026. The model `RavineRecordCounts` has 30 actions, and TLC found two
protocol bugs in it before any code existed (`protocol-model-before-code-v2`). The code was then
written in Zig from the model, and the entry's notes hold a table that maps each invariant to a Zig
check. That table is written by hand. If the code acknowledges a batch before it flushes, where
the model flushes first, the model still passes, and the Zig checks pass too unless one of them
states that order. Nothing compares what the code does with what the model allows.

The options:

- **One replay when the code is first built (recommended).** The engine already numbers its events
  (`numbered-events`). A small mapping, written for that protocol, turns the events of the
  acceptance run into the model's variables, and TLC checks that each step is one the model allows.
  A changed copy of the trace (two steps swapped, a count raised) must fail, as
  `check-must-catch-a-fault` asks. The files go in a new dated folder, so the model's own folder
  is not edited. It costs the mapping for each protocol, and it says only that the code matched on
  the day it was built.
- **Replay in CI, on every change.** The model then follows the code for good. `model-tool`,
  `model-of-access-first` and `protocol-model-before-code-v2` each rejected a model kept beside
  `engine/`, and the last one names this cost: the mapping maintained on every engine change, with
  Java and TLC in CI. It would need a decision that replaces `protocol-model-before-code-v2`.
- **No replay**, as today. The hand-written table is the only tie between model and code. It costs
  the case above.

Recommended: one replay when the code is first built. It stays inside what
`protocol-model-before-code-v2` allows, since the result is dated evidence and nothing permanent
runs outside Zig.

## Notes

An agent's part, 14 December 2026.

- **Whose decision.** This is about how Ravine is built, which `owners-part-on-engine` leaves to
  agents with a judge. It is written for polarzero because it adds a step to a rule polarzero took.
- **What polarzero already weighed.** The notes of `protocol-model-before-code-v2` reject
  "trace-validation glue maintained on every engine change". The first option here is that glue
  written once and not maintained. Whether one dated replay is worth its mapping is the question;
  the cost of keeping it current is already answered.
- **Not tried.** No trace of Ravine's engine has been replayed. A first trial on one small model,
  such as `MultiHostRelay` in `research/2026-12-10-multi-host-and-recipes-tla/`, would show what a
  mapping costs before this is taken.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) replays traces of its real reply hold against its TLA+ model with Apalache, in
  `tests/sandbox/test_reply_hold_spec.py`. It keeps that model current in its tests, which is the
  second option above.
