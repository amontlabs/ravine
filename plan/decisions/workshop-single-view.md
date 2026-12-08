# Single view on the Workshop

## The choice

The two-view layout (`Product` and `Technical`) split the Workshop across a second sticky tab bar, a 573-item Decisions accordion, and two proposal types (`workshop:suggestion` and `workshop:technical`). In practice it fell into an awkward middle ground: too heavy for a visitor trying to grasp Ravine's features and progress at a glance, while anyone technical enough to inspect internal design decisions reads `plan/` on GitHub or asks an agent with access to the repository directly.

Options:
- **Keep two views (`Product` and `Technical`).** Maintains a separate tab bar, a 573-decision browser, and dual proposal forms that obscure the core feature roadmap.
- **Capabilities and proposals only.** Maximum simplicity, but loses 1-click links to the automated hostile tests that prove security claims hold in code today.
- **Single view with capabilities, a concise Checked in code proof band, and community proposals (recommended).** Drops the `Product` / `Technical` split and the decisions browser completely, keeps `+ Propose` as one feature-proposal form, and shows only the properties currently verified in code with direct links to their test files alongside a link to `plan/` on GitHub for full specs and decisions.

polarzero chose the single-view layout with the concise Checked in code proof band. Decisions continue to be taken through `plan take` and `plan drop` rather than in the browser, so the GitHub App still holds Issues and Metadata permissions only.
