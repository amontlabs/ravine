# What is checked about a host before Ravine ships it

## The choice

An agent's part, 14 December 2026. You limit a fork to the "GitHub" host group, which
`named-host-groups-and-cdn-disclosure` proposes, so that it can clone and push. The group lists
`camo.githubusercontent.com`, because pages on github.com load their images through it. That host
is GitHub's image proxy: it fetches the address written in its URL and returns the bytes. Anyone
who can post a comment on GitHub gets a signed URL for an address of their own server. The fork
asks for that URL with your `.env` in the query string, and the limited list has let it reach a
host that is not on it.

A list of hosts says where a computer may connect. It does not say what each host does with a
request, and three things turn an allowed host into a way out:

| The host | An agent can then | Examples |
| --- | --- | --- |
| fetches an address the caller gives | reach every host that one can reach | `camo.githubusercontent.com`, `sum.golang.org` (fetches the module its path names) |
| lets what was sent be read back from elsewhere | carry data out, to be collected later | `gist.github.com`, a bucket anyone can read |
| runs code the caller submits | do from there what the computer may not | a CI service, a hosted notebook |

The options:

- **Every shipped host answers the three questions (recommended).** The answers are in one file
  beside the groups and presets, each with what limits it: a rule, a limit on the secret, or
  nothing. A check refuses a host with no answers, and Ravine shows them where you allow the group.
  A host that fetches any address is left out when the group works without it; `camo` is, since a
  clone and a push never load images. It costs the audit of each host Ravine ships, done again when
  a group gains a host, and answers that go stale when a service changes.
- **Ship the lists and say what a limited list covers.** `named-host-groups-and-cdn-disclosure`
  already discloses a shared CDN front. It costs the case above: the disclosure is about who else
  is served from an address, and says nothing of a host that forwards requests.
- **Ship no groups.** You list each host yourself. It costs the same holes, written by hand without
  the audit.

Recommended: every shipped host answers the three questions. `no-read-freely-preset` refuses a
setting whose name promises more than it does, and a group named "GitHub" that reaches any server
would be one.

## Notes

An agent's part, 14 December 2026.

- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) scores every host of its allowlist on these three axes in
  `docs/allowlist-egress-audit.md`. `camo` and `sum.golang.org` are from that page and were not probed
  here. The page also names `cdn.jsdelivr.net`, which serves the files of any public GitHub
  repository or npm package, so allowing it brings in content anyone can publish.
- **It covers what Ravine ships, never what you type.** A host you add yourself is yours to judge.
  An extension's hosts are shown before you enable it (`extension-manifest-and-presets`); the
  answers would be shown with them.
- **Read-back is where `uploads-to-your-places` starts.** On a host where anyone with an account
  can put data, that rule set lets an upload through only to your places. The audit names which
  shipped hosts need it.
- **Sign-in hosts.** Glovebox also refuses every write to a provider's sign-in host from inside,
  so a token exchange made in the computer fails. Ravine does not take that: `logins` says a way of
  signing in built into an agent program is never restricted, and `exchanged-tokens` handles the
  token that comes back.
