# How does a rule tell what a request to an API does

## The choice

An agent's part, 24 November 2026. Railway's API takes every call, a read or a delete, as
`POST /graphql/v2`. An agent sends `mutation { a: volumeDelete(volumeId: "…") }`, with an alias
and an operation name of its own choosing. AWS RDS takes `POST /` with `Action=DeleteDBInstance`
in the form body. A Git branch delete is a line of zeros inside the body of a push.

The options:

- By the operation (recommended). The set of rules for a host lists the operations of its API,
  and the boundary reads which one each request runs: the GraphQL root field after parsing, the
  AWS action, the MCP tool and its arguments, the ref updates of a push, the SQL statements. What
  it cannot read on such a host is held. It costs a parser per kind of API, and a list per host
  that has to follow the provider's changes.
- By method and path. A rule holds `DELETE` requests and named paths. It costs every case above:
  Railway, RDS, DynamoDB and Git would pass, while a Heroku dyno restart, which is a `DELETE`,
  would be held.

Recommended: by the operation. A prototype reading the operation held 220 of 226 requests that
should be held, held 1 harmless one, and decided all 74 requests captured from eleven real CLIs
right, in 0.06 ms per request at the median.

## An agent's notes

- The prototype's rules are data (`rules.json`, 17 APIs), which `rules-are-data` and
  `rule-carries-its-data` ask for. `research/2026-11-24-destructive-calls/details/detector.md`.
- The six requests it let through, and why the boundary cannot see most of them (a delete run
  from inside the provider, a force push without the commit graph, SQL whose `WHERE` matches every
  row), are listed in `research/2026-11-24-destructive-calls/README.md`.
- Holding what cannot be parsed is a rule on facts: the host and the failed parse are both seen
  (`rule-reads-only-facts`).
- It changes what "only read" means for a secret (`secret-limits`, answered): GraphQL APIs and
  AWS send reads as POST, so a list by method lets writes through or refuses reads.
- SQL sent inside HTTPS (Supabase's `/database/query`, Neon's `/sql`, Turso, Cloudflare D1)
  should use the same classifier as the Postgres proxy designed in `research/2026-11-24-gap-fixes/`.
- Extended on 25 November 2026 to every documented write of Railway, Fly.io, Vercel, Supabase and
  Cloudflare (1,085 requests, labelled by hand), then measured blind on 121 commands of their own
  CLIs: 62 of 66 writes that should be held were held, and none of 125 other requests.
  `research/2026-11-25-destructive-calls-platforms/README.md`.
- 14 of the 100 writes those CLIs sent are not in the provider's documented API. The Vercel CLI
  calls `/v10/projects/{id}/env/{id}` where the spec has `/v9`, and `/teams/{id}/members` and
  `/now/aliases/{id}` with no version. The Supabase CLI deletes storage objects through the
  project's own host, which the Management API spec does not cover. A set that lists operations
  by exact path would hold all 14 as unknown, without their sentence. A set should match the
  version segment of a path as any version.
- Staging note (2 December 2026, from `research/2026-12-02-docker-sandboxes-comparison`): Docker
  Sandboxes (`sbx policy allow network <host> --method ... --path ... --query ...`, and
  `network-policy@2` in `docker/sandbox-kit-spec`) ships Layer-7 HTTP method, path and query rules
  locally today. While method and path alone do not cover GraphQL, AWS form bodies, Git pushes or
  SQL inside POST bodies (the core reason for `operation-of-a-request`), shipping REST method, path
  and query matching as the first parser right after MVP closes the immediate per-endpoint rule gap
  while keeping the rule schema ready for GraphQL, AWS, MCP, Git and SQL parsers next.
- Path, host and SQL parser lessons (8 December 2026, from
  [`research/2026-12-08-iron-proxy-audit/README.md`](../../../research/2026-12-08-iron-proxy-audit/README.md)):
  - Before REST path and method rules ship, reject path traversal and parser-divergence forms at the
    boundary: `.` and `..` segments, `..\` (IIS/ASP.NET), `..;` and non-dot `;` path parameters
    (Tomcat/Jetty/Spring), `//` duplicate slashes, opaque request targets, non-ASCII hosts (blocking
    Unicode case-folding such as Turkish `İ` to `i`), trailing dots on hosts, and `%` IPv6 zone IDs,
    while preserving `%2F` in forwarded paths.
  - For PostgreSQL wire or HTTPS SQL classifiers: pin lexer-affecting session settings
    (`standard_conforming_strings = on`, `client_encoding = UTF8`, rejecting `SET NAMES`,
    `RESET ALL`, `DISCARD ALL`), reject `set_config`, `pg_settings` writes/views/rules,
    callback-binding DDL (`CREATE AGGREGATE`, operators, casts, FDWs, event triggers), `DO` blocks,
    opaque SQL-executing functions (`query_to_xml*`, `ts_stat`, `ts_rewrite`, `tablefunc`, `dblink*`,
    `pg_background_*`, `pg_cron`), and recursively classify SQL-standard `BEGIN ATOMIC` routine
    bodies (which `iron-proxy` `v0.62.0` missed).

## All-calls rule and unlinking from control-plane TLS (10 December 2026)

An agent's part, 10 December 2026 (from polarzero's review and design check).

- Replaced the old dependency on `control-plane-hosts-read` (and transitively `registry-traffic-read`) with the settled ground decisions `ending-the-encrypted-connection-v3`, `grammars-in-core-vocabularies-in-extensions`, and `which-rule-wins`. `destructive-calls-held` still depends on `control-plane-hosts-read` directly, and `minimum-package-age` still depends on `registry-traffic-read` directly.
- Modeled "All calls" on a host or Mac service as one allow rule naming only the host — mirroring open vs limited one level down with no new mode. Under an allowlist preset (such as Local Model), unlisted or unreadable operations are denied by default; under a guard rule set (such as destructive calls held), the set carries an explicit rule holding any request outside its listed operations. Dropped the duplicate `secret-limits` sentence (already covered by `secret-limits`).
- polarzero confirmed taking `operation-of-a-request` with this revised text on 10 December 2026.
