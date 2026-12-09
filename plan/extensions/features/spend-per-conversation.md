# Spend

## The choice

An agent's part, 22 November 2026. Today in main one conversation cost 12.30 dollars and two others
4.10 and 0.80, so main spent 17.20 in all.

The options:

- Build it (recommended). You see what each conversation and each computer spent. It costs a price
  list for each model, which Ravine keeps up to date, and a model it has no price for shows as
  unknown.
- Leave it out. You see spend only on the provider's own page, for your whole account. It costs
  spend per computer and per conversation, and the budgets that are built on it.

Recommended: build it. Budgets need it, and it tells you which work your money goes to.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

Spend per computer comes from `network-place`, a decision of What you see, not from a decision of this part. No decision says where prices come from.

An agent's note, 25 November 2026: where prices come from is now asked by the open decision
`where-prices-come-from`, with the options measured in `research/2026-11-25-model-prices`.

## Spend over a receipt span

An agent's part, 9 December 2026. Beyond per-conversation and per-computer totals, the spend
extension can also project and export spend over any causal receipt span (from an ancestor
checkpoint to a descendant checkpoint), both in its panel and in `ravine` JSON output. Presenting
that spend projection alongside core receipt diffs and check outcomes pairs spend with verified
output without putting productivity scoring in Ravine's core (`mechanism-not-use`).
