# What does purge offer

## The choice

An agent's part, 9 December 2026. Your Mac is down to 20 GB free. Inside `main`, six copies of
`target/` take 78 GB (what a rebuild brings back), and nine idle repository checkouts whose runs
ended days ago take 31 GB (shown in `disk-place`'s sketch with a `[purge]` action). Under
`purge-offer` and the `"Nothing is needed"` row for **A pull** in `what-would-bring-it-back.md`,
Purge can offer only the 78 GB of build output and leaves the 31 GB of pushed idle checkouts for
you to inspect and remove by hand.

The options:

- Offer two separate user-confirmed groups, biggest first: rebuildable paths first, then idle paths
  with no live run that `how-a-path-comes-back` marks as what a pull brings back, shown explicitly
  as an opinion and offered only when boundary push facts agree and nothing under the path is
  marked `only here` (recommended). This reverses the `"Nothing is needed"` row for `a pull` in
  `what-would-bring-it-back.md` and aligns Purge with `disk-place.md`. Zero Git or worktree
  vocabulary enters Ravine's core: repository inspection stays inside `how-a-path-comes-back`,
  which must parse repository state as data or inside an isolated computer and never run host `git`
  on an untrusted guest `.git` directory. Requiring both boundary push-fact agreement and zero
  `only here` files under the path keeps an untracked `.env`, unpushed commit or edited instruction
  file inside a pushed checkout out of Purge. It costs showing a second, opinion-marked group and
  requiring `how-a-path-comes-back` before Purge ships.
- Keep `purge-offer` limited strictly to what a rebuild brings back. It avoids acting on any
  opinion in Purge, at the cost of leaving idle pushed checkouts piling up on disk and leaving
  `disk-place.md`'s `[purge]` row unsupported.
- Offer every path marked `a pull` without requiring boundary push-fact agreement or zero
  `only here` files under the path. Because code inside the computer can edit `.git` metadata and
  create untracked secrets, a spoofed remote ref or an untracked `.env` inside a pushed checkout
  could cause permanent data loss.

Recommended: offer both groups separately, biggest first, with explicit opinion disclosure,
boundary push-fact agreement, zero `only here` descendants and your confirmation before deleting
anything.
