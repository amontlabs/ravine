# What kind each action is

| Kind | Meaning | Actions | Who may trigger it |
|---|---|---|---|
| granting | A computer can do something it could not just before. | allow, resume, start, fork, attach a secret, add a secret, open a port or any other channel, install or enable an extension, widen network mode or a rule | you (with engine-verified confirmation from `.desktop_ui`/`.web`), or a rule |
| destructive | It ends or erases something, and that cannot be undone. | stop (one-click waiver), restore, drop, delete a secret, remove an extension | you (with engine-verified confirmation from `.desktop_ui`/`.web`, except `computers.stop`), or a rule |
| protective | It grants nothing and destroys nothing. A wrong one costs only time. | alert, checkpoint, hold (when narrowing), deny, pause, detach a secret, close a network or any other channel, disable an extension (when narrowing) | you, a rule, or a precaution |

Replaces `kinds-of-action-v2`.

## What changes from v2

- **State-dependent filing:** an action whose effect depends on state (`network.set_mode`, `network.add_rule`, `network.remove_rule`, `network.unread_host`, `network.ask_unlisted`, `network.answer_ask`, `extensions.disable`) is filed by `effectOf(state, call)` and `kindOf(state, call)` in `engine/src/core/kinds.zig`.
- **Confirmation boundary (R1):** every granting or destructive action from `.desktop_ui` or `.web`, held asks included, needs an engine-verified confirmation from a native sheet (`confirm.sock`) or Seal (`seal.sock`). `computers.stop` is destructive and runs on one click; `computers.start` and `computers.resume` are granting.
- **One-click protective rate cap (R7):** ordinary one-click protective mutations from `.desktop_ui` or `.web` are capped at `<= 8` per `10 s` (`ErrorCode.rate_limited`), keyed once per engine for `.desktop_ui` and per `WebSessionRow` for `.web`. The four strictly monotone `stop-and-revoke-never-wait` calls (`computers.pause`, `computers.stop`, `secrets.detach`, strictly narrowing `network.set_mode`) are exempt.

`every-action-has-a-kind` stays checked at compile time and gains `engine/src/command/table.zig` alongside `engine/src/core/kinds.zig` once Wave 3 lands.
