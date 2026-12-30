# Reaching a host from another network or browser

Replaces `reaching-a-host`.

## Transport modes (R4)

- **Default (SSH):** user-owned private network over SSH stdio relay, unchanged.
- **Local loopback desktop (`ravine app` on Linux, `ravine web open`):** ephemeral `127.0.0.1:0` loopback port only; zero LAN or external network port; zero-argv `0600` file redirect bootstrap; native OS sheets (`ravine-sheet` / macOS sheet agent) for grants and secrets.
- **Remote HTTPS gateway (`ravine-gateway`, off by default):** self-hosted with the owner's domain and TLS 1.3 certificates, split across sandboxed `front`, `ui`, `seal` and `preview` workers plus restricted per-role SSH keys (`ravine gateway setup-server`). No vendor relay or cloud exists anywhere in the path.
- **Fail-closed web secrets:** the engine defaults `web-secrets` to `cli-only` (`ErrorCode.web_secrets_off=69`) until explicitly enabled via `ravine engine set web-secrets seal`.
