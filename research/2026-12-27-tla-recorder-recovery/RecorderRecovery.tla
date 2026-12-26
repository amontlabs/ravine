------------------------- MODULE RecorderRecovery -------------------------
(*
 * Formal TLA+ model of Ravine's Core Recorder, Multi-Delta Checkpoint, Restore,
 * Fork, and Secret-Redaction Crash-Recovery Protocol.
 *
 * Extracted faithfully from main@b664b26e1:
 *   - engine/src/recorder/recorder.zig  (Scope.appendFramed, beginSegment,
 *                                        commitGroup, goBack, recover, mend,
 *                                        setAside, verifyFiles)
 *   - engine/src/recorder/segment.zig   (128-byte SHA-256 header, CRC-32C frames)
 *   - engine/src/loop/recording.zig     (Recording.holdsValue, catchUp, recordInput)
 *   - engine/src/loop/runtime.zig       (Runtime.open, loadVault, callStaged,
 *                                        applyInput, record_behind, catchUpRecord)
 *   - engine/src/loop/inputs.zig        (refused, keepRepeatedValue, followAndRecord)
 *   - engine/src/helper/storage/delta.zig   (Store.submit, copyAhead, flushBatch,
 *                                            failBatch, moment, flushDisk)
 *   - engine/src/helper/storage/chain.zig   (Chain.sourceOf, oldest-wins apply)
 *   - engine/src/helper/storage/restore.zig (prepare, mark, commit, recover)
 *   - engine/src/helper/storage/fork.zig    (Job.advance: clone/apply/scrub/sync/rename,
 *                                            cleanup)
 *   - engine/src/helper/runner/managed.zig  (holdsCheckpoint, makeFork, forkInto)
 *)

EXTENDS Naturals, FiniteSets

CONSTANTS
    Blocks,         \* Disk block set {1, 2} (block 1 = data, block 2 = token/adjacent)
    MaxSeq,         \* Max committed/appended lines per scope (e.g. 3)
    MaxRecOps,      \* Max recorder append operations (e.g. 3)
    MaxWrites,      \* Max guest disk writes (e.g. 2)
    MaxCrashes,     \* Max crash/fault budget (e.g. 2)
    FaultMode       \* "none" (clean) | "no_fence" | "scrub_before_apply"
                    \* | "repeat_secret_no_rec_check" | "fork_ignores_disk_unsure"
                    \* | "no_mended_head_check" | "leave_torn_seg2"
                    \* | "break_no_fault_progress"

ASSUME Blocks = {1, 2}
ASSUME MaxSeq \in Nat /\ MaxSeq >= 3
ASSUME MaxRecOps \in Nat /\ MaxRecOps >= 2
ASSUME MaxWrites \in Nat /\ MaxWrites >= 1
ASSUME MaxCrashes \in Nat /\ MaxCrashes >= 1
ASSUME FaultMode \in {
    "none",
    "no_fence",
    "scrub_before_apply",
    "repeat_secret_no_rec_check",
    "fork_ignores_disk_unsure",
    "no_mended_head_check",
    "leave_torn_seg2",
    "break_no_fault_progress"
}

BlockVals    == {"tok", "v0", "v1", "v2"}
OptBlockVals == {"none", "tok", "v0", "v1", "v2"}

VARIABLES
    \* --- Subsystem 1: Append-only hash-chained recorder & Scope.recover ---
    rec_phase,          \* "ready" | "committing_lines" | "committing_head" | "recovering" | "mending_wrote_seg"
    seg1_len,           \* Valid lines in segment 1 (0..MaxSeq+1)
    seg2_state,         \* "none" | "torn_hdr" | "empty_hdr" | "has_line" | "set_aside"
    seg_lines_mem,      \* Total lines written in memory / page cache (0..MaxSeq+1)
    seg_lines_dur,      \* Total lines durably fsynced in intact prefix (0..MaxSeq+1)
    seg_torn_tail,      \* TRUE iff active segment has uncommitted torn tail bytes
    head_seq,           \* Sequence number named by on-disk `head` file (0..MaxSeq+1)
    head_seg,           \* Segment number named by on-disk `head` file (0..2)
    head_hash_matches,  \* TRUE iff on-disk `head`'s hash matches line `head_seq` in chain
    head_mended,        \* TRUE iff a `gap` line naming the lost `head` hash is already on disk
    mend_count,         \* Number of `gap` mend lines written for the current lost head (0..2)
    chain_valid,        \* SHA-256 chain continuity across headers and lines
    record_behind,      \* runtime.zig:734: TRUE when OOM deferred record write to catchUpRecord
    rec_has_plain,      \* TRUE iff an unredacted secret value sits in an on-disk .ravinerec file
    rec_plain_in_ring,  \* TRUE iff that plaintext event is still inside bounded `state.ring`
    rec_ops,            \* Recorder append budget counter

    \* --- Subsystem 2: Multi-delta checkpoints (cp1 -> cp2), copy-ahead, restore & fork ---
    disk,               \* Live disk.raw contents: [Blocks -> BlockVals]
    disk_unsure,        \* delta.Store.disk_unsure after failed flushDisk
    cp1_state,          \* "none" | "moment" | "taken" | "unsure"
    cp1_snap,           \* Immutable oracle snapshot of disk at cp1's moment
    delta1_blk,         \* Pre-image copied into ckpt-1: [Blocks -> OptBlockVals]
    delta1_flushed,     \* Whether ckpt-1's copy of block b passed F_FULLFSYNC
    delta1_ahead,       \* TRUE if block 2 was speculatively copied ahead into open delta
    cp2_state,          \* "none" | "moment" | "taken" (second checkpoint over cp1!)
    cp2_snap,           \* Immutable oracle snapshot of disk at cp2's moment
    delta2_blk,         \* Pre-image copied into ckpt-2: [Blocks -> OptBlockVals]
    delta2_flushed,     \* Whether ckpt-2's copy of block b passed F_FULLFSYNC
    write_req,          \* Guest write hook state: "idle" | "waiting" | "released"
    write_blk,          \* Target block of in-flight guest write (1 or 2)
    writes,             \* Guest write budget counter
    restore_phase,      \* "idle" | "prepared" | "committed" | "swapped_base" | "swapped_disk"
    restore_tmp,        \* Prepared restore.tmp image: [Blocks -> OptBlockVals]
    save_snap,          \* Pre-restore safety snapshot (base-SAVE.raw): [Blocks -> OptBlockVals]
    base_saved,         \* TRUE once base-SAVE.raw exists on disk
    restored_once,      \* Bounds restore to at most once per behavior
    fork_step,          \* "idle" | "cloned" | "applied" | "scrubbed" | "synced" | "made"
    fork_disk,          \* Fork's disk image (fork.tmp -> fork.raw): [Blocks -> OptBlockVals]
    fork_src_valid,     \* TRUE iff fork started from a genuinely taken (non-unsure) checkpoint

    \* --- Subsystem 3: Secret vault, Keychain & VaultGate ---
    vault_state,        \* "absent" | "live" | "missing" | "tombstone"
    kc_has,             \* TRUE iff Keychain currently holds the secret item
    secret_in_state,    \* TRUE iff core.State currently lists the secret

    \* --- Fault budget & fault-free witness ---
    crashes,            \* Total crash/fault events taken (0..MaxCrashes)
    had_fault           \* TRUE iff any crash, flush failure, OOM, or Keychain loss occurred

rec_vars    == <<rec_phase, seg1_len, seg2_state, seg_lines_mem, seg_lines_dur,
                 seg_torn_tail, head_seq, head_seg, head_hash_matches, head_mended,
                 mend_count, chain_valid, record_behind, rec_has_plain, rec_plain_in_ring,
                 rec_ops>>
stor_vars   == <<disk, disk_unsure, cp1_state, cp1_snap, delta1_blk, delta1_flushed,
                 delta1_ahead, cp2_state, cp2_snap, delta2_blk, delta2_flushed,
                 write_req, write_blk, writes, restore_phase, restore_tmp,
                 save_snap, base_saved, restored_once, fork_step, fork_disk, fork_src_valid>>
sec_vars    == <<vault_state, kc_has, secret_in_state>>
fault_vars  == <<crashes, had_fault>>

vars == <<rec_phase, seg1_len, seg2_state, seg_lines_mem, seg_lines_dur,
          seg_torn_tail, head_seq, head_seg, head_hash_matches, head_mended,
          mend_count, chain_valid, record_behind, rec_has_plain, rec_plain_in_ring,
          rec_ops, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk, delta1_flushed,
          delta1_ahead, cp2_state, cp2_snap, delta2_blk, delta2_flushed,
          write_req, write_blk, writes, restore_phase, restore_tmp,
          save_snap, base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
          vault_state, kc_has, secret_in_state, crashes, had_fault>>

(* ========================================================================= *)
(* HELPER OPERATORS                                                          *)
(* ========================================================================= *)

\* Active segment holding the last line (0 if empty, 2 if seg2 has lines, else 1).
LastLineSeg(s_dur, s2) ==
    IF s_dur = 0 THEN 0
    ELSE IF s2 = "has_line" THEN 2
    ELSE 1

\* Segment disk backing cp1/cp2's segment (`base-SAVE.raw` after restore swap, else live `disk.raw`).
SegmentDisk ==
    IF base_saved THEN save_snap ELSE disk

\* Multi-delta oldest-wins reconstruction (`chain.zig:apply` over [ckpt-1, ckpt-2] + SegmentDisk).
ReconstructCp1 ==
    [b \in Blocks |->
        IF delta1_flushed[b] /\ delta1_blk[b] # "none" THEN delta1_blk[b]
        ELSE IF delta2_flushed[b] /\ delta2_blk[b] # "none" THEN delta2_blk[b]
        ELSE SegmentDisk[b]]

ReconstructCp2 ==
    [b \in Blocks |->
        IF delta2_flushed[b] /\ delta2_blk[b] # "none" THEN delta2_blk[b]
        ELSE SegmentDisk[b]]

\* Next block value written by the guest (allows distinct values across cp1 -> cp2 -> live).
NextBlockVal(v) ==
    IF v = "v0" THEN "v1"
    ELSE IF v = "tok" THEN "v1"
    ELSE "v2"

\* Scrubbing helper: replaces any login token ("tok") with scrubbed placeholder ("v0").
ScrubVal(v) == IF v = "tok" THEN "v0" ELSE v

\* Whether delta1 has any unflushed copies pending.
Delta1AllFlushed == \A b \in Blocks : delta1_blk[b] # "none" => delta1_flushed[b]

(* ========================================================================= *)
(* INITIAL STATE                                                             *)
(* ========================================================================= *)

Init ==
    /\ rec_phase = "ready"
    /\ seg1_len = 0
    /\ seg2_state = "none"
    /\ seg_lines_mem = 0
    /\ seg_lines_dur = 0
    /\ seg_torn_tail = FALSE
    /\ head_seq = 0
    /\ head_seg = 0
    /\ head_hash_matches = TRUE
    /\ head_mended = FALSE
    /\ mend_count = 0
    /\ chain_valid = TRUE
    /\ record_behind = FALSE
    /\ rec_has_plain = FALSE
    /\ rec_plain_in_ring = FALSE
    /\ rec_ops = 0
    /\ disk = [b \in Blocks |-> IF b = 1 THEN "v0" ELSE "tok"]
    /\ disk_unsure = FALSE
    /\ cp1_state = "none"
    /\ cp1_snap = [b \in Blocks |-> "none"]
    /\ delta1_blk = [b \in Blocks |-> "none"]
    /\ delta1_flushed = [b \in Blocks |-> FALSE]
    /\ delta1_ahead = FALSE
    /\ cp2_state = "none"
    /\ cp2_snap = [b \in Blocks |-> "none"]
    /\ delta2_blk = [b \in Blocks |-> "none"]
    /\ delta2_flushed = [b \in Blocks |-> FALSE]
    /\ write_req = "idle"
    /\ write_blk = 1
    /\ writes = 0
    /\ restore_phase = "idle"
    /\ restore_tmp = [b \in Blocks |-> "none"]
    /\ save_snap = [b \in Blocks |-> "none"]
    /\ base_saved = FALSE
    /\ restored_once = FALSE
    /\ fork_step = "idle"
    /\ fork_disk = [b \in Blocks |-> "none"]
    /\ fork_src_valid = TRUE
    /\ vault_state = "absent"
    /\ kc_has = FALSE
    /\ secret_in_state = FALSE
    /\ crashes = 0
    /\ had_fault = FALSE

(* ========================================================================= *)
(* SUBSYSTEM 1: RECORDER APPEND, ROTATION, COMMIT, CATCH-UP & SCOPE.RECOVER  *)
(* ========================================================================= *)

\* Append a normal (or redacted) line to the active segment (`Scope.appendFramed`).
RecAppendClean ==
    /\ rec_phase = "ready"
    /\ ~record_behind
    /\ rec_ops < MaxRecOps
    /\ seg_lines_mem < MaxSeq
    /\ ~seg_torn_tail
    /\ ~(seg1_len = 2 /\ seg2_state = "none")
    /\ seg_lines_mem' = seg_lines_mem + 1
    /\ IF seg2_state \in {"empty_hdr", "has_line"}
       THEN /\ seg2_state' = "has_line"
            /\ UNCHANGED seg1_len
       ELSE /\ seg1_len' = seg1_len + 1
            /\ UNCHANGED seg2_state
    /\ rec_phase' = "committing_lines"
    /\ rec_ops' = rec_ops + 1
    /\ UNCHANGED <<seg_lines_dur, seg_torn_tail, head_seq, head_seg, head_hash_matches,
                   head_mended, mend_count, chain_valid, record_behind,
                   rec_has_plain, rec_plain_in_ring, stor_vars, sec_vars, fault_vars>>

\* OOM during `inputs.followAndRecord` (`runtime.zig:734`): input slot is durable in store,
\* so `record_behind` is set and `catchUpRecord` drains the ring before the next input!
RecAppendOomDefer ==
    /\ rec_phase = "ready"
    /\ ~record_behind
    /\ rec_ops < MaxRecOps
    /\ seg_lines_mem < MaxSeq
    /\ ~seg_torn_tail
    /\ ~(seg1_len = 2 /\ seg2_state = "none")
    /\ crashes < MaxCrashes
    /\ record_behind' = TRUE
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_phase, seg1_len, seg2_state, seg_lines_mem, seg_lines_dur,
                   seg_torn_tail, head_seq, head_seg, head_hash_matches, head_mended,
                   mend_count, chain_valid, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars>>

\* `Runtime.catchUpRecord` -> `Recording.catchUp`: writes deferred ring event and commits.
RecCatchUp ==
    /\ rec_phase = "ready"
    /\ record_behind
    /\ seg_lines_mem < MaxSeq
    /\ ~(seg1_len = 2 /\ seg2_state = "none")
    /\ seg_lines_mem' = seg_lines_mem + 1
    /\ IF seg2_state \in {"empty_hdr", "has_line"}
       THEN /\ seg2_state' = "has_line"
            /\ UNCHANGED seg1_len
       ELSE /\ seg1_len' = seg1_len + 1
            /\ UNCHANGED seg2_state
    /\ record_behind' = FALSE
    /\ rec_phase' = "committing_lines"
    /\ rec_ops' = IF rec_ops < MaxRecOps THEN rec_ops + 1 ELSE rec_ops
    /\ UNCHANGED <<seg_lines_dur, seg_torn_tail, head_seq, head_seg, head_hash_matches,
                   head_mended, mend_count, chain_valid, rec_has_plain, rec_plain_in_ring,
                   stor_vars, sec_vars, fault_vars>>

\* User call (e.g. `checkpoints.create` label) carrying the secret value while Keychain lost it
\* (`vault_state = "missing"`): `inputs.refused` cannot see the missing value, so it enters
\* both `state.ring` and the on-disk `.ravinerec` segment in plaintext!
RecAppendPlainSecretWhileMissing ==
    /\ rec_phase = "ready"
    /\ ~record_behind
    /\ vault_state = "missing"
    /\ ~rec_has_plain
    /\ rec_ops < MaxRecOps
    /\ seg_lines_mem < MaxSeq
    /\ ~seg_torn_tail
    /\ ~(seg1_len = 2 /\ seg2_state = "none")
    /\ seg_lines_mem' = seg_lines_mem + 1
    /\ IF seg2_state \in {"empty_hdr", "has_line"}
       THEN /\ seg2_state' = "has_line"
            /\ UNCHANGED seg1_len
       ELSE /\ seg1_len' = seg1_len + 1
            /\ UNCHANGED seg2_state
    /\ rec_has_plain' = TRUE
    /\ rec_plain_in_ring' = TRUE
    /\ rec_phase' = "committing_lines"
    /\ rec_ops' = rec_ops + 1
    /\ UNCHANGED <<seg_lines_dur, seg_torn_tail, head_seq, head_seg, head_hash_matches,
                   head_mended, mend_count, chain_valid, record_behind,
                   stor_vars, sec_vars, fault_vars>>

\* Rotate to segment 2 once segment 1 is full and settled (`Scope.beginSegment`).
RecRotateSegment ==
    /\ rec_phase = "ready"
    /\ seg1_len = 2
    /\ seg2_state = "none"
    /\ seg_lines_dur = seg_lines_mem
    /\ ~seg_torn_tail
    /\ seg2_state' = "empty_hdr"
    /\ UNCHANGED <<rec_phase, seg1_len, seg_lines_mem, seg_lines_dur, seg_torn_tail,
                   head_seq, head_seg, head_hash_matches, head_mended, mend_count,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* Flush segment lines to drive (`Scope.commitGroup`: `flushTogether` -> `linesDurable`).
RecFlushLines ==
    /\ rec_phase = "committing_lines"
    /\ seg_lines_dur' = seg_lines_mem
    /\ rec_phase' = "committing_head"
    /\ UNCHANGED <<seg1_len, seg2_state, seg_lines_mem, seg_torn_tail,
                   head_seq, head_seg, head_hash_matches, head_mended, mend_count,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* Stage, place, and flushDir the `head` file (`Scope.commitGroup`).
RecCommitHead ==
    /\ rec_phase = "committing_head"
    /\ head_seq' = seg_lines_dur
    /\ head_seg' = LastLineSeg(seg_lines_dur, seg2_state)
    /\ head_hash_matches' = TRUE
    /\ head_mended' = FALSE
    /\ mend_count' = 0
    /\ rec_phase' = "ready"
    /\ UNCHANGED <<seg1_len, seg2_state, seg_lines_mem, seg_lines_dur, seg_torn_tail,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* Flush failed: `Scope.flushFailed` -> `Scope.goBack()` rolls back unflushed lines & cuts tail.
RecFlushFailGoBack ==
    /\ rec_phase = "committing_lines"
    /\ crashes < MaxCrashes
    /\ seg_lines_mem' = seg_lines_dur
    /\ IF seg2_state = "has_line" /\ seg_lines_dur = seg1_len
       THEN /\ seg2_state' = "empty_hdr"
            /\ UNCHANGED seg1_len
       ELSE /\ seg1_len' = IF seg_lines_dur < seg1_len THEN seg_lines_dur ELSE seg1_len
            /\ UNCHANGED seg2_state
    /\ seg_torn_tail' = FALSE
    /\ rec_phase' = "ready"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<seg_lines_dur, head_seq, head_seg, head_hash_matches, head_mended,
                   mend_count, chain_valid, record_behind, rec_has_plain, rec_plain_in_ring,
                   rec_ops, stor_vars, sec_vars>>

\* Crash mid-write, mid-rotation, or between `flushTogether` and `place(head)`.
RecCrashMidWrite ==
    /\ crashes < MaxCrashes
    /\ \/ rec_phase \in {"committing_lines", "committing_head"}
       \/ (rec_phase = "ready" /\ seg2_state = "empty_hdr")
    /\ IF rec_phase = "committing_lines"
       THEN /\ seg_lines_mem' = seg_lines_dur
            /\ IF seg2_state = "has_line" /\ seg_lines_dur = seg1_len
               THEN /\ seg2_state' = "empty_hdr"
                    /\ UNCHANGED seg1_len
               ELSE /\ seg1_len' = IF seg_lines_dur < seg1_len THEN seg_lines_dur ELSE seg1_len
                    /\ UNCHANGED seg2_state
            /\ seg_torn_tail' = TRUE
       ELSE IF rec_phase = "committing_head"
       THEN UNCHANGED <<seg1_len, seg2_state, seg_lines_mem, seg_torn_tail>>
       ELSE /\ seg2_state' = "torn_hdr"
            /\ UNCHANGED <<seg1_len, seg_lines_mem, seg_torn_tail>>
    /\ rec_phase' = "recovering"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<seg_lines_dur, head_seq, head_seg, head_hash_matches, head_mended,
                   mend_count, chain_valid, record_behind, rec_has_plain, rec_plain_in_ring,
                   rec_ops, stor_vars, sec_vars>>

\* Disk/cache loss drops the committed line named by `head` (`seg_lines_dur < head_seq`):
\* triggers `Scope.recover` -> `Scope.mend` on restart.
RecCrashLostCommitted ==
    /\ rec_phase = "ready"
    /\ head_seq > 0
    /\ head_hash_matches
    /\ crashes < MaxCrashes
    /\ seg_lines_dur' = head_seq - 1
    /\ seg_lines_mem' = head_seq - 1
    /\ IF seg2_state = "has_line"
       THEN /\ seg2_state' = "torn_hdr"
            /\ UNCHANGED seg1_len
       ELSE /\ seg1_len' = head_seq - 1
            /\ UNCHANGED seg2_state
    /\ seg_torn_tail' = TRUE
    /\ head_hash_matches' = FALSE
    /\ rec_phase' = "recovering"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<head_seq, head_seg, head_mended, mend_count, chain_valid,
                   record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars>>

\* `Scope.recover` when `head` IS found in the chain (`found = TRUE`):
\* unlinks torn empty seg2 (omitted in Mutant 6!), truncates torn tail, commits lines past `head`.
RecRecoverClean ==
    /\ rec_phase = "recovering"
    /\ head_hash_matches
    /\ seg_lines_dur >= head_seq
    /\ seg_torn_tail' = FALSE
    /\ seg2_state' = IF seg2_state = "torn_hdr" /\ FaultMode # "leave_torn_seg2"
                     THEN "none"
                     ELSE seg2_state
    /\ seg_lines_mem' = seg_lines_dur
    /\ head_seq' = seg_lines_dur
    /\ head_seg' = LastLineSeg(seg_lines_dur, IF seg2_state = "torn_hdr" /\ FaultMode # "leave_torn_seg2" THEN "none" ELSE seg2_state)
    /\ rec_phase' = "ready"
    /\ UNCHANGED <<seg1_len, seg_lines_dur, head_hash_matches, head_mended, mend_count,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* `Scope.recover` -> `Scope.mend` Step 1:
\* Atomically appends one `gap` line naming the lost `head` hash, sets aside trailing segments,
\* and pauses before `self.commit()`. Mutant 5 omits the `r.mended_head` guard!
RecRecoverMendStep1 ==
    /\ rec_phase = "recovering"
    /\ ~head_hash_matches
    /\ (~head_mended \/ FaultMode = "no_mended_head_check")
    /\ mend_count < 2
    /\ seg_lines_dur < MaxSeq + 1
    /\ seg_lines_dur' = seg_lines_dur + 1
    /\ seg_lines_mem' = seg_lines_dur + 1
    /\ seg1_len' = seg1_len + 1
    /\ seg2_state' = IF seg2_state \in {"torn_hdr", "empty_hdr", "has_line"}
                     THEN "set_aside"
                     ELSE seg2_state
    /\ seg_torn_tail' = FALSE
    /\ head_mended' = TRUE
    /\ mend_count' = mend_count + 1
    /\ rec_phase' = "mending_wrote_seg"
    /\ UNCHANGED <<head_seq, head_seg, head_hash_matches, chain_valid,
                   record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* Nested crash RIGHT BETWEEN `Scope.mend`'s atomic segment write and `Scope.recover`'s `commit()`!
RecCrashMidMend ==
    /\ rec_phase = "mending_wrote_seg"
    /\ crashes < MaxCrashes
    /\ rec_phase' = "recovering"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<seg1_len, seg2_state, seg_lines_mem, seg_lines_dur, seg_torn_tail,
                   head_seq, head_seg, head_hash_matches, head_mended, mend_count,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars>>

\* `Scope.recover` final commit after `Scope.mend` (or idempotent resume via `r.mended_head`).
RecRecoverMendFinish ==
    /\ \/ rec_phase = "mending_wrote_seg"
       \/ (rec_phase = "recovering" /\ ~head_hash_matches /\ head_mended /\ FaultMode # "no_mended_head_check")
    /\ head_seq' = seg_lines_dur
    /\ head_seg' = LastLineSeg(seg_lines_dur, seg2_state)
    /\ head_hash_matches' = TRUE
    /\ head_mended' = FALSE
    /\ mend_count' = 0
    /\ rec_phase' = "ready"
    /\ UNCHANGED <<seg1_len, seg2_state, seg_lines_mem, seg_lines_dur, seg_torn_tail,
                   chain_valid, record_behind, rec_has_plain, rec_plain_in_ring, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

(* ========================================================================= *)
(* SUBSYSTEM 2: MULTI-DELTA CHECKPOINTS, COPY-AHEAD, RESTORE & FORK          *)
(* ========================================================================= *)

\* `delta.Store.moment(1)`: opens delta 1 and captures exact snapshot oracle at cp1's moment.
Checkpoint1Moment ==
    /\ cp1_state = "none"
    /\ restore_phase = "idle"
    /\ ~disk_unsure
    /\ write_req = "idle"
    /\ (FaultMode = "break_no_fault_progress" => had_fault)
    /\ cp1_snap' = disk
    /\ cp1_state' = "moment"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, delta1_blk, delta1_flushed, delta1_ahead,
                   cp2_state, cp2_snap, delta2_blk, delta2_flushed,
                   write_req, write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* `delta.Store.flushDisk()` succeeds -> cp1 is taken!
Checkpoint1FlushDisk ==
    /\ cp1_state = "moment"
    /\ restore_phase = "idle"
    /\ cp1_state' = "taken"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_snap, delta1_blk, delta1_flushed,
                   delta1_ahead, cp2_state, cp2_snap, delta2_blk, delta2_flushed,
                   write_req, write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* `delta.Store.flushDisk()` fails (`delta.zig:797-804`): sets `disk_unsure = TRUE` and leaves
\* `ckpt-1.idx` on disk (untaken!).
Checkpoint1FlushDiskFail ==
    /\ cp1_state = "moment"
    /\ restore_phase = "idle"
    /\ crashes < MaxCrashes
    /\ cp1_state' = "unsure"
    /\ disk_unsure' = TRUE
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_vars, disk, cp1_snap, delta1_blk, delta1_flushed, delta1_ahead,
                   cp2_state, cp2_snap, delta2_blk, delta2_flushed,
                   write_req, write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars>>

\* `delta.Store.moment(2)`: closes delta 1 and opens delta 2, building a multi-delta chain
\* (`ckpt-1 -> ckpt-2 -> disk.raw`)! Requires `disk_mutex` (no fork/restore in progress).
Checkpoint2Moment ==
    /\ cp1_state = "taken"
    /\ cp2_state = "none"
    /\ restore_phase = "idle"
    /\ fork_step \in {"idle", "made"}
    /\ ~disk_unsure
    /\ ~base_saved
    /\ write_req = "idle"
    /\ Delta1AllFlushed
    /\ cp2_snap' = disk
    /\ cp2_state' = "moment"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, delta2_blk, delta2_flushed,
                   write_req, write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* `delta.Store.flushDisk()` succeeds -> cp2 is taken!
Checkpoint2FlushDisk ==
    /\ cp2_state = "moment"
    /\ restore_phase = "idle"
    /\ cp2_state' = "taken"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_snap, delta2_blk, delta2_flushed,
                   write_req, write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* `delta.Store.submit` + `copyRange` + bounded 1:1 `copyAhead`:
\* Copies pre-image into the currently open delta (delta 1 before cp2, delta 2 once cp2 opens).
\* Copying block 1 speculatively copies adjacent block 2 into the same unflushed batch!
GuestSubmitWrite(b) ==
    /\ write_req = "idle"
    /\ writes < MaxWrites
    /\ restore_phase = "idle"
    /\ ~disk_unsure
    /\ cp1_state \in {"moment", "taken"}
    /\ ~base_saved
    /\ disk[b] # "v2"
    /\ write_blk' = b
    /\ IF cp2_state = "none"
       THEN LET need_copy == (delta1_blk[b] = "none")
                do_ahead  == (b = 1 /\ need_copy /\ delta1_blk[2] = "none")
                new_blk   == [k \in Blocks |->
                                IF k = b /\ need_copy THEN disk[b]
                                ELSE IF k = 2 /\ do_ahead THEN disk[2]
                                ELSE delta1_blk[k]]
            IN /\ delta1_blk' = new_blk
               /\ delta1_ahead' = (delta1_ahead \/ do_ahead)
               /\ write_req' = IF FaultMode = "no_fence"
                               THEN "released"
                               ELSE IF delta1_flushed[b] THEN "released" ELSE "waiting"
               /\ UNCHANGED <<delta2_blk, delta2_flushed>>
       ELSE LET need_copy == (delta2_blk[b] = "none")
                do_ahead  == (b = 1 /\ need_copy /\ delta2_blk[2] = "none")
                new_blk   == [k \in Blocks |->
                                IF k = b /\ need_copy THEN disk[b]
                                ELSE IF k = 2 /\ do_ahead THEN disk[2]
                                ELSE delta2_blk[k]]
            IN /\ delta2_blk' = new_blk
               /\ delta1_ahead' = (delta1_ahead \/ do_ahead)
               /\ write_req' = IF FaultMode = "no_fence"
                               THEN "released"
                               ELSE IF delta2_flushed[b] THEN "released" ELSE "waiting"
               /\ UNCHANGED <<delta1_blk, delta1_flushed>>
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_flushed,
                   cp2_state, cp2_snap, delta2_flushed,
                   writes, restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   fork_step, fork_disk, fork_src_valid, sec_vars, fault_vars>>

GuestSubmitWriteAny == \E b \in Blocks : GuestSubmitWrite(b)

\* `delta.Store.flushBatch()`: `F_FULLFSYNC` of the open delta's data + index, releasing write.
DeltaFlushBatch ==
    /\ write_req = "waiting"
    /\ IF cp2_state = "none"
       THEN /\ delta1_flushed' = [b \in Blocks |-> delta1_blk[b] # "none"]
            /\ UNCHANGED delta2_flushed
       ELSE /\ delta2_flushed' = [b \in Blocks |-> delta2_blk[b] # "none"]
            /\ UNCHANGED delta1_flushed
    /\ write_req' = "released"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   write_blk, writes, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* `delta.Store.failBatch()`: unsets unflushed copies (including speculative `copyAhead`!)
\* and aborts the waiting write.
DeltaFailBatch ==
    /\ write_req = "waiting"
    /\ crashes < MaxCrashes
    /\ IF cp2_state = "none"
       THEN /\ delta1_blk' = [b \in Blocks |-> IF delta1_flushed[b] THEN delta1_blk[b] ELSE "none"]
            /\ delta1_ahead' = (delta1_ahead /\ delta1_flushed[2])
            /\ UNCHANGED delta2_blk
       ELSE /\ delta2_blk' = [b \in Blocks |-> IF delta2_flushed[b] THEN delta2_blk[b] ELSE "none"]
            /\ delta1_ahead' = (delta1_ahead /\ delta2_flushed[2])
            /\ UNCHANGED delta1_blk
    /\ write_req' = "idle"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_flushed,
                   cp2_state, cp2_snap, delta2_flushed,
                   write_blk, writes, restore_phase, restore_tmp, save_snap, base_saved,
                   restored_once, fork_step, fork_disk, fork_src_valid, sec_vars>>

\* `delta.Store.land`: guest write lands on `disk.raw`.
GuestLandWrite ==
    /\ write_req = "released"
    /\ disk' = [disk EXCEPT ![write_blk] = NextBlockVal(disk[write_blk])]
    /\ write_req' = "idle"
    /\ writes' = writes + 1
    /\ UNCHANGED <<rec_vars, disk_unsure, cp1_state, cp1_snap, delta1_blk, delta1_flushed,
                   delta1_ahead, cp2_state, cp2_snap, delta2_blk, delta2_flushed,
                   write_blk, restore_phase, restore_tmp, save_snap,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

\* --- Restore protocol (`restore.zig`: prepare -> mark -> swap_base -> swap_disk -> unlink) ---

RestorePrepare ==
    /\ restore_phase = "idle"
    /\ cp1_state = "taken"
    /\ cp2_state \in {"none", "taken"}
    /\ write_req = "idle"
    /\ fork_step \in {"idle", "made"}
    /\ ~restored_once
    /\ ~disk_unsure
    /\ writes > 0
    /\ save_snap' = disk
    /\ restore_tmp' = ReconstructCp1
    /\ restore_phase' = "prepared"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   base_saved, restored_once, fork_step, fork_disk, fork_src_valid,
                   sec_vars, fault_vars>>

RestoreCommitMarker ==
    /\ restore_phase = "prepared"
    /\ restore_phase' = "committed"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_tmp, save_snap, base_saved, restored_once,
                   fork_step, fork_disk, fork_src_valid, sec_vars, fault_vars>>

RestoreSwapBase ==
    /\ restore_phase = "committed"
    /\ base_saved' = TRUE
    /\ restore_phase' = "swapped_base"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_tmp, save_snap, restored_once,
                   fork_step, fork_disk, fork_src_valid, sec_vars, fault_vars>>

RestoreSwapDisk ==
    /\ restore_phase = "swapped_base"
    /\ disk' = restore_tmp
    /\ restore_phase' = "swapped_disk"
    /\ UNCHANGED <<rec_vars, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_tmp, save_snap, base_saved, restored_once,
                   fork_step, fork_disk, fork_src_valid, sec_vars, fault_vars>>

RestoreFinish ==
    /\ restore_phase = "swapped_disk"
    /\ restore_phase' = "idle"
    /\ restored_once' = TRUE
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_tmp, save_snap, base_saved,
                   fork_step, fork_disk, fork_src_valid, sec_vars, fault_vars>>

\* Crash at any restore step + `restore.recover(s)`.
RestoreCrashAndRecover ==
    /\ restore_phase \in {"prepared", "committed", "swapped_base", "swapped_disk"}
    /\ crashes < MaxCrashes
    /\ IF restore_phase = "prepared"
       THEN /\ restore_tmp' = [b \in Blocks |-> "none"]
            /\ UNCHANGED <<disk, base_saved, restored_once>>
       ELSE /\ base_saved' = TRUE
            /\ disk' = restore_tmp
            /\ restored_once' = TRUE
            /\ UNCHANGED restore_tmp
    /\ restore_phase' = "idle"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_vars, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   save_snap, fork_step, fork_disk, fork_src_valid, sec_vars>>

\* --- Fork protocol (`fork.zig` + `managed.zig`: clone -> apply -> scrub -> sync/make) ---

\* `managed.zig:makeFork` + `fork.zig:begin` (`.clone` under `hook.enter()`).
\* Mutant 4 (`fork_ignores_disk_unsure`): models REAL Zig bug in `managed.zig:1980-1987`,
\* which checks `chain.deltaIds()` without checking `store.disk_unsure` / `store.moments`!
ForkBeginClone ==
    /\ fork_step = "idle"
    /\ restore_phase = "idle"
    /\ \/ cp1_state = "taken"
       \/ (FaultMode = "fork_ignores_disk_unsure" /\ cp1_state = "unsure")
    /\ fork_disk' = SegmentDisk
    /\ fork_src_valid' = (cp1_state = "taken")
    /\ fork_step' = "cloned"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   sec_vars, fault_vars>>

\* `fork.zig` `.apply`: lays flushed delta chain [ckpt-1, ckpt-2] (oldest wins!) over `fork_disk`,
\* running concurrently with guest writes after `hook.leave()`.
\* Mutant 2 (`scrub_before_apply`): runs AFTER `ForkScrub`, letting deltas resurrect `"tok"`!
ForkApplyDeltas ==
    /\ \/ (FaultMode # "scrub_before_apply" /\ fork_step = "cloned")
       \/ (FaultMode = "scrub_before_apply" /\ fork_step = "scrubbed")
    /\ fork_disk' = [b \in Blocks |->
                        IF delta1_flushed[b] /\ delta1_blk[b] # "none" THEN delta1_blk[b]
                        ELSE IF delta2_flushed[b] /\ delta2_blk[b] # "none" THEN delta2_blk[b]
                        ELSE fork_disk[b]]
    /\ fork_step' = IF FaultMode = "scrub_before_apply" THEN "synced" ELSE "applied"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   fork_src_valid, sec_vars, fault_vars>>

\* `fork.zig` `.scrub` (`scrub.zig:scrub`): scrubs login tokens ("tok" -> "v0") from `fork_disk`.
ForkScrub ==
    /\ \/ (FaultMode # "scrub_before_apply" /\ fork_step = "applied")
       \/ (FaultMode = "scrub_before_apply" /\ fork_step = "cloned")
    /\ fork_disk' = [b \in Blocks |-> ScrubVal(fork_disk[b])]
    /\ fork_step' = "scrubbed"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   fork_src_valid, sec_vars, fault_vars>>

\* `fork.zig` `.sync` + `.rename` (`fork-ID.raw`): publishes made fork disk.
ForkSyncAndMake ==
    /\ \/ (FaultMode # "scrub_before_apply" /\ fork_step = "scrubbed")
       \/ (FaultMode = "scrub_before_apply" /\ fork_step = "synced")
    /\ fork_step' = "made"
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   fork_disk, fork_src_valid, sec_vars, fault_vars>>

\* Crash mid-fork + `fork.cleanup`: removes `.tmp` so an unmade fork never persists.
ForkCrashCleanup ==
    /\ fork_step \in {"cloned", "applied", "scrubbed", "synced"}
    /\ crashes < MaxCrashes
    /\ fork_step' = "idle"
    /\ fork_disk' = [b \in Blocks |-> "none"]
    /\ fork_src_valid' = TRUE
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_vars, disk, disk_unsure, cp1_state, cp1_snap, delta1_blk,
                   delta1_flushed, delta1_ahead, cp2_state, cp2_snap, delta2_blk,
                   delta2_flushed, write_req, write_blk, writes,
                   restore_phase, restore_tmp, save_snap, base_saved, restored_once,
                   sec_vars>>

(* ========================================================================= *)
(* SUBSYSTEM 3: SECRET VAULT, KEYCHAIN LOSS, RING EVICTION & REPEAT ADD      *)
(* ========================================================================= *)

\* Fresh `secrets.add`: refused if plaintext already in state or record (`holdsValue`),
\* writes Keychain item first (`keepFirst`), then adds to core & live vault.
SecretAddFresh ==
    /\ vault_state = "absent"
    /\ ~secret_in_state
    /\ ~rec_has_plain
    /\ rec_phase = "ready"
    /\ kc_has' = TRUE
    /\ secret_in_state' = TRUE
    /\ vault_state' = "live"
    /\ UNCHANGED <<rec_vars, stor_vars, fault_vars>>

\* Engine restart after Keychain lost the secret item: `loadVault` leaves `VaultGate` closed!
KeychainLoseSecret ==
    /\ vault_state = "live"
    /\ secret_in_state
    /\ rec_phase = "ready"
    /\ crashes < MaxCrashes
    /\ kc_has' = FALSE
    /\ vault_state' = "missing"
    /\ crashes' = crashes + 1
    /\ had_fault' = TRUE
    /\ UNCHANGED <<rec_vars, stor_vars, secret_in_state>>

\* Bounded `state.ring` rolls past the plaintext event written while `vault_state = "missing"`;
\* `stateHoldsValue` no longer sees it, while immutable `.ravinerec` on disk STILL holds it!
RingEvict ==
    /\ rec_plain_in_ring
    /\ rec_phase = "ready"
    /\ rec_plain_in_ring' = FALSE
    /\ UNCHANGED <<rec_phase, seg1_len, seg2_state, seg_lines_mem, seg_lines_dur,
                   seg_torn_tail, head_seq, head_seg, head_hash_matches, head_mended,
                   mend_count, chain_valid, record_behind, rec_has_plain, rec_ops,
                   stor_vars, sec_vars, fault_vars>>

\* Repeated `secrets.add` (`runtime.zig:565` + `inputs.zig:507` `keepRepeatedValue`).
\* Clean model checks BOTH `~rec_plain_in_ring` AND `~rec_has_plain` (`recording.holdsValue`).
\* Mutant 3 (`repeat_secret_no_rec_check`): models REAL Zig bug in `inputs.zig:507` /
\* `runtime.zig:539,565`, which checks ONLY `!stateHoldsValue` (`~rec_plain_in_ring`)!
SecretAddRepeat ==
    /\ vault_state = "missing"
    /\ secret_in_state
    /\ rec_phase = "ready"
    /\ ~rec_plain_in_ring
    /\ (FaultMode # "repeat_secret_no_rec_check" => ~rec_has_plain)
    /\ vault_state' = "live"
    /\ kc_has' = TRUE
    /\ UNCHANGED <<rec_vars, stor_vars, secret_in_state, fault_vars>>

\* `secrets.delete` + `vault.bury`: removes from `core.State` and buries tombstone in vault/Keychain
\* so redaction persists across restarts and checkpoint restores.
SecretDeleteBury ==
    /\ vault_state = "live"
    /\ secret_in_state
    /\ rec_phase = "ready"
    /\ secret_in_state' = FALSE
    /\ vault_state' = "tombstone"
    /\ UNCHANGED <<rec_vars, stor_vars, kc_has, fault_vars>>

\* Explicit terminal idle step once in-flight protocols are settled.
Quiesce ==
    /\ rec_phase = "ready"
    /\ ~record_behind
    /\ restore_phase = "idle"
    /\ write_req = "idle"
    /\ fork_step \in {"idle", "made"}
    /\ UNCHANGED vars

(* ========================================================================= *)
(* NEXT-STATE RELATION & WEAK FAIRNESS                                       *)
(* ========================================================================= *)

Next ==
    \/ RecAppendClean
    \/ RecAppendOomDefer
    \/ RecCatchUp
    \/ RecAppendPlainSecretWhileMissing
    \/ RecRotateSegment
    \/ RecFlushLines
    \/ RecCommitHead
    \/ RecFlushFailGoBack
    \/ RecCrashMidWrite
    \/ RecCrashLostCommitted
    \/ RecRecoverClean
    \/ RecRecoverMendStep1
    \/ RecCrashMidMend
    \/ RecRecoverMendFinish
    \/ Checkpoint1Moment
    \/ Checkpoint1FlushDisk
    \/ Checkpoint1FlushDiskFail
    \/ Checkpoint2Moment
    \/ Checkpoint2FlushDisk
    \/ GuestSubmitWriteAny
    \/ DeltaFlushBatch
    \/ DeltaFailBatch
    \/ GuestLandWrite
    \/ RestorePrepare
    \/ RestoreCommitMarker
    \/ RestoreSwapBase
    \/ RestoreSwapDisk
    \/ RestoreFinish
    \/ RestoreCrashAndRecover
    \/ ForkBeginClone
    \/ ForkApplyDeltas
    \/ ForkScrub
    \/ ForkSyncAndMake
    \/ ForkCrashCleanup
    \/ SecretAddFresh
    \/ KeychainLoseSecret
    \/ RingEvict
    \/ SecretAddRepeat
    \/ SecretDeleteBury
    \/ Quiesce

Fairness ==
    /\ WF_vars(RecAppendClean)
    /\ WF_vars(RecCatchUp)
    /\ WF_vars(RecRotateSegment)
    /\ WF_vars(RecFlushLines)
    /\ WF_vars(RecCommitHead)
    /\ WF_vars(RecRecoverClean)
    /\ WF_vars(RecRecoverMendStep1)
    /\ WF_vars(RecRecoverMendFinish)
    /\ WF_vars(Checkpoint1Moment)
    /\ WF_vars(Checkpoint1FlushDisk)
    /\ WF_vars(Checkpoint2FlushDisk)
    /\ WF_vars(DeltaFlushBatch)
    /\ WF_vars(GuestLandWrite)
    /\ WF_vars(RestoreCommitMarker)
    /\ WF_vars(RestoreSwapBase)
    /\ WF_vars(RestoreSwapDisk)
    /\ WF_vars(RestoreFinish)
    /\ WF_vars(ForkBeginClone)
    /\ WF_vars(ForkApplyDeltas)
    /\ WF_vars(ForkScrub)
    /\ WF_vars(ForkSyncAndMake)

Spec == Init /\ [][Next]_vars /\ Fairness

(* ========================================================================= *)
(* SAFETY INVARIANTS                                                         *)
(* ========================================================================= *)

TypeOK ==
    /\ rec_phase \in {"ready", "committing_lines", "committing_head", "recovering", "mending_wrote_seg"}
    /\ seg1_len \in 0..(MaxSeq + 1)
    /\ seg2_state \in {"none", "torn_hdr", "empty_hdr", "has_line", "set_aside"}
    /\ seg_lines_mem \in 0..(MaxSeq + 1)
    /\ seg_lines_dur \in 0..(MaxSeq + 1)
    /\ seg_torn_tail \in BOOLEAN
    /\ head_seq \in 0..(MaxSeq + 1)
    /\ head_seg \in 0..2
    /\ head_hash_matches \in BOOLEAN
    /\ head_mended \in BOOLEAN
    /\ mend_count \in 0..2
    /\ chain_valid \in BOOLEAN
    /\ record_behind \in BOOLEAN
    /\ rec_has_plain \in BOOLEAN
    /\ rec_plain_in_ring \in BOOLEAN
    /\ rec_ops \in 0..MaxRecOps
    /\ disk \in [Blocks -> BlockVals]
    /\ disk_unsure \in BOOLEAN
    /\ cp1_state \in {"none", "moment", "taken", "unsure"}
    /\ cp1_snap \in [Blocks -> OptBlockVals]
    /\ delta1_blk \in [Blocks -> OptBlockVals]
    /\ delta1_flushed \in [Blocks -> BOOLEAN]
    /\ delta1_ahead \in BOOLEAN
    /\ cp2_state \in {"none", "moment", "taken"}
    /\ cp2_snap \in [Blocks -> OptBlockVals]
    /\ delta2_blk \in [Blocks -> OptBlockVals]
    /\ delta2_flushed \in [Blocks -> BOOLEAN]
    /\ write_req \in {"idle", "waiting", "released"}
    /\ write_blk \in Blocks
    /\ writes \in 0..MaxWrites
    /\ restore_phase \in {"idle", "prepared", "committed", "swapped_base", "swapped_disk"}
    /\ restore_tmp \in [Blocks -> OptBlockVals]
    /\ save_snap \in [Blocks -> OptBlockVals]
    /\ base_saved \in BOOLEAN
    /\ restored_once \in BOOLEAN
    /\ fork_step \in {"idle", "cloned", "applied", "scrubbed", "synced", "made"}
    /\ fork_disk \in [Blocks -> OptBlockVals]
    /\ fork_src_valid \in BOOLEAN
    /\ vault_state \in {"absent", "live", "missing", "tombstone"}
    /\ kc_has \in BOOLEAN
    /\ secret_in_state \in BOOLEAN
    /\ crashes \in 0..MaxCrashes
    /\ had_fault \in BOOLEAN

\* 1. NoSilentCorruption:
\*    - Hash chain remains unbroken; durable lines never exceed in-memory lines;
\*    - Every taken checkpoint (both cp1 AND cp2 in the multi-delta chain!) reconstructs its
\*      exact moment snapshot (`HFenceAny`), including after restore swaps `disk.raw -> base-SAVE.raw`;
\*    - A completed restore puts `disk.raw` at exact `cp1_snap` and preserves `save_snap`.
NoSilentCorruption ==
    /\ chain_valid
    /\ seg_lines_dur <= seg_lines_mem
    /\ (cp1_state = "taken" => ReconstructCp1 = cp1_snap)
    /\ (cp2_state = "taken" => ReconstructCp2 = cp2_snap)
    /\ (restored_once => (disk = cp1_snap /\ base_saved /\ save_snap[1] # "none"))

\* 2. ForkPrefixImmutability:
\*    - Every fork must originate from a genuinely taken (non-unsure) checkpoint;
\*    - Once a fork is `"made"`, every block equals the scrubbed exact cp1 snapshot
\*      regardless of concurrent/subsequent parent writes, copy-ahead, cp2 creation,
\*      restores, or crashes.
ForkPrefixImmutability ==
    /\ (fork_step # "idle" => fork_src_valid)
    /\ (fork_step = "made" =>
            /\ cp1_state = "taken"
            /\ \A b \in Blocks : fork_disk[b] = ScrubVal(cp1_snap[b]))

\* 3. NoOrphanedHeadSegment:
\*    - Whenever the recorder is `"ready"` (normal or post-recovery), `head_file` matches
\*      the exact intact durable tip: no torn tail remains, no torn seg2 header remains,
\*      `head_seq = seg_lines_dur`, `head_hash_matches = TRUE`, and `head_seg` names the
\*      real segment holding `head_seq`.
NoOrphanedHeadSegment ==
    rec_phase = "ready" =>
        /\ ~seg_torn_tail
        /\ seg2_state # "torn_hdr"
        /\ head_hash_matches
        /\ head_seq = seg_lines_dur
        /\ seg_lines_mem = seg_lines_dur
        /\ head_seg = LastLineSeg(seg_lines_dur, seg2_state)

\* 4. RecoveryIdempotence:
\*    - Nested crashes during `Scope.recover` / `Scope.mend` never double-mend (`mend_count <= 1`);
\*    - Once `head` matches after recovery, `mend_count = 0` and `~head_mended`;
\*    - Restores after marker commit never lose `save_snap` or leave `restore_tmp` uninitialized.
RecoveryIdempotence ==
    /\ mend_count <= 1
    /\ (head_hash_matches => (mend_count = 0 /\ ~head_mended))
    /\ (restore_phase \in {"committed", "swapped_base", "swapped_disk"} =>
            restore_tmp = cp1_snap /\ save_snap[1] # "none")

\* 5. NoUnredactedLeakAcrossRestore:
\*    - `secret-never-written-down`: no live or tombstoned secret in the vault ever coexists
\*      with an unredacted plaintext copy in any on-disk `.ravinerec` segment (across fresh add,
\*      Keychain loss + repeated `secrets.add`, crash recovery, or restore);
\*    - `ForkDiskClean`: no `"made"` fork disk ever contains an unscrubbed login token ("tok");
\*    - Vault tombstone persists whenever a deleted secret existed (`kc_has` remains TRUE).
NoUnredactedLeakAcrossRestore ==
    /\ (vault_state \in {"live", "tombstone"} => ~rec_has_plain)
    /\ (fork_step = "made" => \A b \in Blocks : fork_disk[b] # "tok")
    /\ (vault_state = "tombstone" => kc_has)

(* ========================================================================= *)
(* TEMPORAL LIVENESS PROPERTIES (under weak fairness WF_vars)                *)
(* ========================================================================= *)

\* 6a. RecoveryTerminates:
\*     Every recorder recovery / mend, deferred OOM catch-up, and committed restore settles cleanly.
RecoveryTerminates ==
    /\ [](rec_phase \in {"recovering", "mending_wrote_seg"} => <>(rec_phase = "ready"))
    /\ [](record_behind => <>(~record_behind /\ rec_phase = "ready"))
    /\ [](restore_phase \in {"committed", "swapped_base", "swapped_disk"} => <>(restore_phase = "idle" /\ restored_once))

\* 6b. ForkEventuallySettles:
\*     Every started fork either finishes `"made"` or cleans up to `"idle"` after crash.
ForkEventuallySettles ==
    [](fork_step \in {"cloned", "applied", "scrubbed", "synced"} => <>(fork_step \in {"idle", "made"}))

\* 6c. NoFaultProgress (guides/protocol-models.md witness):
\*     With zero faults (`[](~had_fault)`), a checkpoint is taken, a fork completes cleanly,
\*     and the recorder commits at least one durable line.
NoFaultProgress ==
    [](~had_fault) => <>(cp1_state = "taken" /\ fork_step = "made" /\ head_seq >= 1 /\ rec_phase = "ready")

=============================================================================
