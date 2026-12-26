# Multi-host `RavinePresenter` protocol model-checking report

An agent's formal-methods campaign, 26 December 2026, on an Apple Silicon Mac (16 cores, 64 GiB RAM,
macOS 27.2.1), using TLC 2.19 from `tla2tools.jar` 1.7.4 and OpenJDK 25.0.1, against branch
`arch/zig-core-on-main@5259d1d43`.

## Scope and extracted state machine

The TLA+ model [`RavinePresenter.tla`](RavinePresenter.tla) faithfully extracts the concurrent
multi-actor state machine of Ravine's multi-host presenter from:

- [`engine/src/appcore/presenter.zig`](../../engine/src/appcore/presenter.zig) (`open`, `show`,
  `act`, `read`, `pollVersions`, `close`, `settleDown`, `end`, `queueJob`, `settleJob`, `bump`)
- [`engine/src/appcore/presenter_host.zig`](../../engine/src/appcore/presenter_host.zig) (`Host.work`,
  `step`, `connect`, `follow`, `commitWhole`, `commitEvents`, `forgetHistory`, `enter`,
  `refuseUnsent`, `lose`, `replace`)
- [`engine/src/appcore/presenter_calls.zig`](../../engine/src/appcore/presenter_calls.zig) (`start`,
  `finish`, `carryOut`, `doJob`, `jobAnswer`)
- [`engine/src/appcore/presenter_read.zig`](../../engine/src/appcore/presenter_read.zig) (`answer`,
  `actionsOf`, `jobResult`, `forget`)
- [`engine/src/appcore/presenter_lanes.zig`](../../engine/src/appcore/presenter_lanes.zig) (`fetch`,
  read lanes, history-change connection replacement)
- [`engine/src/client/live.zig`](../../engine/src/client/live.zig) and
  [`engine/src/client/client.zig`](../../engine/src/client/client.zig) (`Live.cancel_mu`,
  `Conn.fd_mutex`, history-pinned `ReadClient` / `Client` and `Follower`)

See also [Protocol model guide](../../guides/protocol-models.md).

### Actors, locks, and state variables

| State | What it models |
|---|---|
| `p_lock`, `h_lock` | Explicit two-tier mutex acquisition: `Presenter.mu` (`p.mu`) and per-host `Live.cancel_mu` / `Conn.fd_mutex` (`h.mu`), enforcing global lock order `p.mu -> h.mu` without holding `p.mu` across blocking joins |
| `ui_pc`, `ui_target` | UI thread critical sections (`idle`, `unfollow_cancel`, `closing_cancel`, `closing_join`, `closed`) |
| `w_pc`, `w_job` | Per-host worker threads (`Hosts = {"h1", "h2"}`): `idle`, `connecting_h`, `connecting_commit`, `job_running`, `act_running`, `disconnect_h`, `disconnect_p`, `exited` |
| `wake_pending`, `dirty_mask`, `ui_dirty` | `Presenter.is_wake_pending` (`wake_fd`), `Versions.dirty_mask` over `{"fleet", "projection", "actions", "record", "jobs"}`, and UI topics returned by `pollVersions` awaiting `read` |
| `is_closing`, `host_stopping`, `transport_cancelled` | `Presenter.is_closing`, `Host.is_stopping`, and `Live.is_cancelled` / `Conn.cancelled` |
| `host_phase`, `shown_hist`, `calls_hist`, `follower_hist`, `ui_seen_hist` | `Host.phase`, `Host.shown.history`, `Live.calls.pinned`, `Live.follower.view().history`, and UI's possibly stale observed history (`0`, `1` = `H1`, `2` = `H2`) |
| `eng_up`, `eng_hist`, `eng_event` | Independent multi-host local/remote engines that can disconnect, recover, rebuild (`H1 -> H2`), and emit events |
| `act_state`, `act_hist`, `stale_exec_viol` | History-pinned mutation/preview actions (`sending`, `accepted`, `done`, `refused`, `unknown`) and cross-history execution witness |
| `jobs`, `ui_job_view` | One-shot `PreviewKey` jobs (`JobIds = {1, 2}`, `MaxUnread = 1` modeling `unread_max = 64`), tracking `state`, `host`, `pin_hist`, `has_key`, `leaked`, `code`, and UI-observed state |
| `faults_used`, `ops_used`, `had_fault` | Bounded fault/op budgets (`MaxFaults = 1`, `MaxOps = 2`) plus fault witness for `NoFaultProgress` |

To avoid isomorphic host-mirror duplication while keeping both hosts concurrently active across
every operation, fault, job, unfollow, and close interleaving, `RavinePresenter.tla` breaks initial
symmetry (`h1` vs `h2` are identical in `Init`) on the first op (`ops_used = 0 => h = "h1"`) and
first fault (`faults_used = 0 => h = "h1"`). An earlier unreduced run without that symmetry
quotient also passed TLC completely at `2,772,518` distinct states (`8,818,535` generated, depth
`37`, `0` errors).

## Verified safety invariants and temporal liveness properties

All six safety invariants and three temporal liveness properties (under weak fairness `WF_vars`)
are checked in [`RavinePresenter.cfg`](RavinePresenter.cfg) with deadlock checking enabled and the
zero-dead-actions gate enforced:

1. **`TypeOK`** — all 28 state variables remain within their finite domains.
2. **`LockOrderSafe`** — no worker ever holds `h.mu` while entering a `p.mu` acquisition
   (`connecting_commit`, `disconnect_p`), UI never acquires `p.mu` while holding `h.mu`, and UI
   never holds `p.mu` while waiting to join workers (`closing_join`).
3. **`NoPreviewKeyLeak`** — every `PreviewKey` currently in memory (`has_key`) belongs to an
   `"ended"` job in an open presenter whose host is still on `pin_hist` and has not exited via
   `unfollow_host`; no key is ever dropped unwiped, and `ui_pc = "closed"` holds zero keys.
4. **`NoStaleHistoryMutationOrPreview`** — no action or `PreviewKey` pinned to `H1` is ever
   accepted/executed on `H2` or opened after rebuild to `H2` (`~stale_exec_viol`), and live hosts
   keep `calls_hist = follower_hist = shown_hist` with no stale queued jobs or sending actions.
5. **`NoUnwokenCloseWaiter`** — whenever any active job's state differs from `ui_job_view[j]`
   (including `.queued -> .under_way` and `.queued`/`.under_way -> .ended` on `close`/cancel),
   either `"jobs" \in dirty_mask /\ wake_pending` or `"jobs" \in ui_dirty`.
6. **`BoundedJobsAndMemory`** — unread `.ended` jobs never exceed `MaxUnread`, active jobs remain
   within `JobIds`, and topic masks remain bounded by `Topics`.
7. **`CloseTerminates` (liveness)** — `[](is_closing => <>(ui_pc = "closed" /\ all workers exited /\ all jobs free & wiped))`.
8. **`PreviewKeySettled` (liveness)** — `\A j \in JobIds : [](jobs[j].state # "free" => <>(jobs[j].state = "free" /\ ~jobs[j].has_key))`.
9. **`NoFaultProgress` (liveness witness)** — with zero faults and no close/unfollow, every host
   reaches `live` on `H1` (observed by UI), and every queued `PreviewKey` job succeeds with
   `code = "ok"` and its key.

## Exact TLC commands and results

### Clean exhaustive verification

Run from the repository root:

```bash
TLC_JAVA_OPTS="-Xmx8G" tools/tla/tlc research/2026-12-26-presenter-protocol-tla/RavinePresenter.tla
```

| Model | Config | Exit | Generated states | Distinct states | Temporal graph states | Graph depth | Elapsed | Actions covered |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Clean `RavinePresenter` | [`RavinePresenter.cfg`](RavinePresenter.cfg) | `0` | `3,187,901` | `1,025,072` | `7,175,504` (7 branches) | `37` | `01m 31s` | `27 / 27` (0 dead) |
| Clean (`-lncheck final`) | [`RavinePresenter.cfg`](RavinePresenter.cfg) | `0` | `3,187,901` | `1,025,072` | `7,175,504` (7 branches) | `37` | `01m 32s` | `27 / 27` (0 dead) |

Deadlock checking and the zero-dead-actions gate passed with zero errors. All 27 actions of `Next`
fired (from `60` transitions on terminal `Quiesce` and `3,500` on `UiCloseJoin` up to `507,421` on
`UiReadTopics` and `438,145` on `WorkerDisconnectLockH`).

### Mutant and diagnostic runs (non-vacuousness & real-code verification)

Run from the repository root with `--fault-run`:

```bash
TLC_JAVA_OPTS="-Xmx4G" tools/tla/tlc --fault-run -config research/2026-12-26-presenter-protocol-tla/Mutant1_LockOrderDeadlock.cfg research/2026-12-26-presenter-protocol-tla/RavinePresenter.tla
TLC_JAVA_OPTS="-Xmx4G" tools/tla/tlc --fault-run -config research/2026-12-26-presenter-protocol-tla/Mutant2_MissingJobsBump.cfg research/2026-12-26-presenter-protocol-tla/RavinePresenter.tla
TLC_JAVA_OPTS="-Xmx4G" tools/tla/tlc --fault-run -config research/2026-12-26-presenter-protocol-tla/Mutant3_StalePreviewKeyLeak.cfg research/2026-12-26-presenter-protocol-tla/RavinePresenter.tla
```

| Run | Mutation / Audit Check | Violated Property | Exit | Generated | Distinct | Depth | Trace len | Elapsed |
|---|---|---|---:|---:|---:|---:|---:|---:|
| Mutant 1 | [`Mutant1_LockOrderDeadlock.cfg`](Mutant1_LockOrderDeadlock.cfg) (`FaultMode = "ab_ba_lock"`): worker holds `h.mu` into `enter(.disconnected)` (`h.mu -> p.mu`) | `LockOrderSafe` | `12` | `800` | `372` | `5` | `5` | `00s` |
| Diag A | Mutant 1 with `LockOrderSafe` disabled (deadlock check only) | **Deadlock reached** (AB-BA cycle) | `11` | `16,519` | `6,529` | `13` | `11` | `00s` |
| Mutant 2 | [`Mutant2_MissingJobsBump.cfg`](Mutant2_MissingJobsBump.cfg) (`FaultMode = "missing_jobs_bump"`): omit `bump(.jobs)` on `.queued -> .under_way` | `NoUnwokenCloseWaiter` | `12` | `20,164` | `7,980` | `13` | `10` | `02s` |
| Mutant 3 | [`Mutant3_StalePreviewKeyLeak.cfg`](Mutant3_StalePreviewKeyLeak.cfg) (`FaultMode = "stale_key_leak"`): real Zig `forgetHistory` / `unfollow_host` leaving ended `PreviewKey` in `p.jobs` | `NoPreviewKeyLeak` | `12` | `135,018` | `54,509` | `16` | `14` | `04s` |
| Diag B | Mutant 3 checking `NoRebuildStaleKey` specifically on `H1 -> H2` rebuild | `NoRebuildStaleKey` | `12` | `331,909` | `131,086` | `19` | `16` | `02s` |
| Diag C2 | Real Zig `presenter_host.zig:375-380, 440-449` (`refuseUnsent` skipping `.accepted` actions on `unfollow_host` exit) | `NoStuckActionAfterUnfollowOpen` | `12` | `147,364` | `59,167` | `17` | `14` | `01s` |
| Diag D | `NoFaultProgress` witness: gate `WorkerCommitWhole` on `had_fault` (`-deadlock`) | `NoFaultProgress` | `13` | `157,488` | `55,205` | `32` | `9` | `02s` |

### Summary of mutant counterexample traces

- **Mutant 1 (`LockOrderSafe`, 5 states; literal deadlock in Diag A, 11 states):**
  `Init` -> `UiUnfollowStart("h1")` (`p.mu` acquired) -> `UiUnfollowCancel` -> `WorkerNoticeStop("h1")` ->
  `WorkerDisconnectLockH("h1")` holds `h_lock["h1"] = "worker"` entering `w_pc["h1"] = "disconnect_p"`
  (acquiring `p.mu` while holding `h.mu`). With `LockOrderSafe` disabled (Diag A), TLC reaches
  literal deadlock at State 11 where `UiCloseStart` holds `p_lock = "ui"` waiting on `h_lock["h1"] = "none"`
  while `WorkerDisconnectLockH("h1")` holds `h_lock["h1"] = "worker"` waiting on `p_lock = "none"`.
- **Mutant 2 (`NoUnwokenCloseWaiter`, 10 states):**
  `Init` -> `h1` connects (`H1`) -> UI reads `H1` -> `UiActPreviewKey("h1", 1)` (`jobs[1] = "queued"`,
  bumps `"jobs"`) -> `UiPollVersions` -> `UiReadTopics` (`ui_job_view[1] = "queued"`, `dirty_mask = {}`,
  `wake_pending = FALSE`, `ui_dirty = {}`) -> `WorkerStartJob("h1", 1)` transitions `jobs[1]` to
  `"under_way"` without calling `bump(.jobs)`. Waiters parked on `wake_fd` / `TOPIC_JOBS` observe
  neither `wake_pending` nor `"jobs" \in dirty_mask` while `jobs[1].state # ui_job_view[1]`.
- **Mutant 3 (`NoPreviewKeyLeak`, 14 states; `NoRebuildStaleKey` in Diag B, 16 states):**
  See Real Finding #1 below for both exact traces.

## Genuine concurrency corner cases discovered in `engine/src/appcore/presenter*.zig`

Comparing the extracted Zig state machine against our TLA+ invariants uncovered **two genuine
concurrency/lifecycle defects** in the current Zig implementation (plus two explicitly separated
design-bound observations). Per branch rules, `engine/` was not edited on this `docs(research):`
branch.

### Real Finding #1 (High — Security & Stale History): Unread `.ended` `PreviewKey` jobs survive `H1 -> H2` rebuild and `unfollow_host` unwiped in `Presenter.jobs`

**Exact locations:**

- [`engine/src/appcore/presenter_host.zig`](../../engine/src/appcore/presenter_host.zig#L680-L704) (`Host.forgetHistory`)
- [`engine/src/appcore/presenter_host.zig`](../../engine/src/appcore/presenter_host.zig#L375-L380) (`Host.work` exit teardown)
- [`engine/src/appcore/presenter.zig`](../../engine/src/appcore/presenter.zig#L756-L773) (`Presenter.settleJob` — evicts only when `unread > unread_max` = 64)
- [`engine/src/appcore/presenter_read.zig`](../../engine/src/appcore/presenter_read.zig#L124-L126) and [`presenter_read.zig`](../../engine/src/appcore/presenter_read.zig#L266-L271) (`job_result`, `actionsOf`)

**Observed defect in Zig code:**

- On engine rebuild (`H1 -> H2`), `Host.forgetHistory` (`presenter_host.zig:683`) calls
  `h.p.refuseJobs(&h.jobs, .history_changed)`, which only settles `.queued` jobs still in `h.jobs`.
  It never inspects `h.p.jobs` for already-`.ended` jobs owned by `h.index`.
- Similarly, on `unfollow_host`, `Host.work` teardown (`presenter_host.zig:376`) calls
  `h.enter(.disconnected, .none, handle_closed)` -> `h.refuseUnsent()` -> `h.p.refuseJobs(&h.jobs, .handle_closed)`,
  which again only affects `.queued` jobs in `h.jobs`, leaving already-`.ended` jobs of `h.index` in
  `h.p.jobs`.
- Because `Presenter.settleJob` (`presenter.zig:772`) only evicts and wipes (`Job.destroy` ->
  `std.crypto.secureZero(u8, job.result)`) once `unread > 64`, any `preview_key` job that already
  completed via `doJob` -> `endJob` before the rebuild or `unfollow_host` experiences two failures:
  1. **Unwiped secret retention:** If the UI resets per-host state upon observing `history_changed`
     or calling `unfollow_host` and stops polling that `job_id`, the plaintext `PreviewKey` in
     `job.result` remains unwiped in `Presenter.jobs` heap memory until 64 later jobs complete or
     `Presenter.close` runs.
  2. **Stale-history key handed out under `H2`:** `actionsOf` (`presenter_read.zig:266`) continues
     listing the `H1` `preview_key` job as `state = "ended", code = 0` under host `h` after `h` is
     live on `H2`, and `read(.job_result { id })` (`presenter_read.zig:124-126`) serves `code = 0`
     with the stale `H1` key payload with no history check.

**TLC counterexample traces (reproduced directly by Mutant 3 and Diag B):**

1. **`unfollow_host` trace (Mutant 3, `NoPreviewKeyLeak`, 14 states):**
   `Init` -> `UiPollVersions` -> `WorkerConnectLockH("h1")` -> `WorkerConnectReleaseH("h1")` ->
   `WorkerCommitWhole("h1")` (`H1` live) -> `UiReadTopics` -> `UiActPreviewKey("h1", 1)` ->
   `WorkerStartJob("h1", 1)` -> `WorkerEndJob("h1")` (`jobs[1]` ended with `has_key = TRUE`) ->
   `UiUnfollowStart("h1")` -> `UiUnfollowCancel` -> `WorkerNoticeStop("h1")` ->
   `WorkerDisconnectLockH("h1")` -> `WorkerDisconnectEnter("h1")` (`w_pc["h1"] = "exited"`,
   `jobs[1].has_key = TRUE` still unwiped in `p.jobs`).
2. **`H1 -> H2` rebuild trace (Diag B, `NoRebuildStaleKey`, 16 states):**
   States 1–9 identical (`jobs[1]` ended with `pin_hist = 1, has_key = TRUE`) ->
   `EngineRebuild("h1")` (`eng_hist["h1"] = 2`) -> `WorkerFollow("h1")` ->
   `WorkerDisconnectLockH("h1")` -> `WorkerDisconnectEnter("h1")` -> `WorkerConnectLockH("h1")` ->
   `WorkerConnectReleaseH("h1")` -> `WorkerCommitWhole("h1")` (`shown_hist["h1"] = 2`,
   `jobs[1]` from `H1` still in `p.jobs` with `has_key = TRUE`). A subsequent `UiReadJobResult(1)`
   triggers `stale_exec_viol = TRUE` (`NoStaleHistoryMutationOrPreview` violation, verified in
   diagnostic check).

**Recommended fix (in a follow-up engine branch):**
Add a locked helper `Presenter.purgeHostEndedJobs(h.index)` that removes and calls `job.destroy(p.gpa)`
(which runs `std.crypto.secureZero(u8, job.result)`) on all `.ended` jobs in `p.jobs` with
`job.host == h.index` (or wipes `job.result` and rewrites `job.code` to `history_changed`/`handle_closed`
while bumping `.jobs`), called from both `Host.forgetHistory` (`presenter_host.zig:683`) and
`Host.work` exit teardown (`presenter_host.zig:376-379`).

---

### Real Finding #2 (Medium — Lifecycle): `unfollow_host` races `Host.work` / `carryOut` and leaves `.accepted` / `.unknown_outcome` actions permanently stuck in `under_way`

**Exact locations:**

- [`engine/src/appcore/presenter_host.zig`](../../engine/src/appcore/presenter_host.zig#L367-L380) (`Host.work` checks `h.is_stopping` *after* `h.step()`)
- [`engine/src/appcore/presenter_host.zig`](../../engine/src/appcore/presenter_host.zig#L440-L449) (`Host.refuseUnsent` skips `.accepted` and `.unknown_outcome` actions)
- [`engine/src/appcore/presenter_calls.zig`](../../engine/src/appcore/presenter_calls.zig#L84-L137) (`Host.carryOut` does not check `h.is_stopping` before popping `.sending` actions or `.queued` jobs)

**Observed defect in Zig code:**

1. `Host.work` teardown after `unfollow_host` (`presenter_host.zig:376`) relies solely on
   `h.enter(.disconnected, .none, handle_closed)` -> `h.refuseUnsent()`. While `refuseUnsent()`
   correctly keeps `.accepted` and `.unknown_outcome` actions in `h.actions.under_way` during a
   *temporary* disconnect (so the next connection can settle them), `Host.work` is exiting
   *permanently* after `unfollow_host`. Unlike `forgetHistory` (`presenter_host.zig:682`), which
   drains all of `h.actions.under_way` with `.unknown`, `Host.work` never finishes `.accepted` or
   `.unknown_outcome` actions (or `.running` `Sequence`s). Because no future connection will ever
   run on `h`, `read(.actions, host = h)` reports those actions as `under_way` forever until
   `Presenter.close`.
2. Furthermore, because `Host.work` executes `h.step()` before checking `h.is_stopping`
   (`presenter_host.zig:368-371`) and `carryOut` does not check `h.is_stopping` under `p.mu`
   (`presenter_calls.zig:84-99`), an `unfollow_host` racing right after `h.follow(now)` lets
   `carryOut` pop a `.sending` action onto the already-cancelled transport, get `EngineUnreachable`,
   classify it as `.lost` (`presenter_calls.zig:128`), and move it to `.unknown_outcome` (line 137)
   — which then ALSO gets permanently stranded in `under_way` when `Host.work` exits!

**TLC counterexample trace (Diag C2, `NoStuckActionAfterUnfollowOpen`, 14 states, `~is_closing`):**
`Init` -> `UiPollVersions` -> `h1` connects (`H1`) -> `UiReadTopics` -> `UiActMutation("h1")`
(`sending`) -> `WorkerStartAction("h1")` -> `WorkerFinishAction("h1")` (`act_state["h1"] = "accepted"`)
-> `UiUnfollowStart("h1")` -> `UiUnfollowCancel` -> `WorkerNoticeStop("h1")` ->
`WorkerDisconnectLockH("h1")` -> `WorkerDisconnectEnter("h1")` (`w_pc["h1"] = "exited"`,
`~is_closing`, `act_state["h1"] = "accepted"` permanently stuck).

**Recommended fix (in a follow-up engine branch):**
Check `h.is_stopping` at the top of `Host.work`'s loop (and under `p.mu` at the top of `carryOut`),
and in `Host.work`'s post-loop teardown finish any remaining entries in `h.actions.under_way` with
`.unknown` (matching `forgetHistory` at `presenter_host.zig:682`) and bump `.actions`.

---

### Design-bound observations (verified safe, not bugs)

- **Lock ordering in real Zig code is sound:** Every lock acquisition across `c.zig`
  (`presenters.mutex`), `presenter*.zig` (`Presenter.mu`), `live.zig` (`Live.cancel_mu`), and
  `client.zig` (`Conn.fd_mutex`) strictly obeys `presenters.mutex` (released before entering `Presenter`)
  and `Presenter.mu -> Live.cancel_mu -> Conn.fd_mutex`, with no blocking `join()` under `Presenter.mu`.
- **Unbounded `.queued` jobs & unjoined unfollowed `Host` slots:** `Presenter.settleJob` strictly
  caps unread `.ended` jobs at `unread_max = 64` (`presenter.zig:772`), while `queueJob` does not
  cap in-flight `.queued` jobs (bounded by UI call rate / OOM), and `unfollow_host` retains the
  stopped `Host` slot (thread handle, buffers, `Kick` pipe) until `Presenter.end()` (`presenter.zig:289, 485`)
  by design so host indices never shift.
- **`local_thread` join on `Presenter.close`:** `Presenter.close(quit, timeout_ms)` cancels host
  connections before `h.thread.join()`, while `p.local_thread` (`runLocal`, `presenter.zig:486, 837`)
  has no mid-flight cancellation token and finishes any currently executing local op (e.g., SSH
  `server_check`/`server_install`) on its own I/O timeout before `join()` returns.

## Mapping to Zig implementation checks

| TLA+ Invariant, Property, or Fault | Implementation check / test |
|---|---|
| `LockOrderSafe`, Mutant 1 (`ab_ba_lock`) | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2054) (`"a host is made with nothing locked, and one followed no more gives back what it held"`), [`engine/src/client/live.zig`](../../engine/src/client/live.zig#L73-L100) |
| `NoPreviewKeyLeak`, `PreviewKeySettled`, Mutant 3 (`stale_key_leak`) | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2159) (`"a job's result is handed out once, whole, and a key is left nowhere"`), [`presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L1867) (FIFO eviction), plus follow-up test needed for Real Finding #1 (`forgetHistory` & `unfollow_host` wiping ended `PreviewKey` jobs) |
| `NoStaleHistoryMutationOrPreview` | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L780) (`"a call is never carried out in another history than the one it was asked in"`), [`presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L1782) (`"a job is done in the history it was asked in, by an engine that is there, or ends"`) |
| `NoUnwokenCloseWaiter`, Mutant 2 (`missing_jobs_bump`) | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2219) (`"no wake is lost, however many threads raise it"`), [`presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2606) (`"starting a local job bumps the jobs topic before it finishes"`) |
| `BoundedJobsAndMemory` | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L1867) (`"the jobs that ended and nobody read are let go of, the first to end first"`), [`presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2513) |
| `CloseTerminates`, `NoFaultProgress` | [`engine/src/appcore/presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L2258) (`"quitting stops every computer, then the engine, and leaves both when told to"`), [`presenter_test.zig`](../../engine/src/appcore/presenter_test.zig#L1986) (`"a presenter that closes begins no job of this Mac"`), plus follow-up test needed for Real Finding #2 (`unfollow_host` draining `.accepted`/`.unknown_outcome` actions) |
