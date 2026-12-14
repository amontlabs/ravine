# Pages for an outside audit

## The choice

An agent's part, 14 December 2026. An auditor starts on Ravine. They ask three things before
reading any code: what Ravine claims, which code has to be right for each claim, and which known
attacks on agent products Ravine answers. Today the first is spread over the `properties.json`
files, the second is in nobody's file, and the third was never written.

The options:

- **Three pages, generated where they can be (recommended, for the stage of the audit).** The
  properties page is printed from the plan, with each check's `at`. The page of trusted parts has
  one row for each program and pinned version, with the account it runs as and what a defect
  breaks: a defect in the helper breaks one computer's boundary and secrets, and one in the
  recorder breaks the record. The third page is a table by hand, one row per technique of MITRE
  ATLAS and per item of OWASP's list, each answered by a property, a named gap, or "out of scope"
  with the reason. It costs the third page, which goes stale with each new version of those lists.
- **Hand the auditor the repository.** It costs paid days spent on an inventory Ravine could print.

Recommended: the three pages, built when the audit is planned and not before. The first two fall
out of files the plan already keeps.

## Notes

An agent's part, 14 December 2026.

- **Gaps are rows.** `what-ravine-cannot-see` and the "what it does not cover" notes across the
  plan go in the table as gaps. A page that lists only what holds would be the kind of claim
  `guides/writing.md` asks not to make.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) keeps `docs/security-invariants.md`, `docs/tcb-inventory.md` and
  `docs/threat-model-crosswalk.md`.
