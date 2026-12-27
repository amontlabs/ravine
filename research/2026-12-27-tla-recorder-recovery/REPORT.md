# Core Recorder, Multi-Delta Checkpoint, Restore & Fork Crash-Recovery TLA+ Report

Formal model-checking study, 27 December 2026, on an Apple Silicon Mac (16 cores, macOS 27.2.1),
using TLC 2.19 (`tla2tools.jar` 1.7.4, OpenJDK 25.0.1) via `tools/tla/tlc`, against
`main@b664b26e1` on branch `docs/tla-recorder-model-check`.

## Scope and extracted state machine

The TLA+ specification [`RecorderRecovery.tla`](RecorderRecovery.tla) models Ravine's coupled
recorder, multi-delta copy-before-write checkpoint + copy-ahead, restore, fork, and secret-vault
crash-recovery protocols extracted directly from the Zig engine and helper sources at
`main@b664b26e1`:

- [`engine/src/recorder/recorder.zig`](../../engine/src/recorder/recorder.zig) — `Scope.appendFramed`,
  `Scope.beginSegment`, `commitGroup`, `Scope.goBack`, `Scope.recover`, `Scope.recoverSegment`,
  `Scope.mend`, `Scope.setAside`, `verifyFiles`
- [`engine/src/recorder/segment.zig`](../../engine/src/recorder/segment.zig) — 128-byte SHA-256
  segment headers, CRC-32C framed lines, `Frames.next` torn/damaged detection
- [`engine/src/loop/recording.zig`](../../engine/src/loop/recording.zig) — `Recording.openWithOptions`,
  `Recording.holdsValue`, `Recording.catchUp`, `Recording.recordInput`
- [`engine/src/loop/runtime.zig`](../../engine/src/loop/runtime.zig) — `Runtime.open`, `loadVault`,
  `callStaged`, `applyInput`, `record_behind` / `catchUpRecord`, `VaultGate`
- [`engine/src/loop/inputs.zig`](../../engine/src/loop/inputs.zig) — `refused`, `stateHoldsValue`,
  `followAndRecord`, `keepRepeatedValue`
- [`engine/src/helper/storage/delta.zig`](../../engine/src/helper/storage/delta.zig) — `Store.submit`,
  `copyRange`, bounded 1:1 `copyAhead`, `flushBatch`, `failBatch`, `moment`, `flushDisk`
- [`engine/src/helper/storage/chain.zig`](../../engine/src/helper/storage/chain.zig) — `Chain.sourceOf`,
  multi-delta oldest-wins `apply`
- [`engine/src/helper/storage/restore.zig`](../../engine/src/helper/storage/restore.zig) — `prepare`,
  `mark` (`restore.marker`), `commit` (`disk.raw -> base-SAVE.raw`, `restore.tmp -> disk.raw`),
  `recover`
- [`engine/src/helper/storage/fork.zig`](../../engine/src/helper/storage/fork.zig) — `Job.advance`
  (`clone -> apply -> scrub -> sync -> rename`), `cleanup`
- [`engine/src/helper/runner/managed.zig`](../../engine/src/helper/runner/managed.zig) —
  `holdsCheckpoint`, `makeFork`, `forkInto`
- [`engine/src/drivers/helper.zig`](../../engine/src/drivers/helper.zig) — `HelperDriver.swap`,
  `HelperDriver.forkDisk`, `HelperDriver.forkStopped`

See also [`guides/protocol-models.md`](../../guides/protocol-models.md).

### Modeled state variables

| Subsystem | State variables | What they model |
|---|---|---|
| Recorder & `Scope.recover` | `rec_phase`, `seg1_len`, `seg2_state`, `seg_lines_mem`, `seg_lines_dur`, `seg_torn_tail`, `head_seq`, `head_seg`, `head_hash_matches`, `head_mended`, `mend_count`, `chain_valid`, `record_behind`, `rec_has_plain`, `rec_plain_in_ring`, `rec_ops` | Append-only 2-segment chain (`000001.ravinerec`, `000002.ravinerec`), `beginSegment` rotation, `commitGroup` line-flush vs `head` placement, `goBack`, `record_behind` OOM catch-up, torn tails/headers, lost committed lines, `Scope.mend` + `r.mended_head` recognition across nested crashes, and bounded `state.ring` eviction |
| Multi-delta checkpoints, copy-ahead, restore & fork | `disk`, `disk_unsure`, `cp1_state`, `cp1_snap`, `delta1_blk`, `delta1_flushed`, `delta1_ahead`, `cp2_state`, `cp2_snap`, `delta2_blk`, `delta2_flushed`, `write_req`, `write_blk`, `writes`, `restore_phase`, `restore_tmp`, `save_snap`, `base_saved`, `restored_once`, `fork_step`, `fork_disk`, `fork_src_valid` | Two-block disk (`Blocks = {1, 2}`: data + login-token block), two-checkpoint multi-delta chain (`cp1 -> cp2`), speculative 1:1 `copyAhead` into the open batch, `F_FULLFSYNC` batch fence & `failBatch`, `flushDisk` failure (`disk_unsure`), 5-step crash-safe `restore.marker` swap to `base-SAVE.raw`, and concurrent multi-step fork (`clone -> apply -> scrub -> sync -> made`) + `fork.cleanup` |
| Secret vault & `VaultGate` | `vault_state`, `kc_has`, `secret_in_state` | Live secrets, Keychain loss across crash (`VaultGate` closed), plaintext writes during Keychain loss, repeated `secrets.add` (`keepRepeatedValue`), and `secrets.delete` tombstones |
| Fault & progress witness | `crashes`, `had_fault` | Bounded fault budget (`MaxCrashes = 2`, allowing nested crash-during-mend and crash-during-restore) and zero-fault witness for `NoFaultProgress` |

## Verified safety invariants and temporal liveness properties

All six safety invariants and three temporal liveness properties (under weak fairness `WF_vars`)
are checked in [`RecorderRecovery.cfg`](RecorderRecovery.cfg) with deadlock checking enabled and
the zero-dead-actions gate enforced:

1. **`TypeOK`** — all 42 state variables remain within their finite type domains.
2. **`NoSilentCorruption`** — the recorder hash chain stays intact (`chain_valid`,
   `seg_lines_dur <= seg_lines_mem`), every taken checkpoint in the multi-delta chain (`cp1` and
   `cp2`) reconstructs its exact moment snapshot (`ReconstructCp1 = cp1_snap`,
   `ReconstructCp2 = cp2_snap`) across writes, copy-ahead, batch failures, and restore swaps to
   `base-SAVE.raw`, and completed restores leave `disk = cp1_snap` with `save_snap` preserved.
3. **`ForkPrefixImmutability`** — every fork originates from a genuinely taken (non-unsure)
   checkpoint (`fork_src_valid`), and every `"made"` fork disk equals the exact scrubbed `cp1`
   snapshot regardless of concurrent or subsequent parent writes, copy-ahead, `cp2` creation,
   restores, or crashes.
4. **`NoOrphanedHeadSegment`** — whenever `rec_phase = "ready"` (normal operation or after
   `Scope.recover`), no torn tail or torn empty segment-2 header remains, `head_hash_matches` holds,
   `head_seq = seg_lines_dur = seg_lines_mem`, and `head_seg` names the real segment holding
   `head_seq`.
5. **`RecoveryIdempotence`** — nested crashes between `Scope.mend`'s atomic segment write and
   `Scope.recover`'s `head` commit never double-mend (`mend_count <= 1`), matched heads clear
   `head_mended` and `mend_count`, and committed restores preserve `restore_tmp = cp1_snap` and
   `save_snap` across recovery.
6. **`NoUnredactedLeakAcrossRestore`** — no live or tombstoned secret in `vault` ever coexists
   with an unredacted plaintext copy in any `.ravinerec` segment (`secret-never-written-down`),
   no `"made"` fork disk retains an unscrubbed login token (`"tok"`), and tombstones stay in
   Keychain (`kc_has`).
7. **`RecoveryTerminates` (liveness)** — every recorder recovery/mend, deferred OOM `record_behind`
   catch-up, and committed restore eventually completes cleanly.
8. **`ForkEventuallySettles` (liveness)** — every started fork eventually reaches `"made"` or
   cleans up to `"idle"` after crash.
9. **`NoFaultProgress` (liveness witness)** — with zero faults (`[](~had_fault)`), `cp1` is taken,
   a fork completes (`fork_step = "made"`), and the recorder commits durable lines (`head_seq >= 1`).

## Exact TLC commands and results

### Clean exhaustive verification

Run from the repository root:

```bash
TLC_JAVA_OPTS="-Xmx8G" tools/tla/tlc research/2026-12-27-tla-recorder-recovery/RecorderRecovery.tla
```

| Model | Config | Exit | Generated states | Distinct states | Temporal graph states | Graph depth | Elapsed | Actions covered |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Clean `RecorderRecovery` | [`RecorderRecovery.cfg`](RecorderRecovery.cfg) | `0` | `1,890,185` | `520,447` | `2,602,235` (5 branches) | `37` | `32s` | `40 / 40` (0 dead) |

Deadlock checking and the zero-dead-actions gate passed with zero errors. Every one of the 40
named actions in `Next` fired (from `710` transitions on `Checkpoint1Moment` and `3,026` on
`Checkpoint1FlushDiskFail` up to `119,278` on `GuestSubmitWrite` and `129,217` on
`Checkpoint2FlushDisk`, including `9,312` transitions on nested `RecCrashMidMend` and `34,288` on
`RestoreCrashAndRecover`).

### Negative mutants & liveness witness (non-vacuousness and real-code proofs)

Run from the repository root with `--fault-run`:

```bash
for m in Mutant1_NoBatchFence Mutant2_ForkScrubBeforeApply Mutant3_RepeatSecretRecordLeak \
         Mutant4_MakeForkDiskUnsure Mutant5_DoubleMendOnCrash Mutant6_OrphanTornSeg2; do
  TLC_JAVA_OPTS="-Xmx4G" tools/tla/tlc --fault-run \
    -config "research/2026-12-27-tla-recorder-recovery/${m}.cfg" \
    research/2026-12-27-tla-recorder-recovery/RecorderRecovery.tla
done
```

| Run | Mutation / Real-Code Audit | Violated Property | Exit | Generated | Distinct | Trace len | Elapsed |
|---|---|---|---:|---:|---:|---:|---:|
| Mutant 1 | [`Mutant1_NoBatchFence.cfg`](Mutant1_NoBatchFence.cfg) (`FaultMode = "no_fence"`): guest write lands before `DeltaFlushBatch` (`delta.zig`'s `Planted.no_fence`) | `NoSilentCorruption` | `12` | `521` | `310` | `6` | `00s` |
| Mutant 2 | [`Mutant2_ForkScrubBeforeApply.cfg`](Mutant2_ForkScrubBeforeApply.cfg) (`FaultMode = "scrub_before_apply"`): fork scrubs before laying `delta1` (incl. `copyAhead` block 2 `"tok"`) | `ForkPrefixImmutability` (and `NoUnredactedLeakAcrossRestore`) | `12` | `11,524` | `4,547` | `9` | `00s` |
| Mutant 3 | [`Mutant3_RepeatSecretRecordLeak.cfg`](Mutant3_RepeatSecretRecordLeak.cfg) (`FaultMode = "repeat_secret_no_rec_check"`): **real `main@b664b26e1` Zig code** in `runtime.zig:539,565` & `inputs.zig:507` | `NoUnredactedLeakAcrossRestore` | `12` | `10,005` | `3,698` | `8` | `00s` |
| Mutant 4 | [`Mutant4_MakeForkDiskUnsure.cfg`](Mutant4_MakeForkDiskUnsure.cfg) (`FaultMode = "fork_ignores_disk_unsure"`): **real `main@b664b26e1` Zig code** in `managed.zig:1980-1987` | `ForkPrefixImmutability` | `12` | `484` | `307` | `4` | `00s` |
| Mutant 5 | [`Mutant5_DoubleMendOnCrash.cfg`](Mutant5_DoubleMendOnCrash.cfg) (`FaultMode = "no_mended_head_check"`): omit `r.mended_head` check in `Scope.recover` | `RecoveryIdempotence` | `12` | `3,083` | `1,417` | `8` | `00s` |
| Mutant 6 | [`Mutant6_OrphanTornSeg2.cfg`](Mutant6_OrphanTornSeg2.cfg) (`FaultMode = "leave_torn_seg2"`): omit unlinking torn empty seg2 header in `Scope.recover` | `NoOrphanedHeadSegment` | `12` | `1,668` | `833` | `10` | `00s` |
| Witness | Diagnostic (`FaultMode = "break_no_fault_progress"`): gate `Checkpoint1Moment` on `had_fault` | `NoFaultProgress` (temporal) | `13` | `59,088` | `21,073` | `11` | `00s` |

### Summary of mutant counterexample traces

- **Mutant 1 (`NoSilentCorruption`, 6 states):** `Init` -> `RecAppendOomDefer` -> `Checkpoint1Moment`
  -> `GuestSubmitWrite(1)` (copies block 1 and speculatively `copyAhead`s block 2 into unflushed
  `delta1`, releases write without fencing) -> `Checkpoint1FlushDisk` -> `GuestLandWrite` overwrites
  `disk[1] = "v1"` while `delta1_flushed[1] = FALSE`, corrupting `ReconstructCp1[1]`.
- **Mutant 2 (`ForkPrefixImmutability` / `NoUnredactedLeakAcrossRestore`, 9 states):** `Init` ->
  `Checkpoint1Moment` -> `Checkpoint1FlushDisk` -> `GuestSubmitWrite(1)` (speculatively copies
  adjacent block 2 = `"tok"` into `delta1_blk[2]`) -> `DeltaFlushBatch` -> `ForkBeginClone` ->
  `ForkScrub` (scrubs `"tok" -> "v0"` prematurely) -> `ForkApplyDeltas` (re-applies flushed
  `delta1_blk[2] = "tok"` back over the scrubbed fork disk!) -> `ForkSyncAndMake` publishes a fork
  disk containing `"tok"`.
- **Mutant 3 (`NoUnredactedLeakAcrossRestore`, 8 states — Real Zig Bug #1):** `Init` ->
  `SecretAddFresh` -> `KeychainLoseSecret` (`vault_state = "missing"`) ->
  `RecAppendPlainSecretWhileMissing` -> `RecFlushLines` -> `RecCommitHead` -> `RingEvict`
  (`rec_plain_in_ring = FALSE`, while `rec_has_plain = TRUE` on disk) -> `SecretAddRepeat`
  re-admits the secret into `vault_state = "live"` while its plaintext value sits on disk in
  `.ravinerec`.
- **Mutant 4 (`ForkPrefixImmutability`, 4 states — Real Zig Bug #2):** `Init` -> `Checkpoint1Moment`
  -> `Checkpoint1FlushDiskFail` (`cp1_state = "unsure"`, `disk_unsure = TRUE`, `ckpt-1.idx` still on
  disk) -> `ForkBeginClone` accepts `cp1` as `known` without checking `disk_unsure`.
- **Mutant 5 (`RecoveryIdempotence`, 8 states):** `Init` -> `RecAppendClean` -> `RecFlushLines` ->
  `RecCommitHead` -> `RecCrashLostCommitted` -> `RecRecoverMendStep1` (`mend_count = 1`,
  `rec_phase = "mending_wrote_seg"`) -> `RecCrashMidMend` -> `RecRecoverMendStep1` runs a second
  time (`mend_count = 2`), double-mending the same lost head.
- **Mutant 6 (`NoOrphanedHeadSegment`, 10 states):** Two committed lines fill segment 1 ->
  `RecRotateSegment` -> `RecCrashMidWrite` leaves `seg2_state = "torn_hdr"` -> `RecRecoverClean`
  transitions to `rec_phase = "ready"` while leaving the torn segment-2 header orphaned on disk.
- **Witness (`NoFaultProgress`, 11 states):** With `Checkpoint1Moment` gated on `had_fault`, TLC
  constructs a fair fault-free stuttering trace where the recorder commits lines and `SecretAddFresh`
  + `SecretDeleteBury` run, yet `cp1` is never taken and no fork ever completes.

## Genuine defects and corner cases discovered in `main@b664b26e1`

Auditing the real Zig implementation while extracting [`RecorderRecovery.tla`](RecorderRecovery.tla)
uncovered **two TLC-witnessed defects** and **three additional verified source-level findings**. Per
branch rules, `engine/` was not edited on this `docs(research):` branch.

### Finding #1 (High — Security & Permanent Record Read DoS, TLC-witnessed by Mutant 3): Repeated `secrets.add` (`keepRepeatedValue`) omits `recording.holdsValue`

- **Exact locations:**
  - [`engine/src/loop/runtime.zig`](../../engine/src/loop/runtime.zig#L538-L547) (`callStaged`: calls
    `rt.recording.holdsValue(value)` only inside `if (inputs.isFreshRequest(rt.store.state, &in))`)
  - [`engine/src/loop/runtime.zig`](../../engine/src/loop/runtime.zig#L565-L572) (`callStaged` reply
    path: calls `inputs.keepRepeatedValue` without checking `rt.recording.holdsValue`)
  - [`engine/src/loop/inputs.zig`](../../engine/src/loop/inputs.zig#L498-L515) (`keepRepeatedValue`:
    checks `exists and !vault.has(added.secret) and !stateHoldsValue(state, v)` only)
  - [`engine/src/loop/server.zig`](../../engine/src/loop/server.zig#L2556-L2576) (`checkLineStreaming`
    / `LineVerdict.leaked`: refuses reads touching any line holding a vault secret with `.not_allowed`)
- **Verified mechanism:** On a fresh `secrets.add`, Ravine enforces `secret-never-written-down` by
  checking both `stateHoldsValue(state, v)` and `rt.recording.holdsValue(v)`. However, if the
  Keychain loses a secret across a restart (`!vault.has(id)`), `VaultGate` blocks helper sources and
  record reads, but host mutation calls (such as `checkpoints.create` with a label containing `v`,
  or `network.allow_host` + `revoke_host`) pass `inputs.refused` because `v` is absent from `vault`
  and are appended plaintext into `.ravinerec`. Once subsequent events roll that event out of
  bounded `state.ring` (`core.State` does not retain checkpoint labels outside `state.ring`),
  `stateHoldsValue(state, v)` returns `false`. Replaying the original `secrets.add` request bypasses
  the `isFreshRequest` check at `runtime.zig:539`, passes `!stateHoldsValue(state, v)` inside
  `keepRepeatedValue`, restores `v` into `rt.vault` and Keychain, and reopens `VaultGate` — leaving
  a live secret's plaintext permanently on disk in `.ravinerec` and causing `record.query`,
  `record.browse`, and `receipts.export` over that segment to permanently fail with `.not_allowed`.
- **Recommended fix:** Gate `keepRepeatedValue` in `runtime.zig:565` on
  `!(try rt.recording.holdsValue(v))` (mirroring line 540), refusing to re-admit any value already
  present in on-disk record segments or `.lost-*` files.

### Finding #2 (High — Unflushed/Untaken Checkpoint Forking, TLC-witnessed by Mutant 4): `Runner.makeFork` omits `store.disk_unsure` and `store.moments` checks

- **Exact locations:**
  - [`engine/src/helper/runner/managed.zig`](../../engine/src/helper/runner/managed.zig#L1948-L1957)
    (`holdsCheckpoint`: explicitly checks `if (store.disk_unsure or std.mem.indexOfScalar(u64, store.moments[0..store.moment_count], id) != null) return false;`)
  - [`engine/src/helper/runner/managed.zig`](../../engine/src/helper/runner/managed.zig#L1975-L1988)
    (`makeFork`: checks only `chain.deltaIds()` and `chain.baseIds()`, omitting `st.disk_unsure` and
    `st.moments`)
  - [`engine/src/helper/storage/delta.zig`](../../engine/src/helper/storage/delta.zig#L797-L805)
    (`flushDisk` failure sets `self.disk_unsure = true` and clears `self.moment_count`, while leaving
    the untaken `ckpt-ID.idx` / `ckpt-ID.data` files in the folder until restart)
- **Verified mechanism:** After `Store.moment(id)` creates `ckpt-ID.idx` and `Store.flushDisk()`
  fails, `ckpt-ID.idx` remains in `chain.deltaIds()` even though the checkpoint was never durably
  taken and `store.disk_unsure == true`. `holdsCheckpoint(id)` correctly rejects it, but
  `makeFork(id)` treats `id` as `known` and runs `storage.fork.begin` against the untaken/unsure
  checkpoint.
- **Recommended fix:** Have `makeFork` reject when `st.disk_unsure` or `target_id` is in
  `st.moments[0..st.moment_count]` (or delegate the check directly to the same predicate as
  `holdsCheckpoint`).

### Finding #3 (Medium — Missing Directory `fsync` After Running-Fork Rename): `Runner.forkInto` omits `flushDir(dest)` and `flushDir(src)`

- **Exact locations:**
  - [`engine/src/helper/runner/managed.zig`](../../engine/src/helper/runner/managed.zig#L2040-L2046)
    (`forkInto`: calls `sys.rename(made, dest_disk)` and immediately returns `.ok` without flushing
    either `dest` or `src`)
  - Compare [`engine/src/drivers/helper.zig`](../../engine/src/drivers/helper.zig#L3571-L3575)
    (`forkStopped`: explicitly calls `sys.flushDir(dst)` and `sys.flushDir(src)` immediately after
    `sys.rename(from, to)`)
- **Verified mechanism:** In the running-computer fork path, `forkInto` flushes neither `dest` nor
  `src` after moving `src/fork-<id>.raw` to `dest/disk.raw`. In `HelperDriver.forkLocked`
  (`helper.zig:3482-3499`), `dest` only gets an incidental directory flush if `lease` did not yet
  exist (`writeLeaseCurrent`); `src` is never flushed on any running-fork path, leaving the removal
  of `src/fork-<id>.raw` unsynced across power loss.
- **Recommended fix:** Call `sys.flushDir(dest)` and `sys.flushDir(r.dir())` immediately after
  `sys.rename(made, dest_disk)` in `managed.zig:2045`, matching `forkStopped`.

### Finding #4 (Low — Base-Only Checkpoint Lookup Asymmetry): `HelperDriver.swap` checks only `chain.deltaIds()`

- **Exact locations:**
  - [`engine/src/drivers/helper.zig`](../../engine/src/drivers/helper.zig#L3446-L3448) (`swap`:
    `if (std.mem.indexOfScalar(u64, chain.deltaIds(), target) == null) return .{ .refused = .{ .failed = .unknown_checkpoint } };`)
  - Compare `helper.zig:3553-3555` (`forkStopped`), `managed.zig:1956` (`holdsCheckpoint`), and
    `managed.zig:1982-1983` (`makeFork`), all of which accept `chain.deltaIds()` **or**
    `chain.baseIds()`.
- **Verified mechanism:** While checkpoint thinning is not yet user-exposed, `chain.zig:18` allows a
  zero-copy delta whose base remains in `baseIds()` to be absent; `HelperDriver.swap` would refuse
  restoring such a base-only checkpoint even though `chain.sourceOf(target)` and `forkStopped`
  handle it.

### Finding #5 (Low — Closed-Segment Trailing Garbage Behavior vs Doc & `verifyFiles`): `Scope.recover` silently truncates trailing bytes in closed segments

- **Exact locations:**
  - [`engine/src/recorder/recorder.zig`](../../engine/src/recorder/recorder.zig#L5-L7) (module
    header: states startup "stops with `Damaged` on any damage at or before it, or in a closed
    segment")
  - [`engine/src/recorder/recorder.zig`](../../engine/src/recorder/recorder.zig#L980-L986) and
    [`recorder.zig`](../../engine/src/recorder/recorder.zig#L1074-L1081) (`Scope.recover` collects
    `.cut` tails on earlier segments into `tails` and silently truncates them if the next segment's
    header chains from the last valid line)
  - Compare [`engine/src/recorder/recorder.zig`](../../engine/src/recorder/recorder.zig#L2299-L2325)
    (`verifyFiles` reports `.damaged` on any torn/damaged trailing bytes in a closed segment)
- **Verified mechanism:** Because `Scope.beginSegment` requires `self.settled` and `!cut_due`, a
  closed segment cannot legitimately acquire trailing bytes in normal execution. If external
  corruption appends bytes past the last valid frame of closed segment `n < head_segment` while
  segment `n+1` still chains from that last line, `verifyWithSys` reports `.damaged`, whereas
  `Scope.recover` silently truncates closed segment `n` without returning `Damaged` or preserving
  the trailing bytes in a `.lost-*` file.

## Mapping to permanent Zig checks (`guides/protocol-models.md`)

| TLA+ Property / Fault Transition | Permanent Zig Check / Target |
|---|---|
| `NoSilentCorruption` (chain + multi-delta `HFenceAny` + `copyAhead` + restore) | `engine/src/recorder/recorder.zig` (`verifyFiles`, crash tests); `engine/src/helper/storage/delta.zig` & `chain.zig` (`storage-sim` `HFenceAny`, `HFlush`, `RestoreExact`) |
| `ForkPrefixImmutability` (`fork_src_valid`, concurrent writes + multi-delta apply) | `engine/src/helper/storage/fork.zig` (`BusyGuest` concurrent-write test); **gap:** add `managed.zig:makeFork` test rejecting `disk_unsure` / unflushed moments (Finding #2) |
| `NoOrphanedHeadSegment` (torn tails, torn seg2 headers, `head` alignment) | `engine/src/recorder/recorder.zig` (`Scope.recover` & `Scope.verify` fault-injection suites); **gap:** reconcile closed-segment `.cut` behavior with `verifyFiles` (Finding #5) |
| `RecoveryIdempotence` (nested crash mid-mend `r.mended_head` & mid-restore commit) | `engine/src/recorder/recorder.zig` (`Scope.mend` / `mendedFrom` crash suites); `engine/src/helper/storage/restore.zig` (nested power-cut test) |
| `NoUnredactedLeakAcrossRestore` (`secret-never-written-down` + `ForkDiskClean`) | `engine/src/helper/storage/fork.zig` & `scrub.zig` (`Planted.scrub_before_apply`, `scrub_fuzz_test.zig`); `engine/src/loop/runtime.zig` & `server.zig` (`VaultGate`, `checkLineStreaming`); **gap:** add `runtime.zig` test covering Keychain loss + plaintext label + ring wrap + repeated `secrets.add` (Finding #1) |
| `RecoveryTerminates` / `ForkEventuallySettles` / `NoFaultProgress` | `engine/src/loop/runtime.zig` (`record_behind` catch-up tests); `engine/src/drivers/helper_test.zig` (fork & restore lifecycle tests); **gap:** add crash test covering `managed.zig:forkInto` dir-flush durability (Finding #3) |
