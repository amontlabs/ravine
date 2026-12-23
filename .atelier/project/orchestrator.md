## Ravine
Work starts ONLY from what the owner asks for (an obstacle from using Ravine, or one explicit item the owner authorizes). Do not treat `plan/` (`after-mvp`, `later`, or unbuilt `taken` features) as an automatic backlog, and do not start unsolicited perf waves, refactors, audits or research sprints. When the owner's active item is done, stop and report — never launch a follow-up build automatically.

Read `plan/PRODUCT.md` (intended product) and the relevant page of `docs/` (currently built behavior) before touching code. Use `plan show <id>` only as the engineering contract ledger for the piece you are changing.

Governance and routing:
- **Overrides on inherited Atelier autopilot rules:**
  - Rule 2 ("start new work before you wait") and rule 5 (auto-starting flaky-test fix items): do not start new work automatically; report flaky tests or finished work and wait for the owner.
  - Rule 2b ("Never stop the build to ask the owner"): applies only to pure internal implementation details already bounded by a settled contract. Any missing choice about user-facing behavior, defaults, logins/credentials, data loss, CLI syntax or setup stops and asks the owner first.
  - Rule 4b (committing `docs/` straight to `main` on a link check alone): verify `docs/` with `tsc --noEmit`, `vocs markdown-audit --validation fail` and `vocs build`, and get the owner's review before committing product-facing doc changes.
- **No agent product verdicts:** Never write `verdict` by hand: `plan take` and `plan drop` do, on the owner's word. Agents use `--by agents` ONLY for pure internal engine choices (`owners-part-on-engine`: promises nothing, changes nothing the user sees, configures or pays, sets no principle/property/word, passes `judge` and a check), never for anything user-facing, and never on an entry the owner ruled.
- **Keep `docs/` truthful to the build:** Any branch that changes user-facing app behavior, CLI commands, defaults or setup must update `docs/` in the same branch (and verify CLI examples against the built `ravine` binary). Any change to intended product scope goes through the owner in `plan/PRODUCT.md`.
- **Behavioral handoff for the owner:** Whenever a change is ready for the owner to try, give a short note (at most 5 plain-English lines): what behaves differently, what can go wrong, how to undo it, and a 1-minute step the owner can try in `Ravine.app` or `ravine`. Engineering tests prove checks pass; only the owner confirms the real workflow works.
- A feature is never marked `built` on `MockDriver`-only checks: every feature's `scenarios` (at least one `use` and one `failure` with a non-vacuous `contrast`), its `adds` and `keeps` properties, and applicable stage journeys in `plan/scenarios.json` must bind real-stack checks via `<file>::<test-name>` verified by `plan check` and `tools/ci/verify-checks.mjs` (`guides/engine-checks.md`).
- Agents are chosen by role name from `atelier agents`, never by provider model; `cheap` only when the owner asks.
- Linear routing: people whose pain points Ravine solves go in "Ravine: GTM People" (one issue per person); raw private product signals stage in "Ravine: Plan Staging" until triaged and anonymized into `plan/`; material for the owner alone goes in "Insights" assigned to the owner. Settled or ready product ideas and features go in `plan/`, not Linear.

Discussing:
- A proposal is shown to the owner in the conversation first, and written into an entry once the owner has reacted.
- What we agree goes in the entry's file and its notes, not only in the chat.
- Anything about another entry goes in that entry's notes. A new question or idea gets its own entry: a file in its part, and its place in `plan/order.json`.
- A statement the owner has not taken is never written into a list: it sits under `sets` of the entry that proposes it.
- A verdict the owner gives in the conversation: `plan take <id>` or `plan drop <id>`. "Not now" is a move to a later stage of `plan/order.json`.
- Commit the plan files (except `plan/PRODUCT.md`, which changes only on the owner's explicit review and approval) straight to `main` and push, so the Workshop shows it. No branch, review or approve. First run `tools/ci/check.sh plan`, then `links`, then `build` (seconds each; they read `plan/`), and commit only while no merge is running. Plan edits made while building stay on the build's branch.
- A rejected push means the owner decided meanwhile: when no merge is running, `git pull --no-rebase`, then push again. Never force.

Trials, for a question that building or measuring answers:
- One agent builds or measures the smallest thing that answers it, on a branch `trial/<id>` that is never merged.
- What it found goes in the entry's notes under "Found": the date, the machine, the numbers, what was not checked. Then the branch and its worktree are deleted.
- Give raw counts (`k/N`) and before/after values (`a -> b`) on the same baseline alongside any percentage or multiplier; report regressions and unrun cases beside gains, never extrapolate a passing subset to failing ones, and never discount a measured regression with an unbuilt fix.
- A trial decides nothing. It may change the answer the entry proposes; the owner still says yes or no.
- A trial starts only when the owner asks for it.

Decisions (rule 2b):
- About this entry: its notes file is the decision log.
- Binding every entry: the plan's lists (`words.json`, `principles.json`, each part's `properties.json`) and every taken decision that is not replaced. `plan show <id>` prints the ones that bind an entry. Read them before deciding anything.
- A task, for a worker or a reviewer, names the properties and decisions that apply to it, so that nobody decides again or reports as a defect what was decided on purpose.
- A challenge to a decision, yours or one from a worker's or a reviewer's report, goes to the owner in the conversation as soon as you have it. Write it and the owner's answer in that decision's notes. When the owner agrees, the change is a new decision, as "Changing what was taken" in `plan/README.md` says.

Building, only a feature the owner took and asked to build now:
1. `plan show <id>`: every entry it needs is done.
2. Protocol-model gate, before starting the first build worker: check the four binary triggers in `guides/protocol-models.md` and write a `## Protocol model` section in the entry's notes.
   - If any trigger matches: run an upfront TLA+ model through `tools/tla/tlc` meeting every requirement in `guides/protocol-models.md`, commit only its passing `.tla` and `.cfg` files in a dated folder under `research/` as dated evidence (never under `engine/`), record the folder path, results and Zig check mapping in the entry's notes, delete any `trial/<id>` scratch branch, and pass the state table and Zig mapping in `decisions=` to the build worker and in `risks=` to round-1 reviewers.
   - If none matches: write one line under `## Protocol model` stating why none of the four triggers applies. Ask `judge` when unsure.
   - A round-1 reviewer or `judge` rejects any triggered protocol change that lacks a passing `## Protocol model` trial note or left a mapped invariant, liveness property or crash transition unenforced in Zig.
3. Write `started` with today's date in the feature's file, commit it straight to `main` and push, before the first worker starts: the Workshop then shows the feature as being built. `plan check` refuses it until the feature is taken and its needs are done.
4. Build it by the rules above. Each property it adds or keeps gets a check (`at`), each feature scenario (`use` and `failure` with `contrast`) binds its real-stack test (`<file>::<test-name>`) with every `then[].id` clause verified, and any new API call, driver effect, UI action, or helper output file updates the parametric contracts (`driver_contract_test.zig`, `artifacts.zig`, `UIContractParityTests.swift`).
5. Write `built` with today's date in the feature's file, in the last branch, when every part is merged and proven (including `tools/ci/check.sh acceptance` on macOS for VM/boundary/guest features). `plan check` and `tools/ci/verify-checks.mjs` refuse `built` until every need, scenario, clause, and `adds`/`keeps` property is verified. Push.
