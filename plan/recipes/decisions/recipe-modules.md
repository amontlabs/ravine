# Recipes made of modules

## The choice

An agent's part, 13 December 2026. You want a computer with computer use and the packages and rules
of the watcher computer. Neither adds a whole computer on its own; your recipe combines both under
`modules = ["computer-use", "watcher"]`.

The options:

- **Module (recommended).** The standard engineering term across NixOS, Terraform and Home Manager
  for a composable configuration block that can include other modules and makes no machine by
  itself. Clear contrast with `package`, `recipe` and `extension`. It costs renaming `piece` across
  future recipe-module work.
- **Piece (existing).** Kept from November 2026 (`recipe-pieces`). It costs an invented word that
  reads vaguely next to `package` and `recipe`.
- **Preset.** Suggests a single starting template you pick one of and tweak, rather than composable
  blocks you combine.
- **Bundle / kit.** Clear everyday words, but less standard for composable configuration blocks
  that include one another.

Recommended: `module`. It replaces `piece` cleanly in `words.json` and keeps the exact composition
and conflict rules `recipe-pieces` established.

## Notes

polarzero, 13 December 2026: rejected `piece` as too vague and `preset` as the wrong meaning for
composable blocks, and picked `module`.
