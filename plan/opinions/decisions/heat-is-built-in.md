# Heat

## The choice

An agent's part, 22 November 2026. Claude Code, Codex and a second Claude Code all wrote
/work/site/package-lock.json in main today, and the map of hot files shows it as written by three
runs.

This is already settled by `hot-files`, which polarzero took: Ravine ships the map of which paths several
runs touch. The number on that map is counted from Ravine's opinions on which run wrote each path, so
it is as sure as they are. You ruled on an earlier wording of this entry, so only you can close it.

The options:

- Counted from which run wrote each path (recommended). It costs nothing new.
- A classifier of its own for heat. It costs a second judgement of the same thing, which can
  disagree with the first: the map could say three runs wrote the file while the list of who wrote
  what names two.

Recommended: counted from which run wrote each path. Taking it changes nothing; it closes a question
you already answered.

## Notes

The eighth item of the list of built-in classifiers. The record's list is
Proposed; the line's own mark is "Agreed: the map only, see 5.7" (record l.666, l.682). What
polarzero agreed is the map, not that Ravine ships a classifier for heat. The map, "Ravine ships that map"
(record l.972–973), is the taken decision `hot-files`, in the part `views`.

## Cross-fork overlap as a fact

An agent's part, 9 December 2026. Per-run heat inside one computer stays an opinion because it
rests on `which-run-did-it`. Under `computers-are-peers`, however, overlapping paths modified across
sibling forks from a shared ancestor checkpoint require no attribution guesswork: Ravine computes
them directly from each fork's `file` facts and `checkpoints.diff` against the shared ancestor, and
shows that cross-fork overlap as a fact.
