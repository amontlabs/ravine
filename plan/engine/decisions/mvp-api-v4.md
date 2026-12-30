# Engine API contract at protocol v11

Replaces `mvp-api-v3`.

## Four independent version families

| Family | Previous | Protocol v11 |
|---|---|---|
| Wire protocol (`api.zig`) | 10 (reads 8–10) | 11 (`engine.sock` reads 8–11; five new origin sockets read 11 only) |
| Saved state (`core/codec.zig`) | 13 (reads 11–13) | 14 (reads 11–14; stays 12/13 when no v11 rows or `web_secrets=seal` exist) |
| Log slot (`core/codec.zig`) | 9 (reads 6–9) | 10 (reads 6–10) |
| Record line `"v"` | 1 | 1 (unchanged) |

## Key additions over v3

- **Proposals and proofs:** `approvals` group (tag 12) separates proposer, approver, executing session, approved operation and durable retry identity (`approve_content_hash`), enforcing single-use consumption, pure `basisOf` freshness and 120 s TTL.
- **Streams:** cumulative 64-bit `upto` credit watermarks (`<= 1 MiB` outstanding) across `import_stream`, `setup_recipe`, `export_stream`, `guest_port` and `signin_callback`, with zero-credit control priority.
- **Sealed secrets:** RFC 9180 Base Mode `DHKEM(P-256, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM`, padded to fixed 4,098 B (`enc` 65 B, `ct` 4,114 B), decrypted in locked wiped RAM outside `core/` and defaulting fail-closed to `web-secrets=cli-only`.
- **Phase-2 deferral:** `open_rendered` web previews have no v11 tag or capability and are deferred to v12+.
