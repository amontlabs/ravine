# Explicit hosts and traffic reading

## The choice

An agent's part, 8 December 2026. You create a computer in `limited` mode with no allowed hosts, or
attach an `ANTHROPIC_API_KEY` secret to a computer in `closed` or `limited` mode.

The options:

- Build it first (recommended). Fix `policy.zig` so `limited` checks the allowlist before anything
  else, remove the hardcoded `model_hosts` list from `managed_net.zig`, and give every host entry
  in the engine, CLI, and Mac app an explicit `Read traffic` toggle (off by default in every mode).
  When you attach a secret, the UI shows what that requires: reading traffic on its host (to swap
  the key), an option to allow that host if the computer is `limited`, or a warning if the network
  is `closed`. It costs updating existing boundary tests that assumed `model_hosts` were always
  read and reachable.
- Leave the MVP behavior as-is and build rules on top. It leaves an allowlist bypass in `limited`
  mode and bakes hardcoded vendor exceptions into the layer that rules and extensions sit on.

Recommended: build it first. Every later boundary feature (holds, presets, and reading maps) stands
on a single, honest host list with no hidden exceptions.
