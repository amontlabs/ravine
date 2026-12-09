# What wakes an extension, and who chooses what happens when it does not answer in time

## The choice

An agent's part, 22 November 2026. An extension you installed to deny unsafe requests is slow or
stuck, and a request from main waits for its answer. Today the decision polarzero took gives the choice to
the extension's author.

The options:

- Author's default, you can change (recommended). The extension says whether the request is refused
  or left to your rules. You see it when you install the extension, and you can change it in Ravine.
  It costs one more setting on each extension that guards requests.
- The author decides. What the extension's manifest says holds, as shown when you installed it. It
  costs your say, since you have no setting.
- Always refused. A request whose guard did not answer is refused. It lets nothing past a silent
  guard, and one slow extension can then block your agents.

Recommended: author's default, you can change. You are the one who pays for blocked work or for a
missed refusal, so the last word is yours.

This would replace `what-wakes-an-extension` and keeps the rest of it word for word. What a
precaution does with the answer "unsure" stays in `precaution-on-unsure`. The audit's finding is in
the notes of `what-wakes-an-extension`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
and `research/2026-12-01-plan-and-threat-model-audit`.
The choice of "left to the rules" when an extension does not answer in time is the author's, and a
hostile computer chooses when it happens: TLC forwarded a request no opinion was given about in four
ways. Proposed: such a wait always holds the request for you; the text and the cases are in the
notes of `classifier-wait-limit`.

A second case: the extension's own lines wake it. Its opinion, its ended command, a refused call and
a skipped wake are each a line, and with its computer stopped every wake is skipped and every skip
wakes it, for ever. The rule against it is proposed in the notes of `what-wakes-an-extension`.

## Classifier opinions and line-count cadence

An agent's part, 9 December 2026. The answer above is updated with two asynchronous wake sources
beyond the original wording of `what-wakes-an-extension`:

- **An opinion of a named classifier.** Flagged as omitted on 22 November 2026 in the notes of
  `what-wakes-an-extension` (needed for `extensions-in-sequence`, where a built-in pattern that
  answers `unsure` wakes a model-backed extension). To prevent the wake loops shown by TLC in the
  2 December 2026 audit notes, wakes on an opinion carry a fixed wake depth (an extension is never
  woken by its own lines or past the depth bound of `extensions-in-sequence`) and a per-extension
  wake-rate limit (`extension-spend`).
- **Line-count cadence on `wakes on`.** A manifest may specify waking on every Nth matching record
  line (for example, every fifth tool call or every tenth model reply) rather than on every single
  line or only on a wall-clock timer. Periodic trajectory classifiers can then sample work in
  proportion to actual activity without waking on idle computers or firing on every line.
