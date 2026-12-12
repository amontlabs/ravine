# How a device let in later comes to sign in to a computer

## The choice

An agent's part, 12 December 2026. You set up a Linux host from your laptop, prepare its base
image, and make a computer named `api`. Later you register the same host from a desktop Mac and
sync SSH. Today the host appends the desktop Mac's key to `{data}/base/authorized_clients.pub`,
which only takes effect when a base image is prepared (`engine/src/ssh/clients.zig`, stated to the
user in `engine/src/command/host_ssh.zig`). So the desktop Mac passes the SSH hop to the host and is
then refused with `Permission denied (publickey)` by `api` and every other computer already made.

The options:

- **The host's engine delivers the key list to every computer** (recommended). `{data}/base/authorized_clients.pub` stays the single list of devices let in on the host, while the base image holds only the host's own key. When a computer starts, and whenever the list changes, the engine reconciles the computer's `authorized_keys` over its own pinned, forward-free SSH session to that computer. A new device reaches existing computers without preparing a new base image or restarting them, and revoking a device refuses its next connection on every running computer and every stopped computer from its next start. It costs a delivery step and retry path in the host's engine when a computer is paused or unreachable, and requires stating clearly where Revoke is offered that anyone who still has SSH access to the host itself can let a key in again.
- **Prepare the base image again whenever the device list changes.** Every computer made before the change still refuses the new device until recreated, and revoking a device never removes its key from existing computers.
- **Push each client's public key straight from the Mac to each computer over SSH.** That spreads key state across clients and leaves a stopped computer or another Mac out of sync with the host's list.

Recommended: the host's engine delivers the key list. It makes `main-on-several-devices` work for
existing computers and gives revocation a single source of truth on each host.
