# Helpers confined on a Linux server

## The choice

An agent's part, 14 December 2026. A server holds main and twenty forks. One fork runs a
dependency you do not trust, and it finds a bug in libkrun's virtio-blk device, the code in the
helper that reads the computer's disk requests. It now runs code as the helper. A helper runs as
the Unix user the engine runs as, so that code can open what that user can: the disk image of
main, the record files and the engine's own files.

The options:

- **Confine each helper (recommended).** The engine starts each helper under an account made for
  that one computer, after `pivot_root` into a small tmpfs that holds only the computer's disk
  image, its sockets and `/dev/kvm`. Landlock rules repeat the same list, so a mistake in one layer
  is caught by the other. The helper cannot create a user namespace (`user.max_user_namespaces` is 0
  where it runs), which closes the kernel code a new one opens, and the server keeps
  `vm.unprivileged_userfaultfd` at 0. The
  fork's code in the case above then finds one disk image, its own. It costs an account for each
  computer to create and remove, a setup step that needs root once on the server, and a second way
  of starting helpers, since a Mac has none of these mechanisms.
- **One account for each person**, as `members-on-a-host` proposes for a shared server. It keeps
  people apart. It costs the case above, where both computers are yours.
- **Leave it.** The virtual machine is the only layer. It costs everything on the server on the day
  a bug is found in the code that faces the computer.

Recommended: confine each helper, when hardening comes. It does not change what Ravine is, and it
limits a bug in libkrun, which Ravine does not write, to one computer.

## Notes

An agent's part, 14 December 2026.

- **Not the network.** Glovebox also gives its virtual machine monitor an empty network namespace,
  because its proxy is another process. In Ravine the helper holds the boundary
  (`which-process-holds-the-boundary`) and has to dial the hosts a computer reaches, so it keeps the
  server's network. Splitting the two would be a change to that decision and is not proposed here.
- **Disk probes.** Ravine gives a computer a disk image that is a file, and the server's kernel
  never sees it as a disk. If a computer's disk ever becomes a block device on the server (LVM thin
  volumes for forks, for example), a `udev` rule must mark it `nowatch` and keep `blkid`, LVM
  scans and RAID assembly off it. Otherwise root on the server parses bytes the computer wrote each
  time the device changes.
- **On a Mac.** The helper there runs as you, and what confines it is a separate question for the
  same stage: the App Sandbox or a sandbox profile, and what the Virtualization framework allows
  under them.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) runs its monitor unprivileged under Landlock in a restricted mount namespace, and
  ships the `udev` rule for its guest-written snapshot devices. Nothing here was run on a Ravine
  server.
