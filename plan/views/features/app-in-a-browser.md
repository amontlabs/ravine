# Ravine app in a browser over a self-hosted gateway

## Scope

Off-by-default self-hosted HTTPS `ravine-gateway` (`supervisor`, `front`, `ui`, `seal`, `preview`), dedicated `ui/seal/` package (`MANIFEST-SEAL.sha256`, WebAuthn ES256 `UV=1`, RFC 9180 P-256/AES-256-GCM HPKE, fail-closed `web-secrets=cli-only` default), restricted per-role SSH key provisioning (`ravine gateway setup-server`), and Safari-ITP-safe Phase-1 `.open`-mode web previews. The `seal` worker, Seal TLS key and `ui/seal/` bundle live inside Domain 3 and are never overclaimed as untrusted.

## Protocol model

Requires two upfront TLA+ models passing `tools/tla/tlc` (each with a no-fault progress witness, a planted fault on the fault-free path, and a 1-to-1 permanent-check mapping table per `guides/protocol-models.md`) archived under dated `research/` folders before `started` is set or Gate 2 passes:

- **M7 `GatewayAuthAndSeal` + `GatewayFlow`** (`research/<YYYY-MM-DD>-gateway-tla/`): freshly run against the reconciled five-process gateway and Domain-3 Seal architecture covering all ten guards (`BindAction`, `OneUse`, `HistFence`, `CheckRev`, `CheckKey`, `ConfirmerFetches`, `SendConfirm`, `UseCredit`, `CtlFirst`, `Resync`).
- **M8 `GatewaySessionAndPairing`** (`research/<YYYY-MM-DD>-gateway-session-tla/`): split enrollment, `WebAuth` login/resume/`web_signout`, same-turn revocation, preview tickets and worker restarts.
