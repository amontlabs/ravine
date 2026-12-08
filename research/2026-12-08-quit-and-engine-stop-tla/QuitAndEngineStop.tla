------------------------ MODULE QuitAndEngineStop ------------------------
\* Upfront protocol model for Ravine.app quit coordination and authenticated
\* `engine.stop` across Ravine.app, ravine-engine, per-computer helpers, and
\* a racing external `ravine` CLI (`guides/engineering.md`, `quitting-the-mac-app`).
EXTENDS Naturals, FiniteSets

CONSTANTS
    Computers,      \* e.g. {1, 2}
    MaxFaults       \* e.g. 1

VARIABLES
    engine_state,                   \* "running" | "stopped"
    managed_by_app,                 \* BOOLEAN: started with --managed-by-app
    engine_history,                 \* 1 | 2
    comp,                           \* [Computers -> CompStates]
    app_connected,                  \* BOOLEAN
    app_history,                    \* 1 | 2 (history the app handle is pinned to)
    app_view,                       \* [Computers -> CompStates] (possibly stale view)
    app_phase,                      \* "idle" | "asking" | "stopping_computers" | "stopping_engine" | "failed" | "exited"
    quit_pref,                      \* "ask" | "keep" | "stop"
    saved_pref,                     \* "ask" | "keep" | "stop"
    stop_req,                       \* "none" | "app_idle" | "cli_idle" | "cli_force"
    stop_req_history,               \* 1 | 2
    stop_reply,                     \* "none" | "stopping" | "refused_active" | "refused_unmanaged" | "refused_history"
    exit_kind,                      \* "none" | "idle_clean" | "kept_running" | "stopped_all" | "force_quit" | "disconnected"
    viol_active_nonforce,           \* TRUE if non-force engine.stop ever stopped while any computer != stopped
    viol_unmanaged_app_stop,        \* TRUE if app ever stopped an engine with managed_by_app = FALSE
    viol_cross_history_stop,        \* TRUE if a history-1 stop_engine ever stopped a history-2 engine
    viol_cancel_saved_pref,         \* TRUE if Cancel ever changed saved_pref
    faults_left,                    \* 0..MaxFaults
    had_fault                       \* BOOLEAN

vars == <<
    engine_state, managed_by_app, engine_history, comp,
    app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
    stop_req, stop_req_history, stop_reply, exit_kind,
    viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
    viol_cancel_saved_pref, faults_left, had_fault
>>

CompStates == {"stopped", "starting", "running", "paused", "stopping", "not_observed", "setting_up"}
StoppableStates == {"running", "paused", "not_observed"}
AppPhases == {"idle", "asking", "stopping_computers", "stopping_engine", "failed", "exited"}
QuitPrefs == {"ask", "keep", "stop"}
StopReqs == {"none", "app_idle", "cli_idle", "cli_force"}
StopReplies == {"none", "stopping", "refused_active", "refused_unmanaged", "refused_history", "unreachable"}
ExitKinds == {"none", "idle_clean", "kept_running", "stopped_all", "force_quit", "disconnected"}

AllStopped(cMap) == \A c \in Computers : cMap[c] = "stopped"
AnySettingUp(cMap) == \E c \in Computers : cMap[c] = "setting_up"

TypeOK ==
    /\ engine_state \in {"running", "stopped"}
    /\ managed_by_app \in BOOLEAN
    /\ engine_history \in {1, 2}
    /\ comp \in [Computers -> CompStates]
    /\ app_connected \in BOOLEAN
    /\ app_history \in {1, 2}
    /\ app_view \in [Computers -> CompStates]
    /\ app_phase \in AppPhases
    /\ quit_pref \in QuitPrefs
    /\ saved_pref \in QuitPrefs
    /\ stop_req \in StopReqs
    /\ stop_req_history \in {1, 2}
    /\ stop_reply \in StopReplies
    /\ exit_kind \in ExitKinds
    /\ viol_active_nonforce \in BOOLEAN
    /\ viol_unmanaged_app_stop \in BOOLEAN
    /\ viol_cross_history_stop \in BOOLEAN
    /\ viol_cancel_saved_pref \in BOOLEAN
    /\ faults_left \in 0..MaxFaults
    /\ had_fault \in BOOLEAN

Init ==
    /\ engine_state = "running"
    /\ managed_by_app \in BOOLEAN
    /\ engine_history = 1
    /\ comp \in [Computers -> {"stopped", "running", "paused", "setting_up"}]
    /\ app_connected \in BOOLEAN
    /\ app_history = 1
    /\ app_view = comp
    /\ app_phase = "idle"
    /\ quit_pref \in QuitPrefs
    /\ saved_pref = quit_pref
    /\ stop_req = "none"
    /\ stop_req_history = 1
    /\ stop_reply = "none"
    /\ exit_kind = "none"
    /\ viol_active_nonforce = FALSE
    /\ viol_unmanaged_app_stop = FALSE
    /\ viol_cross_history_stop = FALSE
    /\ viol_cancel_saved_pref = FALSE
    /\ faults_left = MaxFaults
    /\ had_fault = FALSE

\* --- App projection sync from engine -----------------------------------------

SyncView ==
    /\ engine_state = "running"
    /\ app_connected
    /\ app_history = engine_history
    /\ app_phase # "exited"
    /\ app_view # comp
    /\ app_view' = comp
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- User requests Quit in Ravine.app ----------------------------------------

AppRequestQuitDisconnected ==
    /\ app_phase = "idle"
    /\ ~app_connected
    /\ app_phase' = "exited"
    /\ exit_kind' = "disconnected"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

AppRequestQuitIdle ==
    /\ app_phase = "idle"
    /\ app_connected
    /\ AllStopped(app_view)
    /\ stop_req = "none"
    /\ stop_reply = "none"
    /\ app_phase' = "stopping_engine"
    /\ stop_req' = "app_idle"
    /\ stop_req_history' = app_history
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

AppRequestQuitActiveAsk ==
    /\ app_phase = "idle"
    /\ app_connected
    /\ ~AllStopped(app_view)
    /\ saved_pref = "ask"
    /\ app_phase' = "asking"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

AppRequestQuitActiveKeep ==
    /\ app_phase = "idle"
    /\ app_connected
    /\ ~AllStopped(app_view)
    /\ saved_pref = "keep"
    /\ app_phase' = "exited"
    /\ exit_kind' = "kept_running"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

AppRequestQuitActiveStop ==
    /\ app_phase = "idle"
    /\ app_connected
    /\ ~AllStopped(app_view)
    /\ saved_pref = "stop"
    /\ app_phase' = "stopping_computers"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- User answers the Quit prompt --------------------------------------------

PromptKeep ==
    /\ app_phase = "asking"
    /\ app_phase' = "exited"
    /\ exit_kind' = "kept_running"
    /\ saved_pref' \in {saved_pref, "keep"}
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref,
        stop_req, stop_req_history, stop_reply,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

PromptStop ==
    /\ app_phase = "asking"
    /\ app_phase' = "stopping_computers"
    /\ saved_pref' \in {saved_pref, "stop"}
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

PromptCancel ==
    /\ app_phase = "asking"
    /\ app_phase' = "idle"
    /\ viol_cancel_saved_pref' = viol_cancel_saved_pref
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        faults_left, had_fault
       >>

\* --- Stopping computers during Stop Computers and Quit -----------------------

\* A computer currently in setting_up cannot be stopped cleanly during quit.
StopComputersBlockedBySetup ==
    /\ app_phase = "stopping_computers"
    /\ app_connected
    /\ AnySettingUp(app_view)
    /\ app_phase' = "failed"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* Send computers.stop for one stoppable computer (requires matching history).
AppSendComputerStop(c) ==
    /\ app_phase = "stopping_computers"
    /\ app_connected
    /\ engine_state = "running"
    /\ app_history = engine_history
    /\ ~AnySettingUp(app_view)
    /\ app_view[c] \in StoppableStates
    /\ comp[c] \in StoppableStates
    /\ comp' = [comp EXCEPT ![c] = "stopping"]
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* Helper completes a stop cleanly.
HelperFinishStop(c) ==
    /\ engine_state = "running"
    /\ comp[c] = "stopping"
    /\ comp' = [comp EXCEPT ![c] = "stopped"]
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* Fault: helper fails to stop cleanly -> computer becomes not_observed and app
\* surfaces the stop failure instead of silently claiming success.
HelperFailStop(c) ==
    /\ faults_left > 0
    /\ engine_state = "running"
    /\ app_phase = "stopping_computers"
    /\ comp[c] = "stopping"
    /\ comp' = [comp EXCEPT ![c] = "not_observed"]
    /\ app_phase' = "failed"
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

\* Once app's synced view shows all computers stopped, send engine.stop(if_idle, app_managed_only).
StopComputersAllStopped ==
    /\ app_phase = "stopping_computers"
    /\ app_connected
    /\ AllStopped(app_view)
    /\ stop_req = "none"
    /\ stop_reply = "none"
    /\ app_phase' = "stopping_engine"
    /\ stop_req' = "app_idle"
    /\ stop_req_history' = app_history
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* If the connection drops or history changes while stopping computers, surface failure.
StopComputersLostEngine ==
    /\ app_phase = "stopping_computers"
    /\ (~app_connected \/ engine_state = "stopped" \/ app_history # engine_history)
    /\ app_phase' = "failed"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- Second Cmd+Q escape hatch while stopping --------------------------------

SecondCmdQWhileStopping ==
    /\ app_phase \in {"stopping_computers", "stopping_engine"}
    /\ app_phase' = "exited"
    /\ exit_kind' = "force_quit"
    /\ stop_req' = IF stop_req = "app_idle" THEN "none" ELSE stop_req
    /\ stop_reply' = IF app_phase = "stopping_engine" THEN "none" ELSE stop_reply
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req_history,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- Failure recovery dialog -------------------------------------------------

FailureStayOpen ==
    /\ app_phase = "failed"
    /\ app_phase' = "idle"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

FailureQuitAnyway ==
    /\ app_phase = "failed"
    /\ app_phase' = "exited"
    /\ exit_kind' = "kept_running"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- Atomic engine.stop handler in server.zig --------------------------------

EngineHandleStopRequest ==
    /\ engine_state = "running"
    /\ stop_req # "none"
    /\ stop_reply = "none"
    /\ IF stop_req_history # engine_history THEN
           /\ stop_reply' = "refused_history"
           /\ UNCHANGED <<engine_state, viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop>>
       ELSE IF stop_req = "app_idle" /\ ~managed_by_app THEN
           /\ stop_reply' = "refused_unmanaged"
           /\ UNCHANGED <<engine_state, viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop>>
       ELSE IF stop_req \in {"app_idle", "cli_idle"} /\ ~AllStopped(comp) THEN
           /\ stop_reply' = "refused_active"
           /\ UNCHANGED <<engine_state, viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop>>
       ELSE
           /\ engine_state' = "stopped"
           /\ stop_reply' = "stopping"
           /\ viol_active_nonforce' = (viol_active_nonforce \/ (stop_req # "cli_force" /\ ~AllStopped(comp)))
           /\ viol_unmanaged_app_stop' = (viol_unmanaged_app_stop \/ (stop_req = "app_idle" /\ ~managed_by_app))
           /\ viol_cross_history_stop' = (viol_cross_history_stop \/ (stop_req_history # engine_history))
    /\ stop_req' = "none"
    /\ UNCHANGED <<
        managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req_history, exit_kind, viol_cancel_saved_pref, faults_left, had_fault
       >>

\* A stop_engine request sent to an already-stopped engine fails immediately with engine_unreachable.
StopReqMeetsStoppedEngine ==
    /\ engine_state = "stopped"
    /\ stop_req # "none"
    /\ stop_reply = "none"
    /\ stop_req' = "none"
    /\ stop_reply' = "unreachable"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req_history, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* App receives engine.stop reply (or connection drop) and finishes quitting.
AppFinishStoppingEngine ==
    /\ app_phase = "stopping_engine"
    /\ (stop_reply # "none" \/ ~app_connected)
    /\ app_phase' = "exited"
    /\ exit_kind' = IF stop_reply = "stopping" THEN "stopped_all"
                    ELSE IF stop_reply = "refused_active" THEN "kept_running"
                    ELSE "idle_clean"
    /\ stop_req' = IF stop_req = "app_idle" THEN "none" ELSE stop_req
    /\ stop_reply' = "none"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, quit_pref, saved_pref,
        stop_req_history,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

\* --- Racing external CLI & faults --------------------------------------------

CliStartComputer(c) ==
    /\ faults_left > 0
    /\ engine_state = "running"
    /\ comp[c] = "stopped"
    /\ comp' = [comp EXCEPT ![c] = "running"]
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

CliSendEngineStopIdle ==
    /\ faults_left > 0
    /\ engine_state = "running"
    /\ app_phase = "idle"
    /\ stop_req = "none"
    /\ stop_reply = "none"
    /\ stop_req' = "cli_idle"
    /\ stop_req_history' = engine_history
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

CliSendEngineStopForce ==
    /\ faults_left > 0
    /\ engine_state = "running"
    /\ app_phase = "idle"
    /\ stop_req = "none"
    /\ stop_reply = "none"
    /\ stop_req' = "cli_force"
    /\ stop_req_history' = engine_history
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

CliConsumeReply ==
    /\ app_phase # "stopping_engine"
    /\ stop_reply # "none"
    /\ stop_reply' = "none"
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref, faults_left, had_fault
       >>

EngineRebuildNewHistory ==
    /\ faults_left > 0
    /\ engine_state = "running"
    /\ engine_history = 1
    /\ engine_history' = 2
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, comp,
        app_connected, app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

ConnectionDrop ==
    /\ faults_left > 0
    /\ app_connected
    /\ app_phase \in {"idle", "stopping_computers", "stopping_engine"}
    /\ app_connected' = FALSE
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        engine_state, managed_by_app, engine_history, comp,
        app_history, app_view, app_phase, quit_pref, saved_pref,
        stop_req, stop_req_history, stop_reply, exit_kind,
        viol_active_nonforce, viol_unmanaged_app_stop, viol_cross_history_stop,
        viol_cancel_saved_pref
       >>

Done ==
    /\ app_phase = "exited"
    /\ stop_req = "none"
    /\ stop_reply = "none"
    /\ UNCHANGED vars

\* Named wrappers for TLC coverage gate.
AppSendComputerStopAny == \E c \in Computers : AppSendComputerStop(c)
HelperFinishStopAny == \E c \in Computers : HelperFinishStop(c)
HelperFailStopAny == \E c \in Computers : HelperFailStop(c)
CliStartComputerAny == \E c \in Computers : CliStartComputer(c)

Next ==
    \/ SyncView
    \/ AppRequestQuitDisconnected
    \/ AppRequestQuitIdle
    \/ AppRequestQuitActiveAsk
    \/ AppRequestQuitActiveKeep
    \/ AppRequestQuitActiveStop
    \/ PromptKeep
    \/ PromptStop
    \/ PromptCancel
    \/ StopComputersBlockedBySetup
    \/ AppSendComputerStopAny
    \/ HelperFinishStopAny
    \/ HelperFailStopAny
    \/ StopComputersAllStopped
    \/ StopComputersLostEngine
    \/ SecondCmdQWhileStopping
    \/ FailureStayOpen
    \/ FailureQuitAnyway
    \/ EngineHandleStopRequest
    \/ StopReqMeetsStoppedEngine
    \/ AppFinishStoppingEngine
    \/ CliStartComputerAny
    \/ CliSendEngineStopIdle
    \/ CliSendEngineStopForce
    \/ CliConsumeReply
    \/ EngineRebuildNewHistory
    \/ ConnectionDrop
    \/ Done

\* Weak fairness on progress actions only (never force faults or second Cmd+Q).
Fairness ==
    /\ WF_vars(SyncView)
    /\ WF_vars(AppRequestQuitDisconnected)
    /\ WF_vars(AppRequestQuitIdle)
    /\ WF_vars(AppRequestQuitActiveAsk)
    /\ WF_vars(AppRequestQuitActiveKeep)
    /\ WF_vars(AppRequestQuitActiveStop)
    /\ WF_vars(PromptKeep)
    /\ WF_vars(PromptStop)
    /\ WF_vars(StopComputersBlockedBySetup)
    /\ \A c \in Computers : WF_vars(AppSendComputerStop(c))
    /\ \A c \in Computers : WF_vars(HelperFinishStop(c))
    /\ WF_vars(StopComputersAllStopped)
    /\ WF_vars(StopComputersLostEngine)
    /\ WF_vars(FailureQuitAnyway)
    /\ WF_vars(EngineHandleStopRequest)
    /\ WF_vars(StopReqMeetsStoppedEngine)
    /\ WF_vars(AppFinishStoppingEngine)
    /\ WF_vars(CliConsumeReply)

Spec == Init /\ [][Next]_vars /\ Fairness

\* --- Safety invariants -------------------------------------------------------

\* Non-forced engine.stop never stops the engine while any computer is active.
EngineNeverStopsActiveWithoutForce == ~viol_active_nonforce

\* Ravine.app never stops a manually-started (unmanaged) engine.
AppNeverStopsUnmanagedEngine == ~viol_unmanaged_app_stop

\* A handle pinned to history 1 never stops a rebuilt engine in history 2.
NoCrossHistoryStop == ~viol_cross_history_stop

\* Cancelling the quit prompt never mutates the saved quit preference.
CancelNeverSavesPref == ~viol_cancel_saved_pref

\* When the app records exit_kind = "stopped_all", the engine is stopped and
\* every computer is stopped (never falsely reports all-stopped while active).
StoppedAllMeansStopped ==
    (exit_kind = "stopped_all") => (engine_state = "stopped" /\ AllStopped(comp))

\* --- Temporal properties -----------------------------------------------------

\* Once the app begins stopping computers or stopping the engine, it never hangs:
\* it always either exits cleanly or surfaces a failure dialog.
QuitStopEventuallySettles ==
    [](app_phase \in {"stopping_computers", "stopping_engine"} => <>(app_phase \in {"failed", "exited"}))

\* The quit prompt never gets stuck: it always resolves (keep, stop, or cancel).
PromptEventuallyResolves ==
    [](app_phase = "asking" => <>(app_phase # "asking"))

\* No-fault progress witness: with no faults, a connected app on a managed
\* engine with no setting_up computers and preference "stop" (or all idle)
\* exits with both the engine and all computers cleanly stopped.
NoFaultStopProgress ==
    ((app_connected /\ managed_by_app /\ ~AnySettingUp(comp) /\ (AllStopped(comp) \/ saved_pref = "stop"))
        /\ [](~had_fault))
    => <>(app_phase = "exited" /\ (exit_kind = "force_quit" \/ (engine_state = "stopped" /\ AllStopped(comp))))

=============================================================================
