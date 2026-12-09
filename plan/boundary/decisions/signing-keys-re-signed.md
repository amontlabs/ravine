# How does a computer use a key that signs each request

## The choice

An agent's part, 24 November 2026. An agent in main notarizes your Mac app with `notarytool`, and
uploads an iPhone build to TestFlight. Both read your App Store Connect key, a `.p8` file, and
sign a token with it inside the computer. The key itself is never sent, so the placeholder of
`secret-placeholder` cannot be swapped in: it is answered there as to find out.

The options:

- A placeholder key, re-signed at the boundary (recommended). The computer holds a key of the same
  kind that Ravine made, with a placeholder key id. The tools sign with it as usual. The boundary,
  which already ends the encrypted connection to the hosts that get a secret, checks that the
  placeholder signed the token, that it is for App Store Connect and lives no more than 20 minutes,
  and signs the same claims again with your real key. On a `GET`, it adds Apple's `scope` claim
  for that one request. It costs a re-signer for each kind of key. And while the computer runs, an
  agent can still make any call the key's role allows, as with any swapped secret: give it a key
  whose role is no wider than the work.
- The real key in the computer. It costs the key: an agent can copy it, and with an Admin key
  revoke your certificates or add users from anywhere.
- These tools run on your Mac. It costs the agent's work: it stops at every release step.

Recommended: a placeholder key, re-signed at the boundary. Codex's network proxy already does this
for AWS request signatures, so it is a known practice, and it covers every tool that talks to App
Store Connect at once.

## Notes

An agent's research, 24 November 2026: `research/2026-11-24-mac-and-ios-developers/README.md`, section "App Store Connect,
TestFlight and notarization". The prototype in that folder, `prototype/asc_resign.py`, ran on
Linux: a tool's token through the boundary was accepted by a fake App Store Connect that trusts only
the real key, and the placeholder token sent straight to it, to another host, with a key of the
agent's own, with a lifetime of a day or for another audience was refused. It has no TLS; the
kit's test 21 covers the computer's trust of Ravine's certificate. Mac test 28 would run the real
tools through it with a real key kept on the Mac.

## Settled in the consolidation (27 November 2026)

An agent's part, 27 November 2026. The answer said that a request signed with the placeholder to
any other host is refused, as the prototype does. It now says the request is forwarded as it is and
recorded, as `secret-placeholder` says of a placeholder value: the placeholder key is worth nothing
anywhere else, so sending it harms nothing. The other option is to refuse it by default, which
closes nothing more and makes Ravine refuse a request by itself. A rule can still refuse it.

## Lessons from `iron-proxy` (8 December 2026)

An agent's part, 8 December 2026, from
[`research/2026-12-08-iron-proxy-audit/README.md`](../../../research/2026-12-08-iron-proxy-audit/README.md).
`paradigmxyz/iron-proxy` (`v0.62.0`, `78b5833`) adds two concrete patterns that fit
`mechanism-not-use` alongside App Store Connect and AWS SigV4:

- **One declarative HMAC signer (`hmac_sign`).** Parameterizing algorithm (`sha256`, `sha512`,
  `sha1`), key encoding (`raw`, `base64`, `hex`), output encoding (`base64`, `hex`), timestamp
  format, message template and ordered output headers covers custom HMAC APIs and exchanges without
  per-vendor code in the core.
- **Intact-body signing checks and AWS scope gates (`aws_auth`).** Both `hmac_sign` and `aws_auth`
  refuse truncated bodies (`413`) and chunked bodies (`400`, unless opted in) at the boundary rather
  than forwarding requests that fail upstream with opaque signature-mismatch errors. `aws_auth`
  extracts `(region, service)` from the inbound placeholder `Credential=` scope, enforces
  `allowed_regions` and `allowed_services`, supports `unsigned_payload` for streaming uploads, and
  validates region strings against `^[a-z]+(-[a-z0-9]+)+-[0-9]+$` so configuration cannot pivot AWS
  SDK endpoints.

Pitfalls in `iron-proxy` to avoid: sign the raw wire path (`RawPath`) rather than the decoded path,
strip query `X-Amz-*` parameters when re-signing presigned URLs, and verify the inbound placeholder
signature as this entry already specifies.

## Alignment with explicit per-host reading and shared placeholders (9 December 2026)

An agent's part, 9 December 2026. Updated `needs` to `secret-placeholder-v2` and
`ending-the-encrypted-connection-v3`: the boundary ends the encrypted connection only on hosts
explicitly marked read when you attach the signing key and confirm its allowed hosts (off by default
elsewhere), and a placeholder signature sent to any other host passes unchanged and is recorded.
