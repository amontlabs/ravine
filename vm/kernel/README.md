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

## KASLR on x86_64

The x86_64 kernel is built with `CONFIG_RANDOMIZE_BASE` and `CONFIG_RANDOMIZE_MEMORY`, and it
still runs at the same addresses on every boot. When it panics it prints
`Kernel Offset: disabled`.

On x86 the kernel does not randomize itself. The decompressor at the front of a `bzImage` does
it before the kernel starts (`arch/x86/boot/compressed/`):

- `choose_random_location()` picks a physical and a virtual address for the kernel and sets
  `KASLR_FLAG` in `boot_params.hdr.loadflags`.
- `handle_relocations()` then moves the kernel's addresses to the virtual one. It reads them
  from a table, `vmlinux.relocs`, that the build takes out of `vmlinux` and packs into the
  `bzImage` (`arch/x86/Makefile.postlink`).

libkrun never runs the decompressor. It loads the segments of `vmlinux` at the physical
addresses they were linked for and enters the kernel at `pvh_start_xen`
(`arch/x86/platform/pvh/head.S`). That code fills `boot_params` itself
(`init_pvh_bootparams()`) and jumps to the kernel's `startup_64`. Two things follow:

- The kernel image stays where it was linked, at `0xffffffff81000000`. Nothing could move it:
  `readelf` shows `vmlinux` as an `EXEC` file with no relocation section.
- `KASLR_FLAG` stays clear, so `kaslr_enabled()` is false. `kernel_randomize_memory()`
  (`arch/x86/mm/kaslr.c`) then leaves the direct map, vmalloc and vmemmap at their fixed
  bases, and `init_cea_offsets()` gives each CPU's entry area a fixed place.

A `bzImage` handed to libkrun as it is today changes nothing. For its three `bzImage` formats
libkrun finds the compressed `vmlinux` inside the file, decompresses it itself and loads it as
it loads any ELF file (`load_external_kernel`), so the decompressor's code still never runs. A
`SETUP_RNG_SEED` in the boot parameters would not turn KASLR on either: the kernel adds it to
its random pool (`parse_setup_data()`), and the decompressor takes its own randomness from
RDRAND and the TSC (`kaslr_get_random_long()`).

Each of the three changes below would randomize part of it. None of them is built.

| Change | What a boot would randomize | What it costs |
|---|---|---|
| libkrun enters a `bzImage` at its 64-bit entry point, so that the decompressor runs | The kernel image's physical and virtual addresses, the direct map, vmalloc, vmemmap and the CPU entry areas | A new boot path in libkrun: it loads the `bzImage` whole and passes the boot protocol's zero page, as it does for a kernel without the PVH note. The guest no longer boots over PVH, and every boot decompresses the kernel. |
| A kernel patch sets `KASLR_FLAG` in `init_pvh_bootparams()` | The direct map, vmalloc, vmemmap and the CPU entry areas | The kernel image stays at its linked address. Upstream sets the flag only in the decompressor. |
| libkrun loads `vmlinux` at a random physical address, which its `XEN_ELFNOTE_PHYS32_RELOC` note allows | The kernel image's physical address | A libkrun patch. Every virtual address stays the same. |

This was read in the Linux 6.12.119 source and in libkrun at upstream commit `715c1c98` (`main`,
23 November 2026), before Ravine moved to libkrun v2.0.0, and seen on x86_64 Ubuntu 26.04 with KVM:
the staged `vmlinux` has `CONFIG_RANDOMIZE_BASE=y`, `CONFIG_RANDOMIZE_MEMORY=y`, the type `EXEC`
and no relocation section, and a boot of it under libkrun printed `Kernel Offset: disabled`.
The three changes in the table were not built or tried.

## The report ring

The report ring is outside guest RAM. An arm64 guest finds it in a `ravine,ring` device tree
node. An x86_64 guest finds it in `ravine.ring=0x<address>,0x<bytes>` on its command line, which
libkrun adds, and takes that range only when its memory map reserves all of it
(`patches/0010`). The host changes the ring's generation while
vCPUs are stopped during restore or fork. Readers must use the format in the patch
stack, including the sequence and drop fields, and treat a generation change as a
boundary between report streams.
