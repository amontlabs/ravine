# Server SSH certificate authority

## The choice

An agent's part, 13 December 2026. Today a server copies `{data}/base/authorized_clients.pub` into
its base image during image preparation. Any second Mac added later passes the SSH hop to the server
and then gets `Permission denied (publickey)` on computers made earlier.

The options:

- **Server SSH user CA (`TrustedUserCAKeys`), recommended.** The server generates an Ed25519 user
  CA keypair (`base/user_ca` + `user_ca.pub`) and places `TrustedUserCAKeys /etc/ssh/ravine_user_ca.pub`
  in the base image once. When any Mac adds or syncs the server over SSH, the server signs that
  Mac's public key (`ssh-ed25519-cert-v01@openssh.com`, principal `ravine`, no expiry so nothing
  depends on a guest clock the agent controls, extensions limited to `permit-pty` and
  `permit-port-forwarding`). No private key leaves any machine. A second Mac reaches every running,
  paused, stopped or restored computer at once with zero writes inside guests. Because guest `sshd`
  listens only on a host-local socket reached through `proxy-vm`, SSH login to the server is already
  the single access control: removing a lost Mac from the server's `~/.ssh/authorized_keys` cuts off
  the engine, secrets and every computer immediately.
- **Engine delivers a per-device key list into every guest and offers Revoke in the app.** Requires
  a guest reconciliation loop, in-guest locking against an agent with sudo, failure/retry UI, and an
  in-app Revoke button that cannot actually lock out a Mac that still has SSH access to the server.

Recommended: server SSH user CA. It eliminates per-device state, guest mutation and fake revocation
while keeping private keys local to each machine.
