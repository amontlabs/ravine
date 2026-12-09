# What carries a computer's network at the boundary

## The choice

An agent's part, 9 December 2026. Your work Mac runs a full-tunnel corporate VPN as its default
route, or you have separate client VPN interfaces active on your Mac and want one computer to send
its outbound traffic through `utun4` while `main` stays on `en0`. Under `network-stack-v2`, Ravine
binds outbound sockets only to a non-VPN default-route interface and refuses to open the computer's
network whenever the Mac's default route itself is a VPN tunnel, leaving developers on full-tunnel
corporate Macs without working network access inside Ravine.

The options:

- Keep binding outbound sockets to the Mac's non-VPN default-route interface by default, and allow
  you to explicitly grant one computer outbound socket binding (`IP_BOUND_IF` on macOS,
  `SO_BINDTODEVICE` on Linux) to a named host interface, failing closed if that interface drops
  (recommended). This parameterizes the socket-binding path the helper already uses (about 20 lines
  in core) while keeping every tunnel protocol and tunnel key in the host OS, never inside Ravine's
  helper. Boundary TLS reading, allowlists, secrets and facts still run before packets enter the
  granted interface. Split-tunnel leaks stay refused by default, while full-tunnel corporate VPN
  Macs and per-client host VPN interfaces both work. Private-range rules across that VPN and
  per-computer DNS routing are explicitly deferred until a real case asks for them, so the existing
  post-lookup private-range deny list and public boundary DNS resolver stay unchanged. It costs
  adding one per-computer interface grant and failing closed when the named interface disappears.
- Embed a tunnel implementation such as WireGuard inside Ravine's helper. That adds a VPN protocol
  stack, key management and tunnel configuration into the helper, enlarges the boundary's trusted
  code, and still fails on corporate VPNs that are not WireGuard.
- Keep `network-stack-v2` unchanged and refuse to open any computer's network while the Mac's
  default route is a VPN. That locks out developers on full-tunnel corporate Macs unless they drop
  their VPN.

Recommended: parameterize outbound socket binding to an explicitly granted named host interface,
failing closed if it drops, and keep all tunnel protocols and keys in the host OS.
