# What credential a computer gets for its GitHub repository

## The choice

An agent's part, 14 December 2026. You want the agent in main to push its branch of
`polarzero/app` and open a pull request. Today you paste a personal access token as a secret. A
classic token reaches every repository your account reaches, and it lasts until you delete it. The
agent never reads it, since the computer holds a placeholder, but each of its requests can use it:
on `polarzero/infra` as well as `polarzero/app`, and on `.github/workflows/deploy.yml`, where a
changed workflow runs with the repository's CI secrets.

The options:

- **A token per repository from a GitHub App (recommended).** You create the App once from a link
  Ravine prints, and install it on the repositories you choose. For each computer Ravine asks GitHub
  for an installation token limited to the one repository you named, with the permissions the App
  holds: contents, pull requests and issues, and none on workflows or settings. GitHub ends the
  token after one hour, and Ravine makes the next one itself. It costs the setup of an App for each
  account or organization, and a key on your Mac that can make tokens for every repository the App
  is installed on.
- **A fine-grained personal access token you make yourself.** GitHub limits it to the repositories
  and permissions you tick. It costs a token made by hand for each repository, which lasts up to a
  year, and which only you can revoke.
- **A classic token as a secret**, as today. It costs the case above.

Recommended: the App. The limit to one repository is then enforced by GitHub, not by a list Ravine
keeps of that host's paths.

What stays possible inside the one repository: pushing to or deleting any branch your rulesets
leave open, merging a pull request, and starting the CI that already runs on a push. Your
rulesets decide those, and Ravine says so where you give the access.

## Notes

An agent's part, 14 December 2026.

- **The repository is named outside.** The computer's `.git/config` is content the agent writes. If
  Ravine read the remote from it at each renewal, an agent would set the remote to `polarzero/infra`
  and get a token for it. Ravine may read the remote once, as a report, to propose the repository;
  what counts is the name you confirmed, kept on the Mac.
- **Why revoke a token the computer never read.** The placeholder already keeps the token out of
  the computer. The one-hour life and the revocation (`DELETE /installation/token`, one request)
  limit what a token is worth if it leaks from the Mac, or from a host that sends it back in an
  answer.
- **With the other entries.** A limit to reads (`secret-limits`) applies to this token as to any
  secret. `uploads-to-your-places` lets an upload through under "a credential Ravine holds for you":
  this token is one, and it names the place. A fork gets none unless you or a rule give it
  (`what-a-fork-is-given`).
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) gives its sessions GitHub access this way; its `docs/github-access.md` lists the
  same remaining writes. Nothing here was run against GitHub by Ravine.
