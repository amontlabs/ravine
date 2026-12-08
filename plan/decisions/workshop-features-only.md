# Features and proposals only on the Workshop

## The choice

After dropping the `Product` / `Technical` split in `workshop-single-view`, the Workshop kept a `Checked in code` property ledger and paired every area's `built` count with an `X / Y properties checked` counter. On the live page that created confusion rather than clarity:

- Showing `3 / 34 built` next to `0 / 2 properties checked` (and `18 of 148 built · 13 checked in code` in the top bar) put two unrelated denominators side by side and made built features look untested or broken to anyone unfamiliar with Ravine's internal plan vocabulary.
- The `Checked in code` ledger listed internal test filenames (`wave3d_test.zig`, `track5_ported_test.zig`, `matcher_sim.zig`) that mean little without reading `plan/` and `engine/` first, while adding over 1,200 px of scroll on phones ahead of Community proposals.

Options:
- **Keep the `Checked in code` ledger and per-area property counters.** Keeps direct links to verification test files on the Workshop, at the cost of confusing counters and internal filenames on the public product roadmap.
- **Show only features (`Built`, `Building`, `Planned`) and community proposals on the Workshop (recommended).** Keeps one clear progress count (`X of Y built`), removes every property counter and the `Checked in code` ledger from the Workshop UI, and links to `plan/` on GitHub where engineers inspect properties, test files, and architecture decisions directly. Also replaces `workshop-property-words` cleanly.

polarzero chose to remove the `Checked in code` ledger and property counters from the Workshop.
