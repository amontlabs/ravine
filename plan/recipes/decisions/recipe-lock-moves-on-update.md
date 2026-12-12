# When a recipe's lock moves

## The choice

An agent's part, 12 December 2026. Your recipe says `claude = "latest"`. Three weeks later the
vendor has released six versions.

The options:

- Only on `ravine recipe update` (recommended). A computer made today holds the same versions as
  one made three weeks ago, and you review old beside new before approving. It costs remembering to
  update.
- At every build. Always current. It costs reproducible rebuilds, which is what a lock is for.
- On a schedule. It costs a trigger that is not you changing what your computers hold
  (`less-sure-less-power`).

Recommended: only on `ravine recipe update`.

## Notes

An agent's part, 12 December 2026, from `research/2026-12-11-recipes-model-a-and-tools-plan.md`.
