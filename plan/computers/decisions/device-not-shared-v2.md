# Is anything from your device shared into a computer

## The choice

An agent's part, 9 December 2026. You run a local model server on your Mac's GPU on port 11434, or
a host MCP server whose credentials must stay outside every computer, and you want one computer to
call that service without sharing your home folder or opening arbitrary Mac loopback ports. Under
`device-not-shared` ("Nothing from your device is shared into a computer."), both `mcp-channel` and
`host-service-channel` collide with the literal wording even though neither mounts a host directory
or exposes ambient host state.

The options:

- Narrow `device-not-shared` once so nothing from your device is shared into a computer except
  through a named boundary channel you explicitly grant (`channel-list`), while host files,
  environment variables, SSH agents, keychains and arbitrary loopback or local-network services
  stay unshared and unreachable (recommended). Unifies `mcp-channel`, `host-service-channel`,
  `files-through-a-channel` and `ports-reached-from-your-mac` under one rule: nothing crosses from
  your Mac unless you grant a named channel for that specific computer, and every call through the
  channel is recorded as a fact. It costs replacing an unqualified sentence with one that names
  explicitly granted boundary channels.
- Keep `device-not-shared` unchanged and treat `mcp-channel` and `host-service-channel` as informal
  carve-outs. That leaves the property contradicting the channels Ravine ships, so hostile tests
  and the public promise disagree.
- Refuse every channel from a computer to a host service. That cuts off host MCP servers and forces
  local model inference onto Linux VM CPU (around 40 s per turn for a 4B model, with weights
  duplicated per computer).

Recommended: narrow `device-not-shared` once in `device-not-shared-v2` and update
`nothing-shared-from-your-device` to match.
