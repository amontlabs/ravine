# Protocol models before code

Read this before writing code for a concurrent or multi-actor protocol. Permanent checks of the
engine stay in Zig (`protocol-model-before-code-v2`); upfront TLA+ trials run through
`tools/tla/tlc` and freeze as dated evidence under `research/` (never under `engine/`, never run
in CI, never edited after their date to track later code).

## When it is mandatory (four binary triggers)

Run an upfront TLA+ trial before starting the first build worker if **any** of these four holds:

1. **Cross-process or cross-machine protocol.** Two or more processes or machines exchange
   messages and can crash, restart or lag on their own (for example, engine and helper, helper
   and network stack, engine and boundary, or two devices).
2. **Multi-step crash recovery or reconciliation.** An operation spans several durable steps that
   finish or roll back after a crash, or a loop reconciles wanted state with seen state across
   retries and restarts.
3. **Racing external actors on shared state.** Independent transition sources can race on the
   same entity (for example, your approval racing a hold limit, a rule edit or removal, or a
   client disconnect and retry).
4. **Non-trivial temporal liveness.** A new property of the form "eventually X holds under
   fairness" that is not a one-pass drain of a flat queue.

Do **not** write a TLA+ model when none of the four holds: single-process, single-atomic-step
changes inside `engine/src/core/` stay in Zig (`moves.zig`, `invariants.zig`, `explore.zig`), and
UI views, CLI formatting and parsers do not use TLA+.

## What the trial must pass

Run `tools/tla/tlc SPEC.tla` without `--fault-run` or `--allow-dead-actions`. `tools/tla/tlc`
refuses unsound flags (`-deadlock`, `-simulate`, `-dfid`, `CHECK_DEADLOCK`), missing `INVARIANT`
or `PROPERTY`, and dead or unnamed actions (`\* ACTIONS: ...`). A trial counts only when every
item below holds:

1. **Implicit state is explicit.** In-flight messages, pending timers, unflushed writes and stale
   peer views are explicit state variables. No cross-process jump is modeled as one atomic step.
2. **Crashes and faults are actions.** Process crash and restart, timeout, and any possible
   message drop, repeat or reorder are explicit transitions.
3. **Safety, temporal liveness and deadlocks pass.** At least one safety invariant and one
   temporal liveness property (under fairness) pass TLC with deadlock checking on.
4. **Zero dead actions.** Name every action of `Next` in the `.cfg` (`\* ACTIONS: A B C`,
   repeating the prefix on extra lines). Wrap existential actions in a named definition
   (`DeliverAny == \E m \in msgs : Deliver(m)`) so TLC reports them by name rather than
   `<Next ...>`.
5. **One planted fault is caught.** Break a guard or invariant on purpose once and confirm TLC
   prints a counterexample trace (`check-must-catch-a-fault`). Use `--fault-run` only for that
   planted-fault or diagnostic run; it never counts as a pass.
6. **A no-fault progress witness.** A liveness property can pass a protocol that lets nothing
   through: a refused request ends as surely as a forwarded one. State a temporal property that
   with no fault, the operation succeeds (such as `SignInCompletesIfNoFault`). When weak fairness
   on a clock or a time limit would end every run before the operation finishes, leave time
   unforced and state what must happen from the moment the limit passed. Plant a fault on the
   fault-free path so the operation succeeds only after a fault, or fails with none, and confirm
   TLC catches it.

## Handoff before writing code

Commit only the passing `.tla` and `.cfg` files in a dated folder under `research/` (either the
dated study folder or `research/<YYYY-MM-DD>-<id>-tla/`, with no TLC state dumps or scratch
drafts). When a protocol later changes, start a new dated folder and re-check every assumption
copied from an earlier model against the current plan and code.

Write a `## Protocol model` section in the entry's notes before starting the first build worker:

- the `research/` folder path of the passing `.tla` and `.cfg` files, date, machine, distinct
  states explored, graph depth, zero dead actions confirmed and the planted faults TLC caught;
- every counterexample TLC found during design and how the protocol changed to fix it;
- a mapping table with one row per TLA+ safety invariant, temporal liveness property and
  crash/fault transition naming the Zig check (`moves.zig`, `invariants.zig`, `laws.zig`,
  `explore.zig` or `loop_sim.zig`) that will enforce it in code.

Discard scratch files and delete any `trial/<id>` branch and worktree.
