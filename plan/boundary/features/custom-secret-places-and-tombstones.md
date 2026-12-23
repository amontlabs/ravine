# Per-secret declared swap places and revocation tombstones

## The choice

An agent's part, 8 December 2026, split out of `secrets-held-outside` after the MVP contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). One service expects a secret only in `Authorization: token <key>`, while another uses a cookie or custom header, and you never want a header-only secret swapped into `?key=`. Separately, after you delete a secret in Ravine, the real value may still be valid at the provider until you revoke it there and tell Ravine to erase its scrub tombstone.

The options:

- Add per-secret declared swap places and explicit `already-revoked` tombstone erasure after MVP (recommended). MVP swaps placeholders in the fixed standard header and query places (`Authorization`, `x-api-key`, `api-key`, `x-goog-api-key`, `?key=`). This feature adds a `places` schema to `secrets.add` (supporting custom headers, `Authorization: token`, cookies, and path segments) and exposes tombstone cleanup in the engine, CLI, and app. It costs protocol fields and UI controls for place selection and revocation confirmation.
- Keep one fixed list of swap places forever and never expose tombstone cleanup. It costs services that need cookie or path-segment credentials and leaves deleted secret digests in the Keychain indefinitely.

Recommended: build it after MVP so MVP ships with the clean fixed standard swap places without promising unbuilt per-secret places or tombstone controls.

## Update (23 December 2026)

On polarzero's word, `authorization:token` was added to the fixed MVP swap places (`managed_net.zig`) and the shipped `github` extension template so a host-held `GITHUB_TOKEN` also works with `gh pr create`. Per-secret declared places (custom headers, cookies, path segments, narrowing a secret to specific places) and revocation tombstone erasure remain in this feature.
