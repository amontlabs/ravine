# What does an ask show you

## The choice

An agent's part, 22 November 2026. An ask says that main wants to send 2 MB to api.example.com with
your deploy key. The agent adds a line: "I need this to publish the fix you asked for."

The options:

- Ravine's words, and the agent's reason marked as its own (recommended). Ravine says what would pass,
  from what it saw. The agent's line is shown under it as the agent's words. It costs you a line
  that a hostile agent can write to talk you into a yes.
- Ravine's words only. The ask shows what would pass and nothing from the agent. It costs you the
  reason: you see a push or an upload and have to open the conversation to learn why.

Recommended: Ravine's words, and the agent's reason marked as its own. Ravine already tells apart what
it saw from what it was told, and an ask with no reason gets a yes without thought or a no without
cause.

## Notes

- The record marks the line "(Notes, in the words of section 2)".
- The line ends "Your yes is a grant.": see `kinds-of-action`.

## Display contract and anti-truncation (9 December 2026)

An agent's part, 9 December 2026. Every ask shows its summary first and offers full structured inspection of the held request: decoded URL and query parameters, formatted JSON or command arguments, and visibly escaped control bytes, with explicit byte length. Nothing is silently truncated; if a body exceeds the boundary inspection limit, the ask states the exact total bytes versus the inspected prefix bytes so prefix padding cannot conceal a payload tail (`holds-when-known`, `yours-to-know`).
