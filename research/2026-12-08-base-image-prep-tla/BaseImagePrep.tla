--------------------------- MODULE BaseImagePrep ---------------------------
\* Upfront protocol model for first-start Ubuntu base-image acquisition,
\* resumable download, whole-disk ext4 conversion, offline ravine-helper
\* prep boot, and atomic key+disk publish with concurrent engine workers
\* and crash recovery (`guides/engineering.md`, `computer-image`).
EXTENDS Naturals, FiniteSets

CONSTANTS
    Workers,        \* Concurrent engine workers requesting base/disk.raw (e.g. {1, 2})
    TotalChunks,    \* Download chunks needed for ubuntu.img (e.g. 2)
    MaxFaults,      \* Bounded fault budget for crashes/offline/corrupt/helper-crash
    MaxAttempts     \* Bounded prep boot attempts

VARIABLES
    worker,             \* [Workers -> state]
    lock_holder,        \* 0 or a worker in Workers holding prep.lock
    attempt,            \* Monotonic prep attempt id (0..MaxAttempts)
    part_bytes,         \* Durable bytes in ubuntu.img.part (0..TotalChunks)
    part_corrupt,       \* Whether ubuntu.img.part contains corrupted bytes
    img_verified,       \* Durable verified ubuntu.img exists
    rootfs_ready,       \* Durable whole-disk ext4 rootfs.raw exists
    prep_tmp_gen,       \* Prep attempt owning prep.tmp/ (0 when absent)
    prep_helper,        \* Cross-process ravine-helper state
    prep_disk_clean,    \* prep.tmp/disk.raw cleanly shut down & ext4 checked
    base_keys_gen,      \* Durable base/id_ed25519 + ssh_host_ed25519_key.pub gen
    base_disk_gen,      \* Durable base/disk.raw gen (the atomic commit point)
    disk_from_verified, \* Provenance: published disk came from verified+converted+prepped chain
    mirror,             \* "primary" or "fallback"
    faults_left,        \* Remaining fault budget
    had_fault           \* TRUE once any fault action has fired

vars == <<
    worker, lock_holder, attempt, part_bytes, part_corrupt,
    img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
    prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
    mirror, faults_left, had_fault
>>

ActiveStates == {
    "check_ready", "downloading", "verifying", "converting",
    "prep_booting", "prep_stopping", "publishing_keys",
    "publishing_disk", "cleaning"
}

WorkerStates == {"idle", "waiting_lock", "done", "failed"} \cup ActiveStates
HelperStates == {"down", "booting", "guest_ready", "stopping", "stopped_ok"}

TypeOK ==
    /\ worker \in [Workers -> WorkerStates]
    /\ lock_holder \in Workers \cup {0}
    /\ attempt \in 0..MaxAttempts
    /\ part_bytes \in 0..TotalChunks
    /\ part_corrupt \in BOOLEAN
    /\ img_verified \in BOOLEAN
    /\ rootfs_ready \in BOOLEAN
    /\ prep_tmp_gen \in 0..MaxAttempts
    /\ prep_helper \in HelperStates
    /\ prep_disk_clean \in BOOLEAN
    /\ base_keys_gen \in 0..MaxAttempts
    /\ base_disk_gen \in 0..MaxAttempts
    /\ disk_from_verified \in BOOLEAN
    /\ mirror \in {"primary", "fallback"}
    /\ faults_left \in 0..MaxFaults
    /\ had_fault \in BOOLEAN

Init ==
    /\ worker = [w \in Workers |-> "idle"]
    /\ lock_holder = 0
    /\ attempt = 0
    /\ part_bytes = 0
    /\ part_corrupt = FALSE
    /\ img_verified = FALSE
    /\ rootfs_ready = FALSE
    /\ prep_tmp_gen = 0
    /\ prep_helper = "down"
    /\ prep_disk_clean = FALSE
    /\ base_keys_gen = 0
    /\ base_disk_gen = 0
    /\ disk_from_verified = FALSE
    /\ mirror = "primary"
    /\ faults_left = MaxFaults
    /\ had_fault = FALSE

\* --- Worker lifecycle & locking ----------------------------------------------

RequestBase(w) ==
    /\ worker[w] = "idle"
    /\ worker' = [worker EXCEPT ![w] = "waiting_lock"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

AcquireLock(w) ==
    /\ worker[w] = "waiting_lock"
    /\ lock_holder = 0
    /\ lock_holder' = w
    /\ worker' = [worker EXCEPT ![w] = "check_ready"]
    /\ UNCHANGED <<
        attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* If base/disk.raw is already published, clean up any stale artifacts left by a
\* post-publish crash and return immediately without touching keys or disk.
AlreadyReady(w) ==
    /\ lock_holder = w
    /\ worker[w] = "check_ready"
    /\ base_disk_gen # 0
    /\ worker' = [worker EXCEPT ![w] = "done"]
    /\ lock_holder' = 0
    /\ prep_tmp_gen' = 0
    /\ rootfs_ready' = FALSE
    /\ img_verified' = FALSE
    /\ part_bytes' = 0
    /\ part_corrupt' = FALSE
    /\ UNCHANGED <<
        attempt, prep_helper, prep_disk_clean, base_keys_gen,
        base_disk_gen, disk_from_verified, mirror, faults_left, had_fault
       >>

\* Resume from the furthest durable stage when base/disk.raw is not yet present.
\* Always removes any incomplete prep.tmp/ from an earlier crashed prep boot.
BeginAcquire(w) ==
    /\ lock_holder = w
    /\ worker[w] = "check_ready"
    /\ base_disk_gen = 0
    /\ prep_helper = "down"
    /\ prep_tmp_gen' = 0
    /\ prep_disk_clean' = FALSE
    /\ worker' = [worker EXCEPT ![w] =
           IF rootfs_ready THEN "prep_booting"
           ELSE IF img_verified THEN "converting"
           ELSE IF part_bytes = TotalChunks THEN "verifying"
           ELSE "downloading"
       ]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_helper,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* --- Stage 1: Resumable pinned-SHA256 download -------------------------------

DownloadChunk(w) ==
    /\ lock_holder = w
    /\ worker[w] = "downloading"
    /\ part_bytes < TotalChunks
    /\ part_bytes' = part_bytes + 1
    /\ worker' = [worker EXCEPT ![w] =
           IF part_bytes + 1 = TotalChunks THEN "verifying" ELSE "downloading"
       ]
    /\ UNCHANGED <<
        lock_holder, attempt, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

DownloadCorruptChunk(w) ==
    /\ faults_left > 0
    /\ lock_holder = w
    /\ worker[w] = "downloading"
    /\ part_bytes < TotalChunks
    /\ ~part_corrupt
    /\ part_bytes' = part_bytes + 1
    /\ part_corrupt' = TRUE
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ worker' = [worker EXCEPT ![w] =
           IF part_bytes + 1 = TotalChunks THEN "verifying" ELSE "downloading"
       ]
    /\ UNCHANGED <<
        lock_holder, attempt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror
       >>

\* Network drop / offline: keep committed part_bytes so a retry resumes; try
\* mirror fallback first, otherwise release lock and report offline failure.
DownloadOfflineFail(w) ==
    /\ faults_left > 0
    /\ lock_holder = w
    /\ worker[w] = "downloading"
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ IF mirror = "primary"
       THEN /\ mirror' = "fallback"
            /\ UNCHANGED <<worker, lock_holder>>
       ELSE /\ mirror' = "primary"
            /\ worker' = [worker EXCEPT ![w] = "failed"]
            /\ lock_holder' = 0
    /\ UNCHANGED <<
        attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified
       >>

VerifyOk(w) ==
    /\ lock_holder = w
    /\ worker[w] = "verifying"
    /\ part_bytes = TotalChunks
    /\ ~part_corrupt
    /\ img_verified' = TRUE
    /\ part_bytes' = 0
    /\ worker' = [worker EXCEPT ![w] = "converting"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_corrupt,
        rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* SHA-256 mismatch: discard corrupt .part completely, switch mirror or fail.
VerifyMismatch(w) ==
    /\ lock_holder = w
    /\ worker[w] = "verifying"
    /\ part_bytes = TotalChunks
    /\ part_corrupt
    /\ part_bytes' = 0
    /\ part_corrupt' = FALSE
    /\ IF mirror = "primary"
       THEN /\ mirror' = "fallback"
            /\ worker' = [worker EXCEPT ![w] = "downloading"]
            /\ UNCHANGED lock_holder
       ELSE /\ mirror' = "primary"
            /\ worker' = [worker EXCEPT ![w] = "failed"]
            /\ lock_holder' = 0
    /\ UNCHANGED <<
        attempt, img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        faults_left, had_fault
       >>

\* --- Stage 2: Pure-Zig qcow2 -> whole-disk ext4 + fstab + check --------------

ConvertDisk(w) ==
    /\ lock_holder = w
    /\ worker[w] = "converting"
    /\ img_verified
    /\ rootfs_ready' = TRUE
    /\ img_verified' = FALSE
    /\ worker' = [worker EXCEPT ![w] = "prep_booting"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        prep_tmp_gen, prep_helper, prep_disk_clean,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* --- Stage 3: Offline ravine-helper prep boot --------------------------------

StartPrepHelper(w) ==
    /\ lock_holder = w
    /\ worker[w] = "prep_booting"
    /\ rootfs_ready
    /\ prep_tmp_gen = 0
    /\ prep_helper = "down"
    /\ attempt < MaxAttempts
    /\ attempt' = attempt + 1
    /\ prep_tmp_gen' = attempt + 1
    /\ prep_helper' = "booting"
    /\ prep_disk_clean' = FALSE
    /\ UNCHANGED <<
        worker, lock_holder, part_bytes, part_corrupt,
        img_verified, rootfs_ready, base_keys_gen, base_disk_gen,
        disk_from_verified, mirror, faults_left, had_fault
       >>

GuestSetupReady ==
    /\ prep_helper = "booting"
    /\ prep_tmp_gen # 0
    /\ prep_helper' = "guest_ready"
    /\ UNCHANGED <<
        worker, lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_disk_clean,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

SendShutdown(w) ==
    /\ lock_holder = w
    /\ worker[w] = "prep_booting"
    /\ prep_tmp_gen # 0
    /\ prep_helper = "guest_ready"
    /\ prep_helper' = "stopping"
    /\ worker' = [worker EXCEPT ![w] = "prep_stopping"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_disk_clean,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

HelperCleanExit ==
    /\ prep_helper = "stopping"
    /\ prep_helper' = "stopped_ok"
    /\ prep_disk_clean' = TRUE
    /\ UNCHANGED <<
        worker, lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

HelperCrash ==
    /\ faults_left > 0
    /\ prep_helper \in {"booting", "guest_ready", "stopping"}
    /\ prep_helper' = "down"
    /\ prep_disk_clean' = FALSE
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<
        worker, lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror
       >>

PrepAbortAfterHelperCrash(w) ==
    /\ lock_holder = w
    /\ worker[w] \in {"prep_booting", "prep_stopping"}
    /\ prep_tmp_gen # 0
    /\ prep_helper = "down"
    /\ prep_tmp_gen' = 0
    /\ prep_disk_clean' = FALSE
    /\ lock_holder' = 0
    /\ worker' = [worker EXCEPT ![w] = "failed"]
    /\ UNCHANGED <<
        attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_helper,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* --- Stage 4: Atomic ordered publish (keys flushed BEFORE disk.raw rename) ---

PublishKeys(w) ==
    /\ lock_holder = w
    /\ worker[w] = "prep_stopping"
    /\ prep_helper = "stopped_ok"
    /\ prep_disk_clean
    /\ prep_tmp_gen # 0
    /\ base_disk_gen = 0
    /\ base_keys_gen' = prep_tmp_gen
    /\ prep_helper' = "down"
    /\ worker' = [worker EXCEPT ![w] = "publishing_disk"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_disk_clean,
        base_disk_gen, disk_from_verified, mirror, faults_left, had_fault
       >>

PublishDisk(w) ==
    /\ lock_holder = w
    /\ worker[w] = "publishing_disk"
    /\ prep_tmp_gen # 0
    /\ base_disk_gen = 0
    /\ base_disk_gen' = prep_tmp_gen
    /\ disk_from_verified' = TRUE
    /\ worker' = [worker EXCEPT ![w] = "cleaning"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, mirror, faults_left, had_fault
       >>

FinishCleanup(w) ==
    /\ lock_holder = w
    /\ worker[w] = "cleaning"
    /\ prep_tmp_gen' = 0
    /\ prep_disk_clean' = FALSE
    /\ rootfs_ready' = FALSE
    /\ lock_holder' = 0
    /\ worker' = [worker EXCEPT ![w] = "done"]
    /\ UNCHANGED <<
        attempt, part_bytes, part_corrupt, img_verified, prep_helper,
        base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

\* --- Engine crash & retry ----------------------------------------------------

EngineCrash ==
    /\ faults_left > 0
    /\ lock_holder # 0
    /\ faults_left' = faults_left - 1
    /\ had_fault' = TRUE
    /\ lock_holder' = 0
    /\ prep_helper' = "down"
    /\ prep_disk_clean' = FALSE
    /\ worker' = [w \in Workers |->
           IF worker[w] = "done" THEN "done"
           ELSE IF worker[w] = "idle" THEN "idle"
           ELSE "failed"
       ]
    /\ UNCHANGED <<
        attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen,
        base_keys_gen, base_disk_gen, disk_from_verified, mirror
       >>

RetryFailed(w) ==
    /\ worker[w] = "failed"
    /\ worker' = [worker EXCEPT ![w] = "waiting_lock"]
    /\ UNCHANGED <<
        lock_holder, attempt, part_bytes, part_corrupt,
        img_verified, rootfs_ready, prep_tmp_gen, prep_helper,
        prep_disk_clean, base_keys_gen, base_disk_gen, disk_from_verified,
        mirror, faults_left, had_fault
       >>

AllDone ==
    /\ base_disk_gen # 0
    /\ lock_holder = 0
    /\ \A w \in Workers : worker[w] = "done"
    /\ UNCHANGED vars

\* Named action wrappers so TLC -coverage reports every action under its own name.
RequestBaseAny == \E w \in Workers : RequestBase(w)
AcquireLockAny == \E w \in Workers : AcquireLock(w)
AlreadyReadyAny == \E w \in Workers : AlreadyReady(w)
BeginAcquireAny == \E w \in Workers : BeginAcquire(w)
DownloadChunkAny == \E w \in Workers : DownloadChunk(w)
DownloadCorruptChunkAny == \E w \in Workers : DownloadCorruptChunk(w)
DownloadOfflineFailAny == \E w \in Workers : DownloadOfflineFail(w)
VerifyOkAny == \E w \in Workers : VerifyOk(w)
VerifyMismatchAny == \E w \in Workers : VerifyMismatch(w)
ConvertDiskAny == \E w \in Workers : ConvertDisk(w)
StartPrepHelperAny == \E w \in Workers : StartPrepHelper(w)
SendShutdownAny == \E w \in Workers : SendShutdown(w)
PrepAbortAfterHelperCrashAny == \E w \in Workers : PrepAbortAfterHelperCrash(w)
PublishKeysAny == \E w \in Workers : PublishKeys(w)
PublishDiskAny == \E w \in Workers : PublishDisk(w)
FinishCleanupAny == \E w \in Workers : FinishCleanup(w)
RetryFailedAny == \E w \in Workers : RetryFailed(w)

Next ==
    \/ RequestBaseAny
    \/ AcquireLockAny
    \/ AlreadyReadyAny
    \/ BeginAcquireAny
    \/ DownloadChunkAny
    \/ DownloadCorruptChunkAny
    \/ DownloadOfflineFailAny
    \/ VerifyOkAny
    \/ VerifyMismatchAny
    \/ ConvertDiskAny
    \/ StartPrepHelperAny
    \/ GuestSetupReady
    \/ SendShutdownAny
    \/ HelperCleanExit
    \/ HelperCrash
    \/ PrepAbortAfterHelperCrashAny
    \/ PublishKeysAny
    \/ PublishDiskAny
    \/ FinishCleanupAny
    \/ EngineCrash
    \/ RetryFailedAny
    \/ AllDone

\* Weak fairness on non-fault progress actions (faults are never forced).
Fairness ==
    /\ \A w \in Workers :
        /\ WF_vars(RequestBase(w))
        /\ WF_vars(AcquireLock(w))
        /\ WF_vars(AlreadyReady(w))
        /\ WF_vars(BeginAcquire(w))
        /\ WF_vars(DownloadChunk(w))
        /\ WF_vars(VerifyOk(w))
        /\ WF_vars(VerifyMismatch(w))
        /\ WF_vars(ConvertDisk(w))
        /\ WF_vars(StartPrepHelper(w))
        /\ WF_vars(SendShutdown(w))
        /\ WF_vars(PrepAbortAfterHelperCrash(w))
        /\ WF_vars(PublishKeys(w))
        /\ WF_vars(PublishDisk(w))
        /\ WF_vars(FinishCleanup(w))
        /\ WF_vars(RetryFailed(w))
    /\ WF_vars(GuestSetupReady)
    /\ WF_vars(HelperCleanExit)

Spec == Init /\ [][Next]_vars /\ Fairness

\* --- Safety invariants -------------------------------------------------------

\* At most one worker is in an active stage, and it is the lock holder.
MutualExclusion ==
    \A w \in Workers : (worker[w] \in ActiveStates) <=> (lock_holder = w)

\* No computer ever sees an unverified, unconverted, or unprepped base disk.
NoUnverifiedDisk ==
    (base_disk_gen # 0) => disk_from_verified

\* Whenever base/disk.raw exists, base/id_ed25519 + ssh_host_ed25519_key.pub
\* match the exact same prep attempt (even across mid-publish crashes).
DiskMatchesKeys ==
    (base_disk_gen # 0) => (base_keys_gen = base_disk_gen)

\* A corrupted download is never accepted as verified.
NoCorruptImageAccepted ==
    img_verified => ~part_corrupt

\* Once a worker reports done, the verified disk and matching keys are durable.
DoneImpliesDurableDisk ==
    \A w \in Workers : (worker[w] = "done") => (base_disk_gen # 0 /\ base_keys_gen = base_disk_gen)

\* --- Action & temporal properties --------------------------------------------

\* Once base/disk.raw is published, neither base/disk.raw nor its keys ever change.
PublishedDiskImmutable ==
    [][(base_disk_gen # 0) => (base_disk_gen' = base_disk_gen /\ base_keys_gen' = base_keys_gen)]_vars

\* With bounded faults and retries, every worker eventually finishes with a
\* durable verified base disk.
EventuallyReady ==
    <>(\A w \in Workers : worker[w] = "done" /\ base_disk_gen # 0)

\* No-fault progress witness: whenever no fault happens, acquisition succeeds
\* cleanly without ever needing retries or recovery.
NoFaultProgress ==
    [](~had_fault) => <>(base_disk_gen # 0 /\ \A w \in Workers : worker[w] = "done")

=============================================================================
