# Rules that count facts over totals or windows

## The choice

An agent's part, 9 December 2026. An agent loop running overnight sends 60 model requests in a
minute, starts repeated fresh conversations against an unread host, or repeats the same failing
tool call 20 times in a row. A single-request rule cannot catch the burst because each individual
request matches the allowed host and method.

The options:

- One vocabulary-blind core counter plus a declarative Runaway caps preset (recommended). Core
  sums numbers from matched facts or reading-map slots over either a running total or a monotonic
  rolling time window, weighted from the rule's data (weight 1 for plain counts), and takes
  protective actions only (`deny`, `hold`, `checkpoint`, `pause` or `alert`) under `no-detour`.
  That single mechanism powers Spend & Budgets (`budget-on-a-computer`, `budgets-on-rates`) and
  ships named caps (requests per minute, new conversations per minute on read or unread hosts,
  repeated tool calls) as a declarative rules-only preset (`declarative-extensions-need-no-computer`)
  over provider reading maps (`grammars-in-core-vocabularies-in-extensions`). It costs bounded
  window state per active counting rule in the helper and deliberately leaves out an in-flight
  concurrency gauge in core.
- Hardcode named cap kinds or an in-flight concurrency gauge in core. It costs putting domain- and
  provider-specific cap vocabularies into core (breaking `mechanism-not-use` and
  `grammars-in-core-vocabularies-in-extensions`) plus live in-flight stream tracking alongside the
  counter.
- Ask a computer-backed extension on each request instead of counting in rules. It costs
  synchronous exactness: an extension's reply is an opinion with a timeout, not a rule on facts.

Recommended: take it. One vocabulary-blind total/window counter in core serves both Spend &
Budgets and declarative runaway caps without hardcoding provider or domain cap names in core.
