--------------------------- MODULE RavinePresenter ---------------------------
(*
 * Multi-host concurrent protocol model of Ravine's `RavinePresenter`
 * (`engine/src/appcore/presenter.zig`, `presenter_host.zig`, `presenter_calls.zig`,
 *  `presenter_read.zig`, `presenter_lanes.zig`, and `engine/src/client/live.zig`).
 *
 * Actors modeled explicitly:
 *   1. UI thread (`ui`):
 *      - `show` (view change -> bumps `record`, kicks host workers)
 *      - `act` mutation/preview pinned to `ui_seen_hist[h]`
 *      - `act` one-shot `PreviewKey` job pinned to `ui_seen_hist[h]`
 *      - `act` `unfollow_host` (two-step lock acquisition `p.mu -> h.mu`,
 *        cancels transport without holding `p.mu` across worker join)
 *      - `pollVersions` (drains `wake_fd` and reads/clears `dirty_mask`)
 *      - `read` topics & one-shot `job_result` (consumes & wipes `PreviewKey`)
 *      - `close` (`is_closing`, cancels all hosts under `p.mu -> h.mu`,
 *        releases `p.mu`, joins all exited workers, wipes & destroys all jobs)
 *   2. Per-host worker threads (`h \in Hosts`):
 *      - `connect` / `reconnect` (`Live.publish` under `h.mu` only, mismatch check,
 *        `commitWhole` under `p.mu` only, `forgetHistory` on `H1 -> H2`)
 *      - `follow` / `applyEvents` (detects drops, rebuilds, and state events)
 *      - `carryOut` for actions (sending -> accepted/refused/unknown, pinned to `calls_hist[h]`)
 *      - `carryOut` for `PreviewKey` jobs (`queued -> under_way` bumping `jobs`,
 *        `doJob` pinned to `calls_hist[h]`, `endJob` -> `settleJob` with
 *        `MaxUnread` FIFO eviction & `secureZero` wipe)
 *      - `disconnect` / `WorkerExit` (two-step `h.mu` disconnect release, then `p.mu`
 *        `enter(.disconnected)` + `refuseUnsent`)
 *   3. Multiple independent local/remote engines (`h \in Hosts`):
 *      - `EngineDisconnect`, `EngineRecover`, `EngineRebuild` (`H1 -> H2`),
 *        `EngineEmitEvent`
 *
 * FaultMode CONSTANT:
 *   - "none"              : Clean hardened protocol (used in `RavinePresenter.cfg`)
 *   - "ab_ba_lock"        : Mutant 1 -- worker holds `h.mu` into `enter(.disconnected)`
 *                           acquiring `p.mu`, colliding AB-BA with `unfollow_host` (`p.mu -> h.mu`)
 *   - "missing_jobs_bump" : Mutant 2 -- worker omits `bump(.jobs)` on `.queued -> .under_way`
 *   - "stale_key_leak"    : Mutant 3 -- `forgetHistory` on `H1 -> H2` rebuild leaves stale
 *                           ended `PreviewKey` unwiped in `p.jobs` (matching real Zig code
 *                           in `presenter_host.zig:680-704`)
 *)

EXTENDS Naturals, FiniteSets

CONSTANTS
    Hosts,       \* e.g. {"h1", "h2"}
    JobIds,      \* e.g. {1, 2}
    MaxUnread,   \* e.g. 1 (models presenter.zig unread_max = 64)
    MaxFaults,   \* e.g. 1 or 2 (bounds disconnects + rebuilds across hosts)
    MaxOps,      \* e.g. 2 (bounds total user show/act requests)
    FaultMode    \* "none" | "ab_ba_lock" | "missing_jobs_bump" | "stale_key_leak"

VARIABLES
    p_lock,              \* "none" | "ui" | h \in Hosts  (Presenter.mu)
    h_lock,              \* [Hosts -> "none" | "ui" | "worker"]  (Live.cancel_mu / Conn.fd_mutex)
    ui_pc,               \* "idle" | "unfollow_cancel" | "closing_cancel" | "closing_join" | "closed"
    ui_target,           \* "none" \cup Hosts
    w_pc,                \* [Hosts -> WorkerPCs]
    w_job,               \* [Hosts -> {0} \cup JobIds]
    wake_pending,        \* BOOLEAN (Presenter.is_wake_pending / wake_fd readable)
    dirty_mask,          \* SUBSET Topics (Presenter.versions.dirty_mask: fleet/projection/actions/record/jobs)
    ui_dirty,            \* SUBSET {"fleet", "jobs"} (pending UI reads discovered via pollVersions)
    is_closing,          \* BOOLEAN (Presenter.is_closing)
    host_stopping,       \* [Hosts -> BOOLEAN] (Host.is_stopping)
    transport_cancelled, \* [Hosts -> BOOLEAN] (Live.is_cancelled)
    host_phase,          \* [Hosts -> Phases] (Host.phase)
    shown_hist,          \* [Hosts -> 0..2] (Host.shown.history)
    calls_hist,          \* [Hosts -> 0..2] (Live.calls.pinned)
    follower_hist,       \* [Hosts -> 0..2] (Live.follower.view.history)
    ui_seen_hist,        \* [Hosts -> 0..2] (UI's last read history for host)
    eng_up,              \* [Hosts -> BOOLEAN]
    eng_hist,            \* [Hosts -> 1..2]
    eng_event,           \* [Hosts -> BOOLEAN]
    act_state,           \* [Hosts -> ActStates]
    act_hist,            \* [Hosts -> 0..2]
    jobs,                \* [JobIds -> JobRecord]
    ui_job_view,         \* [JobIds -> JobStates]
    stale_exec_viol,     \* BOOLEAN: TRUE if any H1 mutation/preview/key executed or opened on H2
    faults_used,         \* 0..MaxFaults
    ops_used,            \* 0..MaxOps
    had_fault            \* BOOLEAN

vars == <<
    p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
    wake_pending, dirty_mask, ui_dirty,
    is_closing, host_stopping, transport_cancelled, host_phase,
    shown_hist, calls_hist, follower_hist, ui_seen_hist,
    eng_up, eng_hist, eng_event, act_state, act_hist,
    jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
>>

Topics == {"fleet", "projection", "actions", "record", "jobs"}
Phases == {"connecting", "live", "resyncing", "disconnected"}
WorkerPCs == {
    "idle", "connecting_h", "connecting_commit",
    "job_running", "act_running",
    "disconnect_h", "disconnect_p", "exited"
}
ActStates == {"none", "sending", "accepted", "done", "refused", "unknown"}
JobStates == {"free", "queued", "under_way", "ended"}
JobCodes == {"none", "ok", "history_changed", "closed", "unreachable"}

FreeJob == [
    state    |-> "free",
    host     |-> "none",
    pin_hist |-> 0,
    has_key  |-> FALSE,
    leaked   |-> FALSE,
    code     |-> "none"
]

JobRecord == [
    state    : JobStates,
    host     : {"none"} \cup Hosts,
    pin_hist : 0..2,
    has_key  : BOOLEAN,
    leaked   : BOOLEAN,
    code     : JobCodes
]

TypeOK ==
    /\ p_lock \in {"none", "ui"} \cup Hosts
    /\ h_lock \in [Hosts -> {"none", "ui", "worker"}]
    /\ ui_pc \in {"idle", "unfollow_cancel", "closing_cancel", "closing_join", "closed"}
    /\ ui_target \in {"none"} \cup Hosts
    /\ w_pc \in [Hosts -> WorkerPCs]
    /\ w_job \in [Hosts -> {0} \cup JobIds]
    /\ wake_pending \in BOOLEAN
    /\ dirty_mask \subseteq Topics
    /\ ui_dirty \subseteq {"fleet", "jobs"}
    /\ is_closing \in BOOLEAN
    /\ host_stopping \in [Hosts -> BOOLEAN]
    /\ transport_cancelled \in [Hosts -> BOOLEAN]
    /\ host_phase \in [Hosts -> Phases]
    /\ shown_hist \in [Hosts -> 0..2]
    /\ calls_hist \in [Hosts -> 0..2]
    /\ follower_hist \in [Hosts -> 0..2]
    /\ ui_seen_hist \in [Hosts -> 0..2]
    /\ eng_up \in [Hosts -> BOOLEAN]
    /\ eng_hist \in [Hosts -> 1..2]
    /\ eng_event \in [Hosts -> BOOLEAN]
    /\ act_state \in [Hosts -> ActStates]
    /\ act_hist \in [Hosts -> 0..2]
    /\ jobs \in [JobIds -> JobRecord]
    /\ ui_job_view \in [JobIds -> JobStates]
    /\ stale_exec_viol \in BOOLEAN
    /\ faults_used \in 0..MaxFaults
    /\ ops_used \in 0..MaxOps
    /\ had_fault \in BOOLEAN

(* --- Helpers matching presenter.zig / presenter_host.zig --- *)

IsLive(h) == host_phase[h] = "live"
IsTaking(h) == IsLive(h) /\ ~host_stopping[h] /\ ~is_closing

\* Presenter.bump(topics): marks topics dirty and raises wake_fd if not pending.
Bump(ts) ==
    /\ dirty_mask' = dirty_mask \cup ts
    /\ wake_pending' = TRUE

\* Refuse all queued jobs belonging to host h with code c; enforce MaxUnread eviction.
\* Evicted ended jobs are wiped via Job.destroy -> secureZero.
RefuseHostQueuedJobs(js, h, c) ==
    LET updated == [j \in JobIds |->
            IF js[j].state = "queued" /\ js[j].host = h
            THEN [js[j] EXCEPT !.state = "ended", !.has_key = FALSE, !.code = c]
            ELSE js[j]]
        ended == {j \in JobIds : updated[j].state = "ended"}
    IN IF Cardinality(ended) <= MaxUnread
       THEN updated
       ELSE \* Evict oldest/lowest-id ended job (with wipe) until bounded by MaxUnread.
            LET victim == CHOOSE k \in ended : \A m \in ended : k <= m
            IN [updated EXCEPT ![victim] = FreeJob]

\* Settle one job j with (code, got_key); enforce MaxUnread FIFO eviction (never evicting j itself).
SettleOneJob(js, j, c, got_key) ==
    LET updated == [js EXCEPT ![j].state = "ended",
                              ![j].has_key = got_key,
                              ![j].code = c]
        otherEnded == {k \in JobIds : k # j /\ updated[k].state = "ended"}
    IN IF Cardinality(otherEnded) + 1 <= MaxUnread
       THEN updated
       ELSE LET victim == CHOOSE k \in otherEnded : \A m \in otherEnded : k <= m
            IN [updated EXCEPT ![victim] = FreeJob]

\* Purge & secureZero any ended jobs of host h (for rebuild forgetHistory and unfollow teardown).
\* In FaultMode = "stale_key_leak", mimics real Zig `presenter_host.zig:680-704` where
\* forgetHistory only refuses queued `h.jobs` and leaves ended PreviewKeys unwiped in `p.jobs`.
PurgeHostEndedJobs(js, h) ==
    IF FaultMode = "stale_key_leak"
    THEN js
    ELSE [j \in JobIds |->
            IF js[j].state = "ended" /\ js[j].host = h
            THEN FreeJob
            ELSE js[j]]

HasQueuedJob(h) == \E j \in JobIds : jobs[j].state = "queued" /\ jobs[j].host = h
HasEndedHostJob(h) == \E j \in JobIds : jobs[j].state = "ended" /\ jobs[j].host = h

(* --- Initial state (`Presenter.open`) --- *)

Init ==
    /\ p_lock = "none"
    /\ h_lock = [h \in Hosts |-> "none"]
    /\ ui_pc = "idle"
    /\ ui_target = "none"
    /\ w_pc = [h \in Hosts |-> "idle"]
    /\ w_job = [h \in Hosts |-> 0]
    /\ wake_pending = TRUE
    /\ dirty_mask = {"fleet"}
    /\ ui_dirty = {}
    /\ is_closing = FALSE
    /\ host_stopping = [h \in Hosts |-> FALSE]
    /\ transport_cancelled = [h \in Hosts |-> FALSE]
    /\ host_phase = [h \in Hosts |-> "connecting"]
    /\ shown_hist = [h \in Hosts |-> 0]
    /\ calls_hist = [h \in Hosts |-> 0]
    /\ follower_hist = [h \in Hosts |-> 0]
    /\ ui_seen_hist = [h \in Hosts |-> 0]
    /\ eng_up = [h \in Hosts |-> TRUE]
    /\ eng_hist = [h \in Hosts |-> 1]
    /\ eng_event = [h \in Hosts |-> FALSE]
    /\ act_state = [h \in Hosts |-> "none"]
    /\ act_hist = [h \in Hosts |-> 0]
    /\ jobs = [j \in JobIds |-> FreeJob]
    /\ ui_job_view = [j \in JobIds |-> "free"]
    /\ stale_exec_viol = FALSE
    /\ faults_used = 0
    /\ ops_used = 0
    /\ had_fault = FALSE

(* ========================================================================= *)
(* 1. UI THREAD ACTIONS                                                      *)
(* ========================================================================= *)

\* `Presenter.pollVersions`: acquires p.mu, drains wake_fd, returns & clears dirty_mask.
\* During `closing_join`, a close waiter polls specifically when `TOPIC_JOBS` is dirty.
UiPollVersions ==
    /\ \/ (ui_pc = "idle" /\ wake_pending)
       \/ (ui_pc = "closing_join" /\ wake_pending /\ "jobs" \in dirty_mask)
    /\ p_lock = "none"
    /\ wake_pending' = FALSE
    /\ ui_dirty' = ui_dirty
                   \cup (IF ("fleet" \in dirty_mask \/ "projection" \in dirty_mask) THEN {"fleet"} ELSE {})
                   \cup (IF "jobs" \in dirty_mask THEN {"jobs"} ELSE {})
    /\ dirty_mask' = {}
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

\* `Presenter.read` (fleet / projection / actions / record / jobs): observes current snapshot under p.mu.
UiReadTopics ==
    /\ ui_pc \in {"idle", "closing_join"}
    /\ p_lock = "none"
    /\ ui_dirty # {}
    /\ ui_dirty' = {}
    /\ ui_seen_hist' = [h \in Hosts |->
            IF "fleet" \in ui_dirty
            THEN shown_hist[h]
            ELSE ui_seen_hist[h]]
    /\ ui_job_view' = [j \in JobIds |->
            IF "jobs" \in ui_dirty
            THEN jobs[j].state
            ELSE ui_job_view[j]]
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        wake_pending, dirty_mask,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, stale_exec_viol, faults_used, ops_used, had_fault
       >>

\* `Presenter.read(.job_result)` -> `forget`: consumes ended PreviewKey once and secureZeros it.
UiReadJobResult(j) ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ jobs[j].state = "ended"
    /\ LET h == jobs[j].host
           staleOpen == jobs[j].has_key /\ h \in Hosts /\ shown_hist[h] # jobs[j].pin_hist
       IN /\ stale_exec_viol' = (stale_exec_viol \/ staleOpen)
          /\ jobs' = [jobs EXCEPT ![j] = FreeJob]
          /\ ui_job_view' = [ui_job_view EXCEPT ![j] = "free"]
          /\ Bump({"jobs"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        faults_used, ops_used, had_fault
       >>

UiReadJobResultAny == \E j \in JobIds : UiReadJobResult(j)

\* `Presenter.show`: switches active view and bumps TOPIC_RECORD (`presenter.zig:533-552`).
UiShow ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ ops_used < MaxOps
    /\ "record" \notin dirty_mask
    /\ ops_used' = ops_used + 1
    /\ Bump({"record"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, had_fault
       >>

\* `Presenter.act` (.call / .preview / .attach) pinned to `ui_seen_hist[h]`.
\* Refused immediately with history_changed if `ui_seen_hist[h] # shown_hist[h]`.
UiActMutation(h) ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ ops_used < MaxOps
    /\ (ops_used = 0 => h = "h1")
    /\ IsTaking(h)
    /\ ui_seen_hist[h] > 0
    /\ act_state[h] \in {"none", "done", "refused", "unknown"}
    /\ ops_used' = ops_used + 1
    /\ IF ui_seen_hist[h] # shown_hist[h]
       THEN \* Stale history refused at admission (`presenter.zig:662, 668`, `presenter_calls.zig:28`)
            /\ act_state' = [act_state EXCEPT ![h] = "refused"]
            /\ act_hist' = [act_hist EXCEPT ![h] = 0]
            /\ UNCHANGED <<wake_pending, dirty_mask>>
       ELSE /\ act_state' = [act_state EXCEPT ![h] = "sending"]
            /\ act_hist' = [act_hist EXCEPT ![h] = ui_seen_hist[h]]
            /\ Bump({"actions"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, jobs, ui_job_view,
        stale_exec_viol, faults_used, had_fault
       >>

UiActMutationAny == \E h \in Hosts : UiActMutation(h)

\* `Presenter.act` (.preview_key) -> `queueJob` pinned to `ui_seen_hist[h]`.
\* Uses canonical lowest free job slot (matching monotonic `Presenter.nextId()`).
UiActPreviewKey(h, j) ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ ops_used < MaxOps
    /\ (ops_used = 0 => h = "h1")
    /\ IsTaking(h)
    /\ ui_seen_hist[h] > 0
    /\ jobs[j].state = "free"
    /\ \A k \in JobIds : jobs[k].state = "free" => j <= k
    /\ ops_used' = ops_used + 1
    /\ IF ui_seen_hist[h] # shown_hist[h]
       THEN \* Refused at admission (`presenter.zig:730`) before queueing
            UNCHANGED <<jobs, ui_job_view, wake_pending, dirty_mask>>
       ELSE /\ jobs' = [jobs EXCEPT ![j] = [
                    state    |-> "queued",
                    host     |-> h,
                    pin_hist |-> ui_seen_hist[h],
                    has_key  |-> FALSE,
                    leaked   |-> FALSE,
                    code     |-> "none"
                ]]
            /\ ui_job_view' = [ui_job_view EXCEPT ![j] = "queued"]
            /\ Bump({"jobs"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        stale_exec_viol, faults_used, had_fault
       >>

UiActPreviewKeyAny == \E h \in Hosts, j \in JobIds : UiActPreviewKey(h, j)

\* `Presenter.act` (.unfollow_host) Step 1: acquires `p.mu`, sets `host_stopping[h] = TRUE`,
\* and prepares to acquire `h.mu` (`Live.cancel_mu`) in strict lock order `p.mu -> h.mu`.
UiUnfollowStart(h) ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ ~host_stopping[h]
    /\ ops_used < MaxOps
    /\ (ops_used = 0 => h = "h1")
    /\ p_lock' = "ui"
    /\ host_stopping' = [host_stopping EXCEPT ![h] = TRUE]
    /\ ui_pc' = "unfollow_cancel"
    /\ ui_target' = h
    /\ ops_used' = ops_used + 1
    /\ UNCHANGED <<
        h_lock, w_pc, w_job, wake_pending, dirty_mask, ui_dirty,
        is_closing, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, had_fault
       >>

UiUnfollowStartAny == \E h \in Hosts : UiUnfollowStart(h)

\* `Presenter.act` (.unfollow_host) Step 2: while holding `p.mu`, acquires `h.mu` to cancel
\* transport, releases `h.mu` and `p.mu` WITHOUT joining the worker (`presenter.zig:515-522`).
UiUnfollowCancel ==
    /\ ui_pc = "unfollow_cancel"
    /\ p_lock = "ui"
    /\ ui_target \in Hosts
    /\ h_lock[ui_target] = "none"
    /\ transport_cancelled' = [transport_cancelled EXCEPT ![ui_target] = TRUE]
    /\ p_lock' = "none"
    /\ ui_pc' = "idle"
    /\ ui_target' = "none"
    /\ UNCHANGED <<
        h_lock, w_pc, w_job, wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

\* `Presenter.close` Step 1: acquires `p.mu`, sets `is_closing = TRUE`, moves to cancel hosts.
UiCloseStart ==
    /\ ui_pc = "idle"
    /\ p_lock = "none"
    /\ ~is_closing
    /\ p_lock' = "ui"
    /\ is_closing' = TRUE
    /\ ui_pc' = "closing_cancel"
    /\ UNCHANGED <<
        h_lock, ui_target, w_pc, w_job, wake_pending, dirty_mask, ui_dirty,
        host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

\* `Presenter.end` Step 2: while holding `p.mu`, acquires & releases `h.mu` (`p.mu -> h.mu`)
\* for every host to set `host_stopping[h]` and cancel transport, then releases `p.mu`
\* BEFORE joining worker threads (`presenter.zig:476-485`).
\* Once all hosts are stopping during close, no further UI ops or engine faults can fire,
\* so dead budget counters collapse cleanly without losing any worker-teardown interleavings.
UiCloseCancelAll ==
    /\ ui_pc = "closing_cancel"
    /\ p_lock = "ui"
    /\ \A h \in Hosts : h_lock[h] = "none"
    /\ host_stopping' = [h \in Hosts |-> TRUE]
    /\ transport_cancelled' = [h \in Hosts |-> TRUE]
    /\ p_lock' = "none"
    /\ ui_pc' = "closing_join"
    /\ ui_seen_hist' = [h \in Hosts |-> 0]
    /\ ops_used' = MaxOps
    /\ faults_used' = MaxFaults
    /\ UNCHANGED <<
        h_lock, ui_target, w_pc, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_phase, shown_hist, calls_hist, follower_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, had_fault
       >>

\* `Presenter.end` Step 3: joins all exited workers and destroys/wipes all remaining jobs (`presenter.zig:485-490`).
UiCloseJoin ==
    /\ ui_pc = "closing_join"
    /\ p_lock = "none"
    /\ \A h \in Hosts : w_pc[h] = "exited"
    /\ ui_pc' = "closed"
    /\ jobs' = [j \in JobIds |-> FreeJob]
    /\ ui_job_view' = [j \in JobIds |-> "free"]
    /\ wake_pending' = FALSE
    /\ dirty_mask' = {}
    /\ ui_dirty' = {}
    /\ UNCHANGED <<
        p_lock, h_lock, ui_target, w_pc, w_job,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

(* ========================================================================= *)
(* 2. PER-HOST WORKER THREAD ACTIONS (`presenter_host.zig`, `presenter_calls.zig`) *)
(* ========================================================================= *)

\* `Host.connect` Step 1 (`Live.connect` + `Live.publish`): acquires `h.mu` ONLY (never holding `p.mu`).
\* Avoids redundant backoff busy-spins when already `disconnected` while engine is still down.
WorkerConnectLockH(h) ==
    /\ w_pc[h] = "idle"
    /\ ~IsLive(h)
    /\ (host_phase[h] # "disconnected" \/ eng_up[h])
    /\ ~host_stopping[h]
    /\ h_lock[h] = "none"
    /\ p_lock # h
    /\ h_lock' = [h_lock EXCEPT ![h] = "worker"]
    /\ w_pc' = [w_pc EXCEPT ![h] = "connecting_h"]
    /\ UNCHANGED <<
        p_lock, ui_pc, ui_target, w_job, wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerConnectLockHAny == \E h \in Hosts : WorkerConnectLockH(h)

\* `Host.connect` Step 2: publishes `calls` and `follower`, releases `h.mu` BEFORE acquiring `p.mu`.
\* If engine down or cancelled -> goes to disconnect; else pins `calls_hist` and `follower_hist`.
WorkerConnectReleaseH(h) ==
    /\ w_pc[h] = "connecting_h"
    /\ h_lock[h] = "worker"
    /\ h_lock' = [h_lock EXCEPT ![h] = "none"]
    /\ IF transport_cancelled[h] \/ ~eng_up[h]
       THEN /\ calls_hist' = [calls_hist EXCEPT ![h] = 0]
            /\ follower_hist' = [follower_hist EXCEPT ![h] = 0]
            /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_p"]
       ELSE /\ calls_hist' = [calls_hist EXCEPT ![h] = eng_hist[h]]
            /\ follower_hist' = [follower_hist EXCEPT ![h] = eng_hist[h]]
            /\ w_pc' = [w_pc EXCEPT ![h] = "connecting_commit"]
    /\ UNCHANGED <<
        p_lock, ui_pc, ui_target, w_job, wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, ui_seen_hist, eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerConnectReleaseHAny == \E h \in Hosts : WorkerConnectReleaseH(h)

\* `Host.commitWhole`: acquires `p.mu` (NOT holding `h.mu`), swaps projection, updates `shown_hist[h]`,
\* and calls `forgetHistory` on history change `H1 -> H2`.
WorkerCommitWhole(h) ==
    /\ w_pc[h] = "connecting_commit"
    /\ p_lock = "none"
    /\ h_lock[h] # "worker"
    /\ LET isOther == shown_hist[h] > 0 /\ shown_hist[h] # follower_hist[h]
           jAfterRefuse == IF isOther THEN RefuseHostQueuedJobs(jobs, h, "history_changed") ELSE jobs
           jFinal == IF isOther THEN PurgeHostEndedJobs(jAfterRefuse, h) ELSE jAfterRefuse
           bumpedJobs == isOther /\ (HasQueuedJob(h) \/ (FaultMode # "stale_key_leak" /\ HasEndedHostJob(h)))
       IN /\ shown_hist' = [shown_hist EXCEPT ![h] = follower_hist[h]]
          /\ host_phase' = [host_phase EXCEPT ![h] = "live"]
          /\ act_state' = [act_state EXCEPT ![h] =
                IF isOther /\ act_state[h] \in {"sending", "accepted"} THEN "unknown" ELSE act_state[h]]
          /\ act_hist' = [act_hist EXCEPT ![h] =
                IF isOther /\ act_state[h] \in {"sending", "accepted"} THEN 0 ELSE act_hist[h]]
          /\ jobs' = jFinal
          /\ w_pc' = [w_pc EXCEPT ![h] = "idle"]
          /\ Bump({"fleet", "projection", "actions", "record"} \cup (IF bumpedJobs THEN {"jobs"} ELSE {}))
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled,
        calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerCommitWholeAny == \E h \in Hosts : WorkerCommitWhole(h)

\* `Host.follow` / `commitEvents`: while live, detects disconnect/rebuild or applies events.
WorkerFollow(h) ==
    /\ w_pc[h] = "idle"
    /\ IsLive(h)
    /\ ~host_stopping[h]
    /\ p_lock = "none"
    /\ (~eng_up[h] \/ eng_hist[h] # calls_hist[h] \/ eng_event[h])
    /\ IF ~eng_up[h] \/ eng_hist[h] # calls_hist[h]
       THEN \* Connection dropped or engine rebuilt -> disconnect under h.mu, then enter(.disconnected/.resyncing)
            /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
            /\ eng_event' = [eng_event EXCEPT ![h] = FALSE]
            /\ UNCHANGED <<act_state, act_hist, wake_pending, dirty_mask>>
       ELSE \* Apply events on same history: settle accepted action if any, bump projection/record/actions.
            /\ eng_event' = [eng_event EXCEPT ![h] = FALSE]
            /\ act_state' = [act_state EXCEPT ![h] =
                    IF act_state[h] = "accepted" THEN "done" ELSE act_state[h]]
            /\ act_hist' = [act_hist EXCEPT ![h] =
                    IF act_state[h] = "accepted" THEN 0 ELSE act_hist[h]]
            /\ Bump({"projection", "actions", "record"})
            /\ UNCHANGED w_pc
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, jobs, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerFollowAny == \E h \in Hosts : WorkerFollow(h)

\* `Host.carryOut` (Action) Step 1: acquires `p.mu`, picks `.sending` action, marks `w_pc = "act_running"`.
WorkerStartAction(h) ==
    /\ w_pc[h] = "idle"
    /\ IsLive(h)
    /\ ~host_stopping[h]
    /\ p_lock = "none"
    /\ act_state[h] = "sending"
    /\ w_pc' = [w_pc EXCEPT ![h] = "act_running"]
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerStartActionAny == \E h \in Hosts : WorkerStartAction(h)

\* `Host.carryOut` (Action) Step 2: executes on `calls` pinned to `calls_hist[h]`.
\* Engine refuses with HistoryChanged if `eng_hist[h] # calls_hist[h]`.
WorkerFinishAction(h) ==
    /\ w_pc[h] = "act_running"
    /\ p_lock = "none"
    /\ IF transport_cancelled[h] \/ ~eng_up[h]
       THEN /\ act_state' = [act_state EXCEPT ![h] = "unknown"]
            /\ act_hist' = [act_hist EXCEPT ![h] = 0]
            /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
            /\ stale_exec_viol' = stale_exec_viol
            /\ Bump({"actions"})
       ELSE IF eng_hist[h] # calls_hist[h]
       THEN \* Pinned `Client` refuses cross-history execution (`presenter_calls.zig:127`)
            /\ act_state' = [act_state EXCEPT ![h] = "refused"]
            /\ act_hist' = [act_hist EXCEPT ![h] = 0]
            /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
            /\ stale_exec_viol' = stale_exec_viol
            /\ Bump({"actions"})
       ELSE \* Accepted on matching history `eng_hist[h] = calls_hist[h]`
            /\ stale_exec_viol' = (stale_exec_viol \/ (act_hist[h] # eng_hist[h]))
            /\ act_state' = [act_state EXCEPT ![h] = "accepted"]
            /\ act_hist' = [act_hist EXCEPT ![h] = 0]
            /\ w_pc' = [w_pc EXCEPT ![h] = "idle"]
            /\ Bump({"actions"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, jobs, ui_job_view,
        faults_used, ops_used, had_fault
       >>

WorkerFinishActionAny == \E h \in Hosts : WorkerFinishAction(h)

\* `Host.carryOut` (Job) Step 1: acquires `p.mu`, pops queued `PreviewKey` job -> `under_way`,
\* and bumps `TOPIC_JOBS` (`presenter_calls.zig:94-95`).
\* Mutant 2 (`FaultMode = "missing_jobs_bump"`): omits `Bump({"jobs"})` on `.queued -> .under_way`.
WorkerStartJob(h, j) ==
    /\ w_pc[h] = "idle"
    /\ IsLive(h)
    /\ ~host_stopping[h]
    /\ p_lock = "none"
    /\ jobs[j].state = "queued"
    /\ jobs[j].host = h
    /\ jobs' = [jobs EXCEPT ![j].state = "under_way"]
    /\ w_pc' = [w_pc EXCEPT ![h] = "job_running"]
    /\ w_job' = [w_job EXCEPT ![h] = j]
    /\ IF FaultMode = "missing_jobs_bump"
       THEN UNCHANGED <<wake_pending, dirty_mask>>
       ELSE Bump({"jobs"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerStartJobAny == \E h \in Hosts, j \in JobIds : WorkerStartJob(h, j)

\* `Host.doJob` -> `Presenter.endJob` (`presenter_calls.zig:215-248`, `presenter.zig:748-773`):
\* Reads `PreviewKey` via pinned `calls`; settles job under `p.mu`, enforces `MaxUnread`, bumps `jobs`.
WorkerEndJob(h) ==
    /\ w_pc[h] = "job_running"
    /\ p_lock = "none"
    /\ LET j == w_job[h]
       IN /\ j \in JobIds
          /\ IF transport_cancelled[h] \/ ~eng_up[h]
             THEN /\ jobs' = SettleOneJob(jobs, j, "unreachable", FALSE)
                  /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
                  /\ stale_exec_viol' = stale_exec_viol
             ELSE IF eng_hist[h] # calls_hist[h]
             THEN \* Pinned ReadClient rejects cross-history `preview_key` read
                  /\ jobs' = SettleOneJob(jobs, j, "history_changed", FALSE)
                  /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
                  /\ stale_exec_viol' = stale_exec_viol
             ELSE \* Succeeds on matching history; key bytes stored in `job.result`
                  /\ stale_exec_viol' = (stale_exec_viol \/ (jobs[j].pin_hist # eng_hist[h]))
                  /\ jobs' = SettleOneJob(jobs, j, "ok", TRUE)
                  /\ w_pc' = [w_pc EXCEPT ![h] = "idle"]
          /\ w_job' = [w_job EXCEPT ![h] = 0]
          /\ Bump({"jobs"})
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist, ui_job_view,
        faults_used, ops_used, had_fault
       >>

WorkerEndJobAny == \E h \in Hosts : WorkerEndJob(h)

\* `Host.work` observes `host_stopping[h]` under `p.mu` while idle and begins clean teardown (`disconnect_h`).
WorkerNoticeStop(h) ==
    /\ w_pc[h] = "idle"
    /\ p_lock = "none"
    /\ host_stopping[h]
    /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_h"]
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerNoticeStopAny == \E h \in Hosts : WorkerNoticeStop(h)

\* `Live.disconnect` Step 1: acquires `h.mu` ONLY (`Live.cancel_mu`) and clears transport handles.
\* Clean protocol: releases `h.mu` immediately before moving to `disconnect_p` (which needs `p.mu`).
\* Mutant 1 (`FaultMode = "ab_ba_lock"`): HOLDS `h.mu` into `disconnect_p`, inverting lock order
\* (`h.mu -> p.mu`) and deadlocking AB-BA against `unfollow_host` (`p.mu -> h.mu`)!
WorkerDisconnectLockH(h) ==
    /\ w_pc[h] = "disconnect_h"
    /\ h_lock[h] = "none"
    /\ p_lock # h
    /\ calls_hist' = [calls_hist EXCEPT ![h] = 0]
    /\ follower_hist' = [follower_hist EXCEPT ![h] = 0]
    /\ w_pc' = [w_pc EXCEPT ![h] = "disconnect_p"]
    /\ h_lock' = IF FaultMode = "ab_ba_lock"
                 THEN [h_lock EXCEPT ![h] = "worker"]
                 ELSE h_lock
    /\ UNCHANGED <<
        p_lock, ui_pc, ui_target, w_job, wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, ui_seen_hist, eng_up, eng_hist, eng_event, act_state, act_hist,
        jobs, ui_job_view, stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerDisconnectLockHAny == \E h \in Hosts : WorkerDisconnectLockH(h)

\* `Host.enter(.disconnected/.resyncing)` + `refuseUnsent` (and `Host.work` final teardown if stopping).
\* Acquires `p.mu`, sets phase, refuses queued jobs & sending actions, purges ended keys if exiting,
\* bumps affected topics, and exits if `host_stopping[h]`.
WorkerDisconnectEnter(h) ==
    /\ w_pc[h] = "disconnect_p"
    /\ p_lock = "none"
    /\ LET stopping == host_stopping[h]
           newPhase == IF stopping \/ ~eng_up[h] THEN "disconnected" ELSE "resyncing"
           jAfterRefuse == RefuseHostQueuedJobs(jobs, h, "closed")
           jFinal == IF stopping THEN PurgeHostEndedJobs(jAfterRefuse, h) ELSE jAfterRefuse
           bumpedJobs == HasQueuedJob(h) \/ (stopping /\ FaultMode # "stale_key_leak" /\ HasEndedHostJob(h))
           bumpedAct == act_state[h] = "sending" \/ (stopping /\ act_state[h] = "accepted")
       IN /\ host_phase' = [host_phase EXCEPT ![h] = newPhase]
          /\ jobs' = jFinal
          /\ act_state' = [act_state EXCEPT ![h] =
                IF stopping THEN "none"
                ELSE IF act_state[h] = "sending" THEN "refused"
                ELSE act_state[h]]
          /\ act_hist' = [act_hist EXCEPT ![h] =
                IF stopping \/ act_state[h] = "sending" THEN 0 ELSE act_hist[h]]
          /\ shown_hist' = [shown_hist EXCEPT ![h] = IF stopping THEN 0 ELSE shown_hist[h]]
          /\ w_pc' = [w_pc EXCEPT ![h] = IF stopping THEN "exited" ELSE "idle"]
          /\ h_lock' = IF h_lock[h] = "worker" THEN [h_lock EXCEPT ![h] = "none"] ELSE h_lock
          /\ Bump({"fleet"}
                  \cup (IF bumpedJobs THEN {"jobs"} ELSE {})
                  \cup (IF bumpedAct THEN {"actions"} ELSE {})
                  \cup (IF stopping THEN {"record"} ELSE {}))
    /\ UNCHANGED <<
        p_lock, ui_pc, ui_target, w_job, ui_dirty,
        is_closing, host_stopping, transport_cancelled,
        calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, eng_event, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

WorkerDisconnectEnterAny == \E h \in Hosts : WorkerDisconnectEnter(h)

(* ========================================================================= *)
(* 3. ENGINE & FAULT ACTIONS (Multi-host remote/local engines)               *)
(* ========================================================================= *)

\* Engine `h` disconnects (network drop / engine crash).
EngineDisconnect(h) ==
    /\ ui_pc # "closed"
    /\ ~host_stopping[h]
    /\ eng_up[h]
    /\ faults_used < MaxFaults
    /\ (faults_used = 0 => h = "h1")
    /\ eng_up' = [eng_up EXCEPT ![h] = FALSE]
    /\ eng_event' = [eng_event EXCEPT ![h] = FALSE]
    /\ faults_used' = faults_used + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_hist, act_state, act_hist, jobs, ui_job_view,
        stale_exec_viol, ops_used
       >>

EngineDisconnectAny == \E h \in Hosts : EngineDisconnect(h)

\* Disconnected engine `h` restarts / becomes reachable again.
EngineRecover(h) ==
    /\ ui_pc # "closed"
    /\ ~host_stopping[h]
    /\ ~eng_up[h]
    /\ eng_up' = [eng_up EXCEPT ![h] = TRUE]
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_hist, eng_event, act_state, act_hist, jobs, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

EngineRecoverAny == \E h \in Hosts : EngineRecover(h)

\* Engine `h` rebuilds from H1 (1) to H2 (2) with a fresh HistoryId.
EngineRebuild(h) ==
    /\ ui_pc # "closed"
    /\ ~host_stopping[h]
    /\ eng_hist[h] = 1
    /\ faults_used < MaxFaults
    /\ (faults_used = 0 => h = "h1")
    /\ eng_hist' = [eng_hist EXCEPT ![h] = 2]
    /\ eng_event' = [eng_event EXCEPT ![h] = FALSE]
    /\ faults_used' = faults_used + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, act_state, act_hist, jobs, ui_job_view,
        stale_exec_viol, ops_used
       >>

EngineRebuildAny == \E h \in Hosts : EngineRebuild(h)

\* Engine `h` emits a state event to settle an accepted operation (driving `commitEvents`).
EngineEmitEvent(h) ==
    /\ ui_pc # "closed"
    /\ eng_up[h]
    /\ IsLive(h)
    /\ eng_hist[h] = calls_hist[h]
    /\ act_state[h] = "accepted"
    /\ ~eng_event[h]
    /\ eng_event' = [eng_event EXCEPT ![h] = TRUE]
    /\ UNCHANGED <<
        p_lock, h_lock, ui_pc, ui_target, w_pc, w_job,
        wake_pending, dirty_mask, ui_dirty,
        is_closing, host_stopping, transport_cancelled, host_phase,
        shown_hist, calls_hist, follower_hist, ui_seen_hist,
        eng_up, eng_hist, act_state, act_hist, jobs, ui_job_view,
        stale_exec_viol, faults_used, ops_used, had_fault
       >>

EngineEmitEventAny == \E h \in Hosts : EngineEmitEvent(h)

\* Explicit terminal idle step once closed so TLC deadlock checking catches genuine stuck states.
Quiesce ==
    /\ ui_pc = "closed"
    /\ UNCHANGED vars

(* ========================================================================= *)
(* NEXT-STATE RELATION & WEAK FAIRNESS                                       *)
(* ========================================================================= *)

Next ==
    \/ UiPollVersions
    \/ UiReadTopics
    \/ UiReadJobResultAny
    \/ UiShow
    \/ UiActMutationAny
    \/ UiActPreviewKeyAny
    \/ UiUnfollowStartAny
    \/ UiUnfollowCancel
    \/ UiCloseStart
    \/ UiCloseCancelAll
    \/ UiCloseJoin
    \/ WorkerConnectLockHAny
    \/ WorkerConnectReleaseHAny
    \/ WorkerCommitWholeAny
    \/ WorkerFollowAny
    \/ WorkerStartActionAny
    \/ WorkerFinishActionAny
    \/ WorkerStartJobAny
    \/ WorkerEndJobAny
    \/ WorkerNoticeStopAny
    \/ WorkerDisconnectLockHAny
    \/ WorkerDisconnectEnterAny
    \/ EngineDisconnectAny
    \/ EngineRecoverAny
    \/ EngineRebuildAny
    \/ EngineEmitEventAny
    \/ Quiesce

Fairness ==
    /\ WF_vars(UiPollVersions)
    /\ WF_vars(UiReadTopics)
    /\ \A j \in JobIds : WF_vars(UiReadJobResult(j))
    /\ WF_vars(UiUnfollowCancel)
    /\ WF_vars(UiCloseCancelAll)
    /\ WF_vars(UiCloseJoin)
    /\ \A h \in Hosts : WF_vars(WorkerConnectLockH(h))
    /\ \A h \in Hosts : WF_vars(WorkerConnectReleaseH(h))
    /\ \A h \in Hosts : WF_vars(WorkerCommitWhole(h))
    /\ \A h \in Hosts : WF_vars(WorkerFollow(h))
    /\ \A h \in Hosts : WF_vars(WorkerStartAction(h))
    /\ \A h \in Hosts : WF_vars(WorkerFinishAction(h))
    /\ \A h \in Hosts, j \in JobIds : WF_vars(WorkerStartJob(h, j))
    /\ \A h \in Hosts : WF_vars(WorkerEndJob(h))
    /\ \A h \in Hosts : WF_vars(WorkerNoticeStop(h))
    /\ \A h \in Hosts : WF_vars(WorkerDisconnectLockH(h))
    /\ \A h \in Hosts : WF_vars(WorkerDisconnectEnter(h))
    /\ \A h \in Hosts : WF_vars(EngineRecover(h))

Spec == Init /\ [][Next]_vars /\ Fairness

(* ========================================================================= *)
(* SAFETY INVARIANTS (All 5 required invariants + TypeOK)                    *)
(* ========================================================================= *)

\* 1. LockOrderSafe:
\*    - No worker ever acquires/wants `p.mu` (`connecting_commit`, `disconnect_p`)
\*      while holding `h.mu` (`h_lock[h] = "worker"`).
\*    - UI never holds `p.mu` while waiting to join workers (`closing_join`),
\*      and never holds `h.mu` while acquiring `p.mu`.
LockOrderSafe ==
    /\ ~(p_lock = "ui" /\ ui_pc = "closing_join")
    /\ \A h \in Hosts :
        /\ ~(h_lock[h] = "worker" /\ w_pc[h] \in {"connecting_commit", "disconnect_p"})
        /\ ~(h_lock[h] = "ui" /\ p_lock # "ui")

\* 2. NoPreviewKeyLeak:
\*    - Every one-shot `PreviewKey` result in memory (`has_key`) belongs to an active
\*      `"ended"` job in an open presenter whose host has NOT rebuilt to another history
\*      and has NOT exited via `unfollow_host`.
\*    - No key is ever dropped unwiped (`~leaked`), and closed presenters hold zero keys.
NoPreviewKeyLeak ==
    /\ \A j \in JobIds :
        /\ ~jobs[j].leaked
        /\ (jobs[j].state = "free" => ~jobs[j].has_key)
        /\ (jobs[j].has_key =>
                /\ jobs[j].state = "ended"
                /\ ui_pc # "closed"
                /\ jobs[j].host \in Hosts
                /\ shown_hist[jobs[j].host] = jobs[j].pin_hist
                /\ w_pc[jobs[j].host] # "exited")
    /\ (ui_pc = "closed" => \A j \in JobIds : jobs[j].state = "free" /\ ~jobs[j].has_key)

\* 3. NoStaleHistoryMutationOrPreview:
\*    - An action or `PreviewKey` job pinned to H1 is NEVER accepted/executed on H2
\*      and NEVER opened after rebuild to H2 (`~stale_exec_viol`).
\*    - No queued/under_way job or sending action can have `pin_hist # shown_hist[h]`
\*      while host `h` is live on another history.
NoStaleHistoryMutationOrPreview ==
    /\ ~stale_exec_viol
    /\ \A h \in Hosts :
        (IsLive(h) /\ w_pc[h] # "disconnect_p") =>
            /\ calls_hist[h] = shown_hist[h]
            /\ follower_hist[h] = shown_hist[h]
            /\ (act_state[h] = "sending" => act_hist[h] = shown_hist[h])
    /\ \A j \in JobIds :
        (jobs[j].state \in {"queued", "under_way"} /\ IsLive(jobs[j].host))
        => (jobs[j].pin_hist = shown_hist[jobs[j].host])

\* 4. NoUnwokenCloseWaiter:
\*    - Whenever any job moves state (`.queued -> .under_way`, or `.queued/.under_way -> .ended`,
\*      including during `close` / `unfollow_host` cancellation), `TOPIC_JOBS` is bumped and
\*      `wake_fd` is pending (or already polled into `ui_dirty`) until UI observes the new state.
NoUnwokenCloseWaiter ==
    \A j \in JobIds :
        (jobs[j].state # "free" /\ jobs[j].state # ui_job_view[j] /\ ui_pc # "closed")
        => (("jobs" \in dirty_mask /\ wake_pending) \/ "jobs" \in ui_dirty)

\* 5. BoundedJobsAndMemory:
\*    - Unread `.ended` jobs never exceed `MaxUnread`, total active jobs remain within `JobIds`,
\*      and dirty topic masks remain strictly bounded by `Topics`.
BoundedJobsAndMemory ==
    /\ Cardinality({j \in JobIds : jobs[j].state = "ended"}) <= MaxUnread
    /\ Cardinality({j \in JobIds : jobs[j].state # "free"}) <= Cardinality(JobIds)
    /\ Cardinality(dirty_mask) <= Cardinality(Topics)
    /\ Cardinality(ui_dirty) <= Cardinality(Topics)

(* ========================================================================= *)
(* TEMPORAL LIVENESS PROPERTIES (under weak fairness WF_vars)                *)
(* ========================================================================= *)

\* 6a. CloseTerminates:
\*     Calling `close` eventually cancels & joins every host worker, drains & wipes all jobs,
\*     and reaches `ui_pc = "closed"`.
CloseTerminates ==
    [](is_closing => <>(ui_pc = "closed"
                        /\ (\A h \in Hosts : w_pc[h] = "exited")
                        /\ (\A j \in JobIds : jobs[j].state = "free" /\ ~jobs[j].has_key)))

\* 6b. PreviewKeySettled:
\*     Every queued/under_way/ended `PreviewKey` job eventually settles and is wiped/freed.
PreviewKeySettled ==
    \A j \in JobIds :
        [](jobs[j].state # "free" => <>(jobs[j].state = "free" /\ ~jobs[j].has_key))

\* 6c. NoFaultProgress (protocol-models.md witness):
\*     With zero faults and no close/unfollow, every host reaches `live` on H1 and UI observes it,
\*     and any queued `PreviewKey` job completes with `code = "ok"` and its key.
NoFaultProgress ==
    ([](~had_fault /\ ~is_closing /\ (\A h \in Hosts : ~host_stopping[h])))
    => (/\ \A h \in Hosts : <>(host_phase[h] = "live" /\ shown_hist[h] = 1 /\ ui_seen_hist[h] = 1)
        /\ \A j \in JobIds : [](jobs[j].state = "queued" => <>(jobs[j].state = "ended" /\ jobs[j].code = "ok" /\ jobs[j].has_key)))

=============================================================================
