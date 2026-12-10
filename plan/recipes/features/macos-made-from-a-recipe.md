# A macOS computer made from a recipe

## The choice

An agent's part, 10 December 2026 (split out of `made-from-a-recipe` per polarzero's approval).
Linux computers come first (`main-on-macos-first`), and macOS recipes depend on `computer-use-approvals`
(which still requires a trial on the current macOS) and macOS app installers (`steps-nix-cannot-describe`).

Splitting macOS recipes into their own feature lets Linux recipes ship on Mac (arm64) and Linux
servers (x86_64) without waiting on macOS TCC approval trials.
