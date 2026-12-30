# One Zig core and zero-logic UI across hosts

## Scope

Builds protocol v11, the pure sans-IO Zig core (`appcore_core`, native and `wasm32`), the single zero-logic TypeScript interface (`ui/`), and the macOS `WKWebView` + native sheet host (`desktop/mac/`), replacing `app/` and `ui-blood/` only after Gate 2 proves Stages S0–S11, Phase-0 kill gates G1–G8, TLA+ models M1–M8 and the `pre-single-ui` rollback drill.

## Protocol model

Requires six upfront TLA+ models passing `tools/tla/tlc` (each with a no-fault progress witness, a planted fault on the fault-free path, and a 1-to-1 permanent-check mapping table per `guides/protocol-models.md`) archived under dated `research/<YYYY-MM-DD>-<id>-tla/` folders before `started` is set or Gate 2 passes:

- **M1 `ProtocolV11Streams`** (`research/<YYYY-MM-DD>-streams-tla/`): credit-paced streams, half-close, mid-stream port revocation and `signin_callback`.
- **M2 `ImportStreamCommit`** (`research/<YYYY-MM-DD>-import-stream-tla/`): staged import, journal and atomic rename crash recovery.
- **M3 `SealAndProposalAuth`** + `VaultCommit.cfg` (`research/<YYYY-MM-DD>-proposals-tla/`): separate proposer/approver sessions, single-use consumption, pure `basisOf`, expiry and Keychain/vault staging atomicity.
- **M4 `MultiViewPresenterV2`** (`research/<YYYY-MM-DD>-presenter-tla/`): independent views, pinned snapshots, hibernation and `hostJobGateOf`.
- **M5 `ActionOutcome`** (`research/<YYYY-MM-DD>-action-outcome-tla/`): idempotent resend and `outcome_unknown` recovery.
- **M6 `RecipeSetupJob`** (`research/<YYYY-MM-DD>-recipe-setup-tla/`): exclusive job claim and approved lock-digest enforcement.
