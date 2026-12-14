# A static Workshop, with proposals on GitHub

## The choice

Under `workshop-features-only-v2` the Workshop let anyone signed in with GitHub vote, comment and propose features without leaving the page. That took a GitHub App, an OAuth sign-in, a sealed session cookie and a server function at `/api/workshop/` that read and wrote the issues of `amontlabs/ravine`.

One real case: a visitor who wants to upvote the proposal in issue 12. Before, they signed in on ravine.sh, the App received a token for their account, and the server posted the 👍 for them. Now they follow the link to issue 12 on GitHub and react there.

Options:
- **Keep sign-in, votes, comments and proposals on the page.** A visitor never leaves ravine.sh, at the cost of a server to run, credentials to hold and rotate, and a surface that takes writes from the public.
- **Make the page static and send proposals, discussion and votes to GitHub (recommended).** The page is files built from `plan/`: nothing to sign in to, no cookie, no credential and no server code. A visitor needs one more click, and the page no longer shows live vote and comment counts.

polarzero chose the static page.

## What stays

What the page shows is unchanged from `workshop-features-only-v2`: the sculpture of the seven capability areas, the searchable Capabilities list, and features as Built, Building or Planned. Each feature still links to its file in `plan/` on GitHub.
