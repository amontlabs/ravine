# Who can call the engine

Replaces `who-can-call-the-engine-v2`.

## Six control sockets, seven origins

| Socket | Origin | Protocol | Role |
|---|---|---|---|
| `run/engine.sock` | `host_cli` (1) | v8–v11 | Local CLI and user-SSH host commands |
| guest socket | `computer` (2) | refused unread | Inside a computer (never reaches control handlers) |
| `run/ui.sock` | `desktop_ui` (3) | v11 | Desktop UI shell and loopback desktop `ui` worker (zero grant or secret authority) |
| `run/confirm.sock` | `confirm` (4) | v11 | Native OS grant/secret sheets and preview key fetch (`pair_token` paired 1-to-1) |
| `run/web.sock` | `web` (5) | v11 | Sandboxed gateway `ui` worker (requires `WebAuth` before any call or read) |
| `run/seal.sock` | `seal` (6) | v11 | Dedicated Seal confirmation and HPKE secret origin (`WebAuthn` UV=1) |
| `run/preview.sock` | `preview` (7) | v11 | Sandboxed gateway `preview` worker (`.open`-mode preview resolution and streams only) |

`run/record.sock` remains independent for helper record lines. Every control socket runs `engine/src/io/peer_auth.zig` unchanged, uses mode `0600`, and isolates connection, session, follower, stream, proposal and queued-byte shares so no remote or UI origin can starve `host_cli`.
