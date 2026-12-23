# Linux VM stack

Ravine ships three VM runtime components inside `Ravine.app`: the [arm64 kernel](kernel/README.md)
(`Image`), [libkrun](libkrun/README.md) (`libkrun.dylib`) and [gvproxy](gvproxy/README.md)
(`gvproxy`). The same three are built for an x86_64 Linux host as `vmlinux`, `libkrun.so` and
`gvproxy`.

The kernel and gvproxy are upstream sources with the patches in `kernel/` and `gvproxy/`. libkrun is
Ravine's fork, [`amontlabs/libkrun`](https://github.com/amontlabs/libkrun), at the commit in
[`libkrun/PIN`](libkrun/PIN). `libkrun/bump.sh <tag>` moves the pin.

## Staging the VM runtime

Stage the matching prebuilt runtime archive into `app/.vm-out/` (verified against the deterministic
hash of `vm/` and `app/Resources/THIRD_PARTY_NOTICES.txt`):

```sh
vm/stage.sh
```

A download is held to the SHA-256 that [`release-sums.sha256`](release-sums.sha256) pins for its
archive; a `vm/` tree hash with no pinned sum is not downloaded. The VM Runtime workflow that
publishes a release prints the lines to commit there. A `file://`
`RAVINE_VM_RUNTIME_BASE_URL`, for an archive made with `vm/stage.sh --package`, is held to the
`.sha256` beside it.

Or build all three components from their pinned sources locally:

```sh
vm/stage.sh --from-source
```

To try a change to libkrun, build it from your checkout of the fork into the runtime already staged.
gvproxy and the kernel stay as they are:

```sh
vm/stage.sh --local-libkrun ../libkrun
```

`vm/stage.sh --check` checks that `app/.vm-out/` matches the current `vm/` tree hash and every entry
in `SHA256SUMS`, and that its libkrun is the pinned one. Add `--allow-local` to check a runtime that
holds your own build. `app/Scripts/bundle-app.sh` copies those assets into `Ravine.app` (release builds
require them).

Each command takes `--target darwin-arm64` or `--target linux-x86_64`. Without it the target is
linux-x86_64 on x86_64 Linux and darwin-arm64 on any other machine. The linux-x86_64 runtime is
staged into `vm/.out/linux-x86_64/`, and its archive is named
`ravine-vm-runtime-linux-x86_64-<hash>.tar.xz`. Both targets are published under the same
`vm-runtime-<hash>` release, or can be built locally with `vm/stage.sh --from-source`.

## What CI builds

The `vm-runtime` workflow publishes a new runtime when the `vm/` tree hash changes on `main`. It
builds gvproxy each time and reuses the other two when it can:

- **libkrun** comes from the fork's release when `libkrun/PIN` has its SHA-256. Otherwise the
  workflow builds the pinned commit.
- **The two kernels** come from the release `vm-kernel-<hash>`, where the hash covers `vm/kernel/`
  alone (`vm/stage.sh --print-kernel-hash`). The workflow builds them, and publishes that release,
  only when `vm/kernel/` has changed.

## Base Ubuntu image

`Ravine.app` does not bundle a Linux disk image. On the first Linux computer creation,
`ravine-engine` downloads the pinned Ubuntu 26.04 LTS cloud image of the host's architecture
(arm64 on a Mac, amd64 on x86_64 Linux) into `<data>/base/`, checks its SHA-256, converts it from
qcow2 to whole-disk ext4, and boots it once offline with `ravine-helper` to prepare
`<data>/base/disk.raw` and its SSH keys.

For manual image work outside `ravine-engine`, `image/fetch-image.sh [--arch arm64|amd64] IMGDIR` and
`KERNEL=/path/to/Image HELPER=/path/to/helper image/prep-base.sh IMGDIR OUT` remain available.
The whole-disk ext4 layout on `/dev/vda` lets the kernel refuse raw writes to the mounted block
device.
