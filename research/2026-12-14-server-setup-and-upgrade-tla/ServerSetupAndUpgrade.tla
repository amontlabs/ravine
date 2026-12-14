----------------------- MODULE ServerSetupAndUpgrade -----------------------
(*
 * Protocol model for `server-set-up-from-add-server` and `server-updated-and-uninstalled`.
 *
 * Models:
 *   1. Read-only SSH preflight check (root prerequisites gating install).
 *   2. Staged SHA-256 verified push over SSH into `~/.local/lib/ravine/<ver>/`,
 *      never `chmod +x` or swapping unverified/corrupted payloads, and refusing
 *      to overwrite a foreign file at `~/.local/bin/ravine`.
 *   3. In-place upgrade from v1 to v2 with a live computer helper (`helperAlive`)
 *      surviving `systemctl --user restart` (`KillMode=process`, `--systemd-scope`)
 *      and v4 lease adoption without killing running computers.
 *   4. Post-install SSH CA key signing (`ravine server sign-key`) and Hello.versions
 *      negotiation (compatible overlap vs breaking refusal without server downgrade).
 *   5. Non-root uninstall removing only the three fixed user-owned install paths
 *      while keeping `~/.local/share/ravine` intact.
 *)

EXTENDS Naturals

CONSTANTS
    MaxFaults

VARIABLES
    prereqs,        \* "missing_root" | "ready"
    binSlot,        \* "absent" | "ravine_link" | "foreign"
    sshLink,        \* "closed" | "open" | "dropped"
    macPhase,       \* "idle" | "checking" | "root_wait" | "bin_blocked" | "pushing"
                    \* | "verifying" | "restarting" | "signing" | "live"
                    \* | "breaking_refused" | "uninstalling" | "uninstalled"
    stage,          \* "none" | "unverified" | "corrupted" | "verified" | "executable"
    installedVer,   \* 0 (none) | 1 (older) | 2 (current) | 3 (newer breaking)
    installedVerified, \* BOOLEAN: whether the active installed binary passed SHA-256 before chmod+x
    serviceState,   \* "absent" | "running_v1" | "restarting" | "running_v2" | "running_v3" | "stopped"
    helperAlive,    \* BOOLEAN: running VM helper in its own systemd scope
    leaseAdopted,   \* BOOLEAN: running engine adopted the surviving helper's v4/v5 lease
    caSigned,       \* BOOLEAN: Mac public key signed by server CA into CertificateFile
    dataIntact,     \* BOOLEAN: ~/.local/share/ravine untouched
    uninstallRequested, \* BOOLEAN: user chose Uninstall and remove
    faults          \* 0..MaxFaults

vars == <<
    prereqs, binSlot, sshLink, macPhase, stage, installedVer, installedVerified,
    serviceState, helperAlive, leaseAdopted, caSigned, dataIntact,
    uninstallRequested, faults
>>

TypeOK ==
    /\ prereqs \in {"missing_root", "ready"}
    /\ binSlot \in {"absent", "ravine_link", "foreign"}
    /\ sshLink \in {"closed", "open", "dropped"}
    /\ macPhase \in {
        "idle", "checking", "root_wait", "bin_blocked", "pushing",
        "verifying", "restarting", "signing", "live",
        "breaking_refused", "uninstalling", "uninstalled"
       }
    /\ stage \in {"none", "unverified", "corrupted", "verified", "executable"}
    /\ installedVer \in 0..3
    /\ installedVerified \in BOOLEAN
    /\ serviceState \in {"absent", "running_v1", "restarting", "running_v2", "running_v3", "stopped"}
    /\ helperAlive \in BOOLEAN
    /\ leaseAdopted \in BOOLEAN
    /\ caSigned \in BOOLEAN
    /\ dataIntact \in BOOLEAN
    /\ uninstallRequested \in BOOLEAN
    /\ faults \in 0..MaxFaults

(* Three starting server topologies:
 *   - Fresh Linux server missing root prereqs (needs user root command first)
 *   - Older v1 server with a live running computer helper (in-place update path)
 *   - Newer v3 breaking server (must fail closed on older Mac without downgrading)
 *   - Fresh server with a foreign file at ~/.local/bin/ravine (must refuse overwrite)
 *)
Init ==
    /\ sshLink = "closed"
    /\ macPhase = "idle"
    /\ stage = "none"
    /\ installedVerified = TRUE
    /\ caSigned = FALSE
    /\ dataIntact = TRUE
    /\ uninstallRequested = FALSE
    /\ faults = 0
    /\ \/ /\ prereqs = "missing_root"
          /\ binSlot = "absent"
          /\ installedVer = 0
          /\ serviceState = "absent"
          /\ helperAlive = FALSE
          /\ leaseAdopted = FALSE
       \/ /\ prereqs = "ready"
          /\ binSlot = "ravine_link"
          /\ installedVer = 1
          /\ serviceState = "running_v1"
          /\ helperAlive = TRUE
          /\ leaseAdopted = TRUE
       \/ /\ prereqs = "ready"
          /\ binSlot = "ravine_link"
          /\ installedVer = 3
          /\ serviceState = "running_v3"
          /\ helperAlive = TRUE
          /\ leaseAdopted = TRUE
       \/ /\ prereqs = "ready"
          /\ binSlot = "foreign"
          /\ installedVer = 0
          /\ serviceState = "absent"
          /\ helperAlive = FALSE
          /\ leaseAdopted = FALSE

(* --- 1. Read-only SSH preflight check --- *)

StartCheck ==
    /\ macPhase \in {"idle", "root_wait"}
    /\ sshLink = "closed"
    /\ sshLink' = "open"
    /\ macPhase' = "checking"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

CheckFindsRootNeeded ==
    /\ macPhase = "checking"
    /\ sshLink = "open"
    /\ prereqs = "missing_root"
    /\ sshLink' = "closed"
    /\ macPhase' = "root_wait"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

UserRunsRootCommand ==
    /\ macPhase = "root_wait"
    /\ prereqs = "missing_root"
    /\ prereqs' = "ready"
    /\ UNCHANGED <<binSlot, sshLink, macPhase, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

CheckFindsNewerBreaking ==
    /\ macPhase = "checking"
    /\ sshLink = "open"
    /\ prereqs = "ready"
    /\ installedVer = 3
    /\ sshLink' = "closed"
    /\ macPhase' = "breaking_refused"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

CheckFindsForeignBin ==
    /\ macPhase = "checking"
    /\ sshLink = "open"
    /\ prereqs = "ready"
    /\ installedVer < 2
    /\ binSlot = "foreign"
    /\ sshLink' = "closed"
    /\ macPhase' = "bin_blocked"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

CheckPassesToPush ==
    /\ macPhase = "checking"
    /\ sshLink = "open"
    /\ prereqs = "ready"
    /\ installedVer < 2
    /\ binSlot \in {"absent", "ravine_link"}
    /\ macPhase' = "pushing"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

(* --- 2. Staged SHA-256 verified transfer & atomic swap --- *)

StreamPayloadClean ==
    /\ macPhase = "pushing"
    /\ sshLink = "open"
    /\ stage = "none"
    /\ stage' = "unverified"
    /\ macPhase' = "verifying"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

StreamPayloadCorrupted ==
    /\ macPhase = "pushing"
    /\ sshLink = "open"
    /\ stage = "none"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ stage' = "corrupted"
    /\ macPhase' = "verifying"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested>>

VerifyRejectsCorrupted ==
    /\ macPhase = "verifying"
    /\ sshLink = "open"
    /\ stage = "corrupted"
    /\ stage' = "none"
    /\ sshLink' = "closed"
    /\ macPhase' = "idle"
    /\ UNCHANGED <<prereqs, binSlot, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

VerifyAcceptsAndChmod ==
    /\ macPhase = "verifying"
    /\ sshLink = "open"
    /\ stage = "unverified"
    /\ stage' = "verified"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, macPhase, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

ChmodVerifiedPayload ==
    /\ macPhase = "verifying"
    /\ sshLink = "open"
    /\ stage = "verified"
    /\ stage' = "executable"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, macPhase, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

SwapAndRestartService ==
    /\ macPhase = "verifying"
    /\ sshLink = "open"
    /\ stage = "executable"
    /\ binSlot \in {"absent", "ravine_link"}
    /\ installedVer' = 2
    /\ installedVerified' = (stage = "executable")
    /\ binSlot' = "ravine_link"
    /\ stage' = "none"
    /\ serviceState' = "restarting"
    /\ leaseAdopted' = FALSE
    /\ macPhase' = "restarting"
    \* KillMode=process + --systemd-scope: helperAlive is untouched across engine restart.
    /\ UNCHANGED <<prereqs, sshLink, helperAlive, caSigned, dataIntact, uninstallRequested, faults>>

(* --- 3. Engine v2 boots, migrates state, adopts running helper lease --- *)

EngineStartsAndAdopts ==
    /\ macPhase = "restarting"
    /\ sshLink = "open"
    /\ serviceState = "restarting"
    /\ serviceState' = "running_v2"
    /\ leaseAdopted' = helperAlive
    /\ macPhase' = "signing"
    /\ UNCHANGED <<prereqs, binSlot, sshLink, stage, installedVer, installedVerified, helperAlive, caSigned, dataIntact, uninstallRequested, faults>>

(* --- 4. Server SSH CA signs Mac's public key --- *)

SignMacKeyWithCa ==
    /\ macPhase = "signing"
    /\ sshLink = "open"
    /\ serviceState = "running_v2"
    /\ caSigned' = TRUE
    /\ sshLink' = "closed"
    /\ macPhase' = "live"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, dataIntact, uninstallRequested, faults>>

(* --- 5. Non-root uninstall removing only the three fixed user paths --- *)

RequestUninstall ==
    /\ macPhase = "live"
    /\ sshLink = "closed"
    /\ ~uninstallRequested
    /\ uninstallRequested' = TRUE
    /\ sshLink' = "open"
    /\ macPhase' = "uninstalling"
    /\ UNCHANGED <<prereqs, binSlot, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, faults>>

CompleteUninstall ==
    /\ macPhase = "uninstalling"
    /\ sshLink = "open"
    /\ installedVer' = 0
    /\ installedVerified' = TRUE
    /\ binSlot' = "absent"
    /\ serviceState' = "absent"
    /\ caSigned' = FALSE
    /\ leaseAdopted' = FALSE
    /\ sshLink' = "closed"
    /\ macPhase' = "uninstalled"
    \* Data directory `~/.local/share/ravine` and running helper scope are kept intact.
    /\ UNCHANGED <<prereqs, stage, helperAlive, dataIntact, uninstallRequested, faults>>

(* --- 6. Transport drop & recovery faults --- *)

DropSsh ==
    /\ sshLink = "open"
    /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ sshLink' = "dropped"
    /\ UNCHANGED <<prereqs, binSlot, macPhase, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested>>

RecoverFromDrop ==
    /\ sshLink = "dropped"
    /\ sshLink' = "closed"
    /\ stage' = "none"
    /\ macPhase' = IF macPhase = "uninstalling" THEN "live"
                   ELSE IF macPhase = "signing" /\ serviceState = "running_v2" THEN "signing"
                   ELSE IF macPhase = "restarting" THEN "restarting"
                   ELSE "idle"
    /\ UNCHANGED <<prereqs, binSlot, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

ReconnectAfterDrop ==
    /\ sshLink = "closed"
    /\ macPhase \in {"restarting", "signing"}
    /\ sshLink' = "open"
    /\ UNCHANGED <<prereqs, binSlot, macPhase, stage, installedVer, installedVerified, serviceState, helperAlive, leaseAdopted, caSigned, dataIntact, uninstallRequested, faults>>

(* Explicit terminal idle step so TLC deadlock checking catches genuine stuck states. *)
Quiesce ==
    /\ macPhase \in {"live", "uninstalled", "breaking_refused", "bin_blocked"}
    /\ sshLink = "closed"
    /\ UNCHANGED vars

Next ==
    \/ StartCheck
    \/ CheckFindsRootNeeded
    \/ UserRunsRootCommand
    \/ CheckFindsNewerBreaking
    \/ CheckFindsForeignBin
    \/ CheckPassesToPush
    \/ StreamPayloadClean
    \/ StreamPayloadCorrupted
    \/ VerifyRejectsCorrupted
    \/ VerifyAcceptsAndChmod
    \/ ChmodVerifiedPayload
    \/ SwapAndRestartService
    \/ EngineStartsAndAdopts
    \/ SignMacKeyWithCa
    \/ RequestUninstall
    \/ CompleteUninstall
    \/ DropSsh
    \/ RecoverFromDrop
    \/ ReconnectAfterDrop
    \/ Quiesce

Fairness ==
    /\ WF_vars(StartCheck)
    /\ WF_vars(CheckFindsRootNeeded)
    /\ SF_vars(UserRunsRootCommand)
    /\ WF_vars(CheckFindsNewerBreaking)
    /\ WF_vars(CheckFindsForeignBin)
    /\ WF_vars(CheckPassesToPush)
    /\ WF_vars(StreamPayloadClean)
    /\ WF_vars(VerifyRejectsCorrupted)
    /\ WF_vars(VerifyAcceptsAndChmod)
    /\ WF_vars(ChmodVerifiedPayload)
    /\ WF_vars(SwapAndRestartService)
    /\ WF_vars(EngineStartsAndAdopts)
    /\ WF_vars(SignMacKeyWithCa)
    /\ WF_vars(CompleteUninstall)
    /\ WF_vars(RecoverFromDrop)
    /\ WF_vars(ReconnectAfterDrop)

Spec == Init /\ [][Next]_vars /\ Fairness

(* --- Safety Invariants --- *)

(* Root-missing servers never receive any staged files or install mutations. *)
NoInstallWhenRootNeeded ==
    prereqs = "missing_root" => (installedVer = 0 /\ stage = "none" /\ serviceState = "absent")

(* A corrupted or unverified payload is never marked executable or activated. *)
NoUnverifiedActivation ==
    /\ installedVerified = TRUE
    /\ (stage \in {"unverified", "corrupted"} => (installedVer # 2 /\ serviceState # "running_v2"))

(* A foreign file at ~/.local/bin/ravine is never overwritten or replaced by setup. *)
ForeignBinNeverReplaced ==
    binSlot = "foreign" => (installedVer = 0 /\ stage = "none")

(* A server running a newer breaking version (v3) is never downgraded by an older Mac. *)
NoServerDowngrade ==
    (serviceState = "running_v3") => (installedVer = 3 /\ macPhase # "live")

(* If a computer helper was running before an in-place update, it survives restart and is adopted once v2 is live. *)
RunningHelperSurvivesUpdate ==
    (macPhase = "live" /\ helperAlive) => (serviceState = "running_v2" /\ leaseAdopted)

(* Neither install, update, failure, nor uninstall ever deletes `~/.local/share/ravine`. *)
DataDirAlwaysPreserved ==
    dataIntact = TRUE

(* Live Mac always holds a CA-signed certificate and active v2 engine. *)
LiveImpliesVerifiedAndSigned ==
    macPhase = "live" => (installedVer = 2 /\ serviceState = "running_v2" /\ caSigned)

(* --- Temporal Liveness Properties --- *)

(* Every run reaches a terminal outcome (live, uninstalled, breaking_refused, or bin_blocked). *)
EventuallySettles ==
    <>(macPhase \in {"live", "uninstalled", "breaking_refused", "bin_blocked"})

(* No-fault progress witness: with zero faults and valid server prerequisites (not foreign bin or breaking v3),
 * setup/update always reaches `live` with v2 active and CA certificate signed. *)
NoFaultProgress ==
    []((faults = 0 /\ prereqs = "ready" /\ binSlot # "foreign" /\ installedVer < 3 /\ ~uninstallRequested)
        => <>(macPhase = "live" /\ installedVer = 2 /\ caSigned))

=============================================================================
