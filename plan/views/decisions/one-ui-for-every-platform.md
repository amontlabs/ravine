# One interface for every platform

Replaces `mac-app-language`.

## The choice

Maintaining separate Swift (`app/`) and Blood (`ui-blood/`) interfaces alongside a future Linux and browser interface duplicates every screen, state transition and regression check. Putting all application logic into one pure sans-IO Zig core (`appcore_core`) and rendering from one zero-logic TypeScript interface (`ui/`) lets macOS, Linux desktop and web share one verified UI bundle (`MANIFEST-UI.sha256`), while keeping grant confirmation and plaintext secrets strictly out of band in native OS sheets (`confirm.sock`) or on the dedicated Seal origin (`ui/seal/`, `seal.sock`).

## Deletion and rollback rule (R3)

`app/` and `ui-blood/` are deleted only after Gate 2 proves the salvage stages (S0–S11), the Phase-0 kill-gate trials (G1–G8), TLA+ models M1–M8 and the `pre-single-ui` rollback drill. Between Wave 2 and Gate 3, `main` holds no desktop app bundle and security fixes ship from `release/pre-single-ui`.

## Glossary for locked MVP scenario text

Locked MVP scenarios in `mac-app.json`, `reports-matched-to-facts.json` and `model-calls-in-the-record.json` name Swift types from the first build:

| Locked text | Meaning |
|---|---|
| `The Swift app` / `native Swift Mac app` | The app |
| `TrafficLensView` | The Traffic lens |
| `RavineStore` / `TrafficConversation` / `TrafficFactParser` / `EpistemicClassifier` | The app core |
| `libravine_client` | The engine client |
