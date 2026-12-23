# Ending the encrypted connection (v4)

## The choice

An agent's part, 23 December 2026, on polarzero's ruling. Replaces
`ending-the-encrypted-connection-v3`.

The case: a computer runs for 31 days without a restart. Under
`ending-the-encrypted-connection-v3`, its per-computer certificate authority expired after 30 days
and every program inside began refusing every host Ravine reads, even though the underlying private
key stayed the same for the computer's whole life.

Changed from v3: each computer's certificate authority now lasts ten years instead of 30 days. All
other explicit-opt-in TLS, HTTP/3, and WebSocket rules of `ending-the-encrypted-connection-v3` stay
unchanged.
