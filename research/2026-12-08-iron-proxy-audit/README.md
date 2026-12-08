# `paradigmxyz/iron-proxy` audit (8 December 2026)

An agent's technical audit, 8 December 2026. This report reads `paradigmxyz/iron-proxy` at `v0.62.0` (`78b58333cf22904d05fcd6e657aa6c0fe6c187ce`, 19,610 non-test lines of Go) against Ravine's built boundary ([`engine/src/helper/boundary/`](../../engine/src/helper/boundary/boundary.zig), [`vm/gvproxy/`](../../vm/gvproxy/README.md)) and [`plan/`](../../plan/README.md). It records what `iron-proxy` implements, where Ravine's boundary already enforces stronger properties, which mechanisms are worth borrowing, which defects in `iron-proxy` must not be copied, and which plan notes and boundary hardening items follow from the audit.

Nothing here is a decision. Plan entries changed only by agent notes, listed at the end.

## What `iron-proxy` is

`iron-proxy` is a single-binary Go MITM egress proxy with a built-in UDP DNS server (`miekg/dns`), optional explicit `CONNECT`/SOCKS5 tunnel listener, optional PostgreSQL MITM listener (`pgproto3` + `libpg_query`), optional SSH credential listener (`x/crypto/ssh`), MCP Streamable HTTP policy/gateway, and an ordered request/response transform pipeline (`allowlist`, `secrets`, `aws_auth`, `gcp_auth`, `gcp_id_token`, `oauth_token`, `hmac_sign`, `header_allowlist`, `body_capture`, `annotate`, `judge`, `grpc`), plus a synchronous external response-retry mechanism (`responseretry`) and multi-tenant per-tunnel config caching (`tenancy`).

Traffic reaches it via DNS redirection (returning `proxy_ip` for non-passthrough names), optional container `nftables`/TPROXY, or `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`.

## Where Ravine's built boundary differs structurally

1. **Enforced network edge outside the VM.** Ravine routes every guest TCP connection out of a patched `gvproxy` (`-sealed`, `fd://` datagram pair, PROXY protocol v2 handoff) into a per-computer Zig helper. Outbound sockets bind to the Mac's default-route interface (`IP_BOUND_IF`/`IPV6_BOUND_IF`, failing closed when the default route is a tunnel), block all IANA non-public ranges plus the Mac's own interface prefixes (`HostAddrs`), strip `HTTPS`/`SVCB` records (ECH) at DNS, and pin limited-mode connections to `(ip, sni)` entries delivered by Ravine's resolver. `iron-proxy`'s DNS is UDP-only and IPv4-only with no passthrough lookup timeout, relies on container `nftables` to prevent raw-IP bypasses, and omits `0.0.0.0/8`, `::/128`, link-local, and non-IMDS cloud metadata ranges from `DefaultDenyCIDRs`.
2. **Response secret scrubbing.** Ravine scans every server byte returned on a secret-bearing host (interim `1xx`, `101`, headers, trailers, uncompressed bodies, WebSocket frames, and `gzip`/`deflate`/`br`/`zstd` replies with RFC 8878 zstd block gating) across raw, 3-alignment base64/base64url, 12-byte sliding runs, hex, and 1–2 nested reader decodings, plus a final scrub on every record line. `iron-proxy` has no response secret redaction: `TransformResponse` is a no-op across all six credential transforms (`secrets`, `aws_auth`, `gcp_auth`, `gcp_id_token`, `oauth_token`, `hmac_sign`).
3. **Policy-epoch revocation and memory wiping.** Ravine numbers each computer's network setting and attached secrets as one monotonic epoch (`policy.Registry`), cuts sockets of disallowed connections, waits until every cut connection exits, and `secureZero`s detached secret values before acknowledging the narrowing. `iron-proxy` keeps secrets in Go `string` values, leaves active WebSocket, SSE, and PostgreSQL sessions alive across revocation/expiry, and closes replaced pipelines (`PipelineHolder.Store`) without waiting for in-flight requests.
4. **Deterministic core and isolated extensions.** Ravine keeps policy data-driven (`rules-are-data`), separates facts from reports and opinions (`less-sure-less-power`), and runs classifiers in isolated extension computers limited to protective precautions (`precaution-grants-nothing`). `iron-proxy` runs an inline blocking LLM `judge` transform with a `fallback: skip` option and exposes a plaintext-by-default gRPC plugin ABI in the proxy request path.

## Mechanisms worth borrowing

### 1. Immediate boundary hardening in `engine/src/helper/boundary/`

Reading `iron-proxy`'s security fixes beside Ravine's built Zig boundary surfaced five small fixes to make now and one rule to enforce before L7 path rules ship:

- **Bounded leaf-certificate cache (`relay.zig`).** `iron-proxy` caps its leaf cache (`CertCacheSize: 1000`) and checks wall-clock `NotAfter` because monotonic timers pause during host sleep (`internal/certcache/cache.go:71-78`). Ravine already checks wall-clock `nowMs()` and rotates 7 days early, but `Shared.leaves` is an unbounded `ArrayList` that retains rotated DERs until helper exit (`engine/src/helper/boundary/relay.zig:385, 465-487`).
- **Monotonic handshake deadlines (`relay.zig`).** `iron-proxy` bounds tunnel peeks and handshakes (`#335`, `internal/proxy/tunnel.go:31, 468`). Ravine's `readConnect` and ClientHello peek use wall-clock `net.nowMs()` (`relay.zig:532, 757`), and `readHandoff` bounds each `read` individually rather than the whole PROXY v2 header; all three should share a monotonic deadline (`net.monotonicMs()`), matching `dns.zig:689`.
- **Strict WebSocket upgrade matching (`http1.zig`, `relay.zig`).** `iron-proxy` parses `Connection` as comma-separated RFC 7230 tokens requiring exact `upgrade` alongside `Upgrade: websocket` and checks the upstream `101` response tokens before switching to frame relay (`internal/proxy/proxy.go:759-775, 913-918`). Ravine's `http1.zig:254-255` set `upgrade_websocket` on `Upgrade: websocket` alone without checking `GET` or the `Connection: upgrade` token.
- **Separate request-head, response-header, and idle timeouts (`relay.zig`).** `iron-proxy` separates a short inbound header read timeout from a longer configurable upstream response-header timeout (useful for slow model compaction calls, `iron-proxy.example.yaml:35-39`). Ravine used one 120 s `idle_ms` across request head, upstream wait, and streaming (`relay.zig:40`).
- **No silent drops on oversize record lines (`record.zig`).** `record.zig:45-49` dropped any line over 8,192 bytes when `std.fmt.bufPrint` returned `NoSpaceLeft`. Oversize lines should fall back to a heap buffer or bounded truncation (still scrubbed by `escaped.redactAll`) rather than disappearing silently.
- **Path and host canonicalization before L7 rules (`operation-of-a-request`).** `iron-proxy` rejects `.` / `..`, `..\` (IIS/ASP.NET), and `..;` (Tomcat/Jetty/Spring) segments (`internal/proxy/proxy.go:1126-1135`), opaque request targets, non-ASCII hosts (blocking Unicode case-fold collisions such as Turkish `İ` to `i`), and `%` IPv6 zone IDs (`internal/hostmatch/hostmatch.go:69-106`), while preserving raw `%2F` in `RawPath` (`proxy.go:540-553`). Ravine should also reject or normalize `//` double slashes, trailing dots, and non-dot `;` path parameters before REST path rules ship (all three slip past `iron-proxy` today).

### 2. Protocol-neutral synchronous external response-retry (`responseretry`)

`internal/responseretry/handler.go` and `internal/proxy/proxy.go:577-668` implement a single-replay synchronous authorization and completion check for selected status codes (such as `402 Payment Required`):

- `Decide` receives only request metadata and response headers (no request or response bodies) plus a `replayable` flag, and returns validated replay headers and an `attempt_id`.
- Requests that are oversized, chunked (`Content-Length < 0`), WebSocket upgrades, or gRPC pass through with `replayable: false`; if the handler tries to authorize replay on one, the proxy refuses and returns the original response.
- The proxy replays the immutable request at most once, blocking 11 framing/routing/hop-by-hop headers (`Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Upgrade`, `Proxy-*`, `Te`, `Trailer`) and duplicate canonical keys.
- `Complete` runs under a detached timeout (`context.WithoutCancel`, 10 s) so settlement reporting (`Payment-Receipt` or `transport_error`) completes even if the client disconnects.
- The handler's own HTTP client disables redirects (`http.ErrUseLastResponse`), pins requests to exact configured `POST` endpoints, enforces loopback-only dialing for loopback endpoints, and restricts private-CIDR allow exceptions to RFC 1918/ULA while rejecting cloud metadata ranges.

This fits `mechanism-not-use` for `blockchain-keys` and `transaction-guard` (x402 `402 PAYMENT-REQUIRED` + `Payment-Receipt` + uncertain-settlement reconciliation) without putting chain or payment logic in Ravine's core. When adapted to Ravine: never pass post-swap query/path secrets or unredacted response headers to `Decide`, re-sign if request signing is active, record the retry attempt and outcome as facts (`no-silent-change-to-traffic`), and gate auto-pay strictly on deterministic rules or user approval (`less-sure-less-power`).

### 3. OAuth and cloud token-endpoint stubbing (`gcp_auth`, `gcp_id_token`, `oauth_token`)

- **First-class `ActionStub` outcome** (`internal/transform/transform.go:15-35`) short-circuits `oauth2.googleapis.com/token`, metadata `/token` and `/identity?audience=...`, and configured OAuth `token_endpoint`s with synthetic JSON/JWT tokens (matching requested `aud` and `exp`) so unmodified cloud and OAuth SDKs complete their token dance cleanly while real tokens remain on the host.
- **`gcpjwt` disambiguator** (`internal/transform/gcpjwt/gcpjwt.go`) inspects `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer` payloads to distinguish access-token exchanges from OIDC ID-token (`target_audience`) exchanges hitting the same `oauth2.googleapis.com/token` endpoint.
- **Four OAuth grants plus `token_endpoint_headers` and BLAKE3 credential fingerprinting** (`internal/transform/oauth/`): covers `refresh_token`, `client_credentials`, `password`, and RFC 7523 `jwt_bearer`, injects extra secret headers on token POSTs, supports `x-serverless-authorization` for Cloud Run, and detects rotated backing secrets via a length-prefixed BLAKE3 digest.
- **Pitfall to avoid:** `iron-proxy` passes the first HTTP request's `r.Context()` into the cached `oauth2.TokenSource` (`oauth/grant.go:63-73`, `gcpauth.go:179`, `gcpidtoken.go:175`), so the first token refresh after expiry fails permanently with `context.Canceled`. Cached token refresh must use a detached process/helper context with its own timeout, require explicit host rules, and match stub endpoints by exact `(scheme, host, port, method, path)`.

### 4. Generic declarative `hmac_sign` and `aws_auth` SigV4 re-signing

- **`hmac_sign`** (`internal/transform/hmacsign/hmacsign.go`) parameterizes HMAC request signing by `algorithm` (`sha256`/`sha512`/`sha1`), `key_encoding` (`raw`/`base64`/`hex`), `output_encoding` (`base64`/`hex`), `timestamp.format`, message template, and ordered headers. One declarative mechanism covers exchanges and custom HMAC APIs without vendor-specific core code.
- **Intact-body signing contract** (`hmacsign.go:289-341`, `awsauth.go:379-432`): rejects truncated bodies (`413`) and chunked bodies (`400` unless opted in) at the boundary rather than forwarding requests that fail upstream with opaque signature-mismatch errors, and supports `unsigned_payload: true` on `aws_auth` for streaming uploads.
- **`aws_auth` scope gates and region validation** (`awsauth.go:248-267`, `region.go:12-22`): parses `(region, service)` from the inbound placeholder SigV4 `Credential=` scope, enforces `allowed_regions` and `allowed_services`, and validates region strings against `^[a-z]+(-[a-z0-9]+)+-[0-9]+$` so config values cannot pivot AWS SDK endpoints.
- **Fixes for Ravine:** sign raw wire path (`RawPath`), verify the inbound placeholder signature (`signing-keys-re-signed`), and strip query `X-Amz-*` params before re-signing presigned URLs.

### 5. Secret-store caching and composition (`secrets/resolver.go`)

- **Separate `ttl` and `failure_ttl`** (`resolver.go:50-90, 397-460`) so transient store errors never pin a long success TTL, paired with serving stale values plus `ttl/2` backoff on refresh failure after first load.
- **Detached fetch context (`WithoutCancel` + 30 s)** so one canceled client request does not poison the failure cache (in Ravine, allow waiting callers to cancel their own wait rather than holding one mutex across the fetch).
- **Composable `json_key` extractor** across every secret source (including Ravine's planned host command resolver) to pull discrete fields from JSON secrets.
- **Compile-time `require_tls` rule split** (`internal/hostmatch/rule.go:56-75`): if Ravine ever supports plain HTTP alongside HTTPS, disallow `require_tls` on policy rules (where non-match skips enforcement) and allow it only on credential rules (where non-match prevents cleartext credential injection).

### 6. HTTP/2 and gRPC MITM with trailer forwarding

`internal/proxy/proxy.go:155-162, 807-819, 1036-1054, 1097, 1147-1153` negotiates `["h2", "http/1.1"]`, sets `ForceAttemptHTTP2: true` on the guarded dialer, preserves `TE: trailers`, and forwards HTTP/2 response trailers (such as `grpc-status`) to HTTP/1.1 clients by dropping `Content-Length` and announcing `Trailer` names. Ravine's boundary currently forces `http/1.1` ALPN on ended hosts, which blocks `h2`-only gRPC clients (Google Cloud APIs, OTel).

### 7. MCP Streamable HTTP inspection and gateway hardening (`internal/mcp/`, `internal/mcpgateway/`)

- Inspect every `POST` regardless of `Content-Type` (`intercept.go:50-57`).
- Reject duplicate and Unicode-folded object keys at every nesting depth before decoding (`#330`, `jsonrpc.go:74-153`, catching `method` vs `METHOD` and `params` vs `param\u017f`).
- Preserve exact integer precision (`int64`/`uint64`, refusing `float64` comparison above `2^53`; `#335`, `argmatch.go:132-222`; in Ravine, support arbitrary-precision decimals/bigints too for uint256/wei amounts).
- Track `tools/list` request IDs so `result.tools` filtering never alters a `tools/call` result that happens to contain a `tools` array (`intercept.go:113-114, 246`), stream SSE filtering per event while passing heartbeats verbatim (`sse.go`), return synthetic JSON-RPC error envelopes matching single or batch IDs, and pin `mcpgateway` upstream paths so clients cannot path-pivot.
- **Avoid `iron-proxy`'s MCP bugs:** evaluate MCP policy *before* secret injection (or scrub audit args), decode/refuse compressed `tools/list` replies rather than failing open, handle JSON-RPC batches over SSE, correlate `tools/list` IDs across `GET` SSE streams by session, reject `null` and chunked oversize bodies, and cover `resources/*` and `prompts/*`.

### 8. SSH credential proxy (`internal/sshproxy/`, challenge on `ssh-keys`)

`internal/sshproxy/server.go` (461 LOC on stock `x/crypto/ssh`) demonstrates a small terminating SSH credential proxy with:
- proof-of-possession before authorization or upstream dial (`VerifiedPublicKeyCallback` vs unsigned `PublicKeyCallback`);
- 5 s renewable leases, hard expiry timer, and fail-closed disconnect if any non-expiry grant field changes;
- strict host-key pinning excluding SHA-1 `ssh-rsa` (forcing `rsa-sha2-512`/`rsa-sha2-256`);
- channel/request allowlisting (`session` only; `exec`, `subsystem: sftp`, and `signal`; refusing `shell`, `pty-req`, and all port/agent/X11 forwarding);
- `#332` `replying` mutex spanning `up.SendRequest` through `req.Reply(ok, nil)` so fast-exiting commands cannot close the downstream channel before OpenSSH receives the `exec` reply;
- bidirectional `keepalive@openssh.com` probes (15 s × 3).

This warrants revisiting the open `ssh-keys` decision: `SSH_AUTH_SOCK` + `session-bind@openssh.com` leaves an opaque tunnel where `-L`/`-R` port forwarding is mitigated only by a timing heuristic and `exec` commands are unseen, whereas a small terminating proxy for non-Git SSH hosts gives deterministic forwarding refusal and per-command facts in the record.

### 9. PostgreSQL wire-protocol hardening lessons (post-MVP database secrets)

`internal/postgres/` (`#265`–`#326`) catalogs concrete PostgreSQL escape vectors relevant whenever Ravine adds post-MVP database brokering:
- Pin lexer-affecting GUCs (`standard_conforming_strings = on`, `client_encoding = UTF8`, blocking `SET NAMES`, `RESET ALL`, `DISCARD ALL`) so proxy parser and upstream server cannot disagree on string literals.
- Drop client `StartupMessage` parameters (such as `options: -c role=...`) and verify the routed database matches the upstream DSN database.
- Block legacy OID `FunctionCall`, `set_config` (any schema), writes/views/rules over `pg_settings`, callback-binding DDL (`CREATE AGGREGATE`, operators, base types, casts, FDWs, event triggers), `DO` blocks, opaque SQL-executing functions (`query_to_xml*`, `ts_stat`, `ts_rewrite`, `tablefunc`, `dblink*`, `pg_background_*`, `pg_cron`), and unparseable SQL (fail closed).
- **Avoid `iron-proxy`'s Postgres bugs:** recurse `classifyStmt` into SQL-standard `BEGIN ATOMIC` routine bodies (in `sql.go:185-235`, `CREATE FUNCTION ... LANGUAGE sql BEGIN ATOMIC DO $$ ... $$; END;` bypasses `OpDoBlock`), cap LRU cache key length (`sql.go:111-130` allows 1024 × 16 MiB = 16 GiB RAM DoS), wire `egress.isDeniedIp` on upstream DB dials, fix Extended Query `skipExtended` pipelining desyncs (`session.go:379-422`), and cut existing sessions on policy revocation.

## What not to borrow

- **DNS-fake-IP routing and in-guest `nftables`** — Ravine's VM + patched `gvproxy` is stronger and requires no guest firewall privileges.
- **Inline blocking LLM `judge` with `fallback: skip`** — conflicts with `less-sure-less-power`, `precaution-grants-nothing`, and `classifier-wait-limit`, and `iron-proxy`'s breaker can be tripped by 5 client-aborted requests (`judge/transform.go:181-223`).
- **Unconditional `header_allowlist`, arbitrary request-body secret swapping (`match_body`), and silent body truncation (`BufferedBody`)** — conflict with `secret-swap-keeps-the-request`, `secret-placeholder-v2`, `no-silent-change-to-traffic`, and prompt-cache preservation.
- **External gRPC transform plugins in the proxy data path** — conflicts with `rules-are-data` and `extension-code-in-its-own-computer`.

## Verified defects in `iron-proxy` (`v0.62.0`, `78b5833`)

These were verified directly in source code as pitfalls not to carry into Ravine:

1. **Zero response secret redaction** across all six credential transforms (`secrets.go:441`, `awsauth.go:306`, `gcpauth.go:216`, `gcpidtoken.go:217`, `oauth.go:438`, `hmacsign.go:278`).
2. **PostgreSQL `BEGIN ATOMIC` AST bypass** (`internal/postgres/sql.go:185-235`): `DoStmt` and `CreateFunctionStmt` are checked only at top level, not inside `SqlBody`.
3. **First-request `ctx` captured forever in cached `TokenSource`** (`oauth/grant.go:63-73`, `gcpauth.go:179`, `gcpidtoken.go:175`), breaking the first post-expiry refresh with `context.Canceled`.
4. **LLM judge circuit-breaker poisoning** (`judge/transform.go:181-223`): client disconnects and premature body EOF count as provider failures.
5. **Audit/OTEL secret leaks**: MCP `arguments` logged after `secrets` body swap (`proxy.go:451-485`, `mcp/intercept.go:103`); query/path secrets embedded in Go `*url.Error` on upstream errors (`proxy.go:605`).
6. **Three MCP `tools/list` filter bypasses**: gzip responses fail open (`mcp/intercept.go:207-209`), SSE JSON-RPC batches fail open (`intercept.go:371-377`), and `GET` SSE streams have empty per-request `toolsListIDs`.
7. **`dnsguard` gaps**: `0.0.0.0/8` and `::/128` missing from `DefaultDenyCIDRs` (`dnsguard.go:16-34`); Postgres `dialUpstream` never wires `dnsguard` (`postgres/session.go:204-224`).
8. **`BufferedBody` silent truncation and `copyHeaders` casing loss**: `body.go:69-74` discards unread bytes past 1 MiB and rewrites `ContentLength` (contradicting the README); `proxy.go:566, 1140` calls `dst.Add`, erasing `internal/headers` wire casing.
9. **Concurrency, DoS, and lifecycle defects**: global mutex across pre-auth leaf cert minting (`certcache/cache.go:66-87`), zero `ReadHeaderTimeout`/`IdleTimeout` on `:80`/`:443`, 16 GiB Postgres `classifyCache` (`sql.go:111-130`), `oneConnListener.closeDone()` double-close race (`tunnel.go:588-594`), `PipelineHolder.Store` closing active gRPC conns (`holder.go:28-33`), SOCKS5 dropping buffered pipelined bytes (`tunnel.go:322`), `controlplane` re-attaching bearer tokens across redirects (`controlplane/auth.go:15`), `otelShutdown` running before `Proxy.Shutdown` (`main.go:389-414`).

## What this changes in the plan

Agent notes added (`Agent, 8 December 2026`), with no changes to entry answers or verdicts:

| Entry id | Note added |
|---|---|
| `exchanged-tokens` | `iron-proxy`'s `ActionStub` + `gcpjwt` disambiguation + 4 OAuth grants + BLAKE3 credential rotation digest, and the detached-context refresh bug to avoid |
| `cloud-credentials` | `gcp_auth`/`gcp_id_token` metadata + OAuth endpoint stubbing, `x-serverless-authorization`, and HTTP/2 + trailer forwarding for gRPC |
| `signing-keys-re-signed` | Generic declarative `hmac_sign`, intact-body signing checks (`413`/`400`), `aws_auth` scope gates (`allowed_regions`/`allowed_services`, `unsigned_payload`), and `ValidateAWSRegion` |
| `secret-from-a-store` | Separate `ttl` vs `failure_ttl`, stale-on-refresh-error backoff, detached fetch context, and composable `json_key` field extraction |
| `mcp-channel` | Inspect every `POST` regardless of `Content-Type`, recursive Unicode-folded duplicate-key rejection, exact integer matching, ID-correlated SSE `tools/list` filtering, fixed upstream path pinning, and the compression/SSE-batch/secret-audit pitfalls |
| `ssh-keys` | Challenge weighing a small terminating `exec` + `sftp` SSH credential proxy (proof-of-possession, immutable renewable leases, RSA SHA-1 exclusion, `#332` close-order lock, channel allowlisting) against the boundary agent's timing heuristic |
| `operation-of-a-request` | Path/host canonicalization required before REST path rules (`..`, `..;`, `..\`, `//`, trailing dots, non-ASCII, `%` zone IDs) and PostgreSQL lexer-GUC + AST escape lessons |
| `blockchain-keys` | Protocol-neutral synchronous external response-retry (`responseretry`) as a boundary mechanism paired with the wallet computer for HTTP 402 flows |
| `transaction-guard` | Two-phase `Decide`/`Complete` response-retry contract (body-less metadata, `replayable` gate, forbidden framing headers, detached `Payment-Receipt`/`transport_error` completion) for x402 uncertain settlements |

## What was not verified

- Every finding on `paradigmxyz/iron-proxy` comes from a static line-by-line read of commit `78b58333cf22904d05fcd6e657aa6c0fe6c187ce` on 8 December 2026.
- `iron-proxy`'s Go test suite was not run, and none of the defects listed for `iron-proxy` were executed as live proof-of-concept exploits.
