# What does a computer get when a secret is exchanged for a token

## The choice

An agent's part, 24 November 2026. A script in main holds a placeholder for a Google refresh token.
It sends it to `oauth2.googleapis.com/token`, and Ravine swaps the real one in. Google answers with
an access token that works for an hour. That answer comes back into the computer, so the agent can
read the access token and use it from anywhere for that hour. The swap protected the secret, and
the token made from it got out.

The options:

- Placeholders for the tokens too, at the endpoints Ravine knows (recommended). Ravine reads the
  answer of a known token endpoint, keeps the real tokens on your Mac, and gives the computer
  placeholders of the same shape. It refreshes them itself. It costs a description of each
  endpoint: where it is, what its fields are called, and, for a token a program decodes such as
  Azure's, a placeholder that decodes to the same claims. An endpoint Ravine does not know passes the
  token through, and the app shows that this secret is weaker.
- Exchange once on your Mac, keep the token as a secret. You, or Ravine, get the access token outside,
  and the computer only ever sees its placeholder. It costs every program that wants to run its own
  refresh, and a token that expires during a long task unless Ravine renews it.
- Let the token in. It is short-lived. It costs the hour, or whatever its life is, in which the
  agent can use it from anywhere.

Recommended: placeholders at known endpoints. It is the same reading of traffic Ravine does for the
swap, done on the answer, and Docker publishes it as a requirement for its own sandboxes.

## Notes

Agents' research of 24 November 2026, in `research/2026-11-24-secrets-not-sent-as-is/` of this
repository.

- Anthropic's Managed Agents documentation states the problem: "Substitution is outbound only…
  the returned token arrives in the sandbox unredacted". It advises making the exchange outside.
- Docker's kit specification for its sandboxes says a runtime "MUST intercept the OAuth
  `tokenEndpoint` and serve sentinel tokens, refreshing host-side".
- The first endpoints to describe: Anthropic's and OpenAI's sign-in, Google's, Microsoft's and
  GitHub's.
- This changes a token's way back, not the request. `what-ravine-changes-in-traffic` allows one
  change, the swap; this would be a second, made on a reply. It has to be named there if it is
  taken.

## Measured

An agent's part, 25 November 2026, in `research/2026-11-25-credential-brokering/` of this
repository. A prototype rewrote the answers of Google's and Microsoft's token endpoints, run
against `google-auth`, `azure-identity` and `msal` with stand-ins for the two clouds.

- It works. A Google `authorized_user` file holding a placeholder refresh token, and an Azure
  client secret held as a placeholder, both got placeholder access tokens that worked on the
  clouds' hosts. Nothing real reached the computer.
- Microsoft rotates refresh tokens: each refresh returns a new one and spends the old. With the
  answer rewritten, the computer refreshed three times with one placeholder that never changed, and
  Ravine kept each new real token.
- A challenge to the fallback, "a token from an endpoint Ravine does not know reaches the computer as
  it is". With the answer passed through, the computer's first refresh put the new real refresh
  token in its home directory, and the refresh token Ravine held was spent (HTTP 400). The computer
  then held the only live credential, valid for months, and Ravine's secret no longer worked.
  Proposed: Ravine swaps a placeholder into a `refresh_token` field only at an endpoint it knows.
  At any other host, that request is held with an ask that says the answer will reach the computer.
- Google's refresh answer carries an ID token too. It is a JWT, so its placeholder must be one:
  the real header and claims, with another signature.

## Lessons from `iron-proxy` (8 December 2026)

An agent's part, 8 December 2026, from
[`research/2026-12-08-iron-proxy-audit/README.md`](../../../research/2026-12-08-iron-proxy-audit/README.md).
`paradigmxyz/iron-proxy` (`v0.62.0`, `78b5833`) handles token endpoints with a dedicated stub
outcome (`ActionStub`, distinct from a denial in the audit record) across four OAuth grants
(`refresh_token`, `client_credentials`, `password`, and RFC 7523 `jwt_bearer`), plus extra secret
headers on the token POST (`token_endpoint_headers`) and a length-prefixed BLAKE3 digest over the
resolved credentials so the cached token source rebuilds when backing secrets rotate. Its `gcpjwt`
helper also inspects `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer` bodies to tell
access-token exchanges apart from OIDC ID-token (`target_audience`) exchanges hitting the same
`oauth2.googleapis.com/token` path.

Three pitfalls found in `iron-proxy`'s code to avoid when Ravine builds this: never tie the cached
token refresher to the first HTTP request's cancelable context (`oauth/grant.go` cancels on request
completion and breaks the first post-expiry refresh), match stubbed endpoints by exact scheme, host,
port, method and path (normalized ASCII lowercase), and keep Ravine's response scrubbing active on
every host receiving minted tokens.

## A rotated refresh token kept across a restart (14 December 2026)

An agent's part, 14 December 2026, read in `AlexanderMattTurner/agent-glovebox` (commit `da77411`);
not measured here. The answer is unchanged.

"Measured" above shows Microsoft spending the old refresh token at each refresh. Ravine then holds
the only live one, so it has to survive a restart: if the helper stops after a refresh and starts
again from the token you first entered, that token is spent (HTTP 400) and you sign in again. The
rotated token is written to the Mac's store before the answer goes back to the computer, under a
key made from a digest of the login you entered. A restart finds it under the same digest. When
you enter a new login, its digest differs, so the new login is used and the old rotated token is
dropped.
