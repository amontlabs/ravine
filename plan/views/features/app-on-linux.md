# Ravine app on Linux desktop

## Scope

Browser-first Linux desktop (`ravine app`) over the loopback profile (`127.0.0.1:0`), `ravine-sheet` (`desktop/linux/`, locked RAM + `GtkIMContextSimple` + seccomp), `ravine-preview-linux` (`bwrap` or `unshare` + `fork()` PID-1 empty network namespace), and optional WebKitGTK 6.0 window gated on G6b. Requires real Linux hardware Gate G6a; if G6a fails or is `NOT RUN`, Linux grants, secrets and previews stay CLI-only and the UI and docs state so (R2).

## Protocol model

Requires upfront TLA+ model **M8 `GatewaySessionAndPairing`** archived under `research/<YYYY-MM-DD>-gateway-session-tla/` (passing `tools/tla/tlc` with no-fault progress witness covering 17th-launch dead-session reclaim, multi-tab per-tab `ui_session` reload, tab close vs worker crash `end_session`, and engine restart, plus a planted fault on the fault-free path and a 1-to-1 permanent-check mapping table per `guides/protocol-models.md`) before `started` is set or Gate 2 passes.
