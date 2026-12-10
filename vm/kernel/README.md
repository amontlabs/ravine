# Ravine's Linux kernel

Run `./build.sh --arch arm64 WORKDIR` on arm64 Linux, or `./build.sh --arch x86_64 WORKDIR` on
x86_64 Linux, with a kernel build toolchain, curl, patch and xz. Without `--arch` the script
builds for the machine it runs on. It checks the Linux 6.12.119 archive by SHA-256, applies
`patches/` in numeric order, and merges `ravine-arm64.config` over arm64 defconfig or
`ravine-x86_64.config` over `x86_64_defconfig`. It checks the resolved configuration before
building, and saves it as `WORKDIR/config`.

| `--arch` | Builds | For |
|---|---|---|
| `arm64` | `WORKDIR/Image`, a raw image | a Linux computer on a Mac |
| `x86_64` | `WORKDIR/vmlinux`, an ELF file that libkrun enters over PVH | a Linux computer on x86_64 Linux |

Boot either with `root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0`.
The disk holds one ext4 filesystem on the device itself. The kernel builds in the
root disk driver and ext4 and disables initrd and writes to mounted block devices.

The x86_64 kernel has ACPI and no PCI. Its ACPI tables describe its virtio-mmio devices and the
power button the host presses to shut it down. Linux 6.12 does not load ACPI tables in a kernel
built without PCI; `patches/0011` makes it load them.

The report ring is outside guest RAM. An arm64 guest finds it in a `ravine,ring` device tree
node. An x86_64 guest finds it in `ravine.ring=0x<address>,0x<bytes>` on its command line, which
libkrun adds, and takes that range only when its memory map reserves all of it
(`patches/0010`). The host changes the ring's generation while
vCPUs are stopped during restore or fork. Readers must use the format in the patch
stack, including the sequence and drop fields, and treat a generation change as a
boundary between report streams.
