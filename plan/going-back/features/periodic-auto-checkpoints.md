# Periodic automatic checkpoints

## The choice

An agent's part, 8 December 2026, split out of `checkpoints-taken-on-their-own` after the MVP contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). An agent works unattended for two hours and breaks a database migration. You took no manual checkpoint beforehand, and no restore or drop ran yet.

The options:

- Build periodic interval checkpoints after MVP (recommended). The engine schedules `.scheduled` checkpoints on an interval while a computer is running, using the same copy-before-write delta store and working alongside `thinning-old-checkpoints` so disk usage stays bounded. It costs scheduling logic and background disk writes that require thinning.
- Leave interval checkpoints out and rely on manual checkpoints, turn-boundary checkpoints (`checkpoint-moments-from-turns`), and pre-restore/pre-drop saves. It costs having no safety point mid-session unless you remember to take one.

Recommended: build it after MVP alongside checkpoint thinning. MVP ships manual, `before_restore`, and `before_drop` checkpoints without promising an unbuilt interval timer.
