# Linux VM stack

Ravine ships three patched VM runtime components inside `Ravine.app`: the [arm64 kernel](kernel/README.md)
(`Image`), [libkrun](libkrun/README.md) (`libkrun.dylib`) and [gvproxy](gvproxy/README.md)
(`gvproxy`).

## Staging the VM runtime

Stage the matching prebuilt runtime archive into `app/.vm-out/` (verified against the deterministic
hash of `vm/` and `app/Resources/THIRD_PARTY_NOTICES.txt`):

```sh
vm/stage.sh
```

Or build all three components from their pinned upstream sources and patch stacks locally:

```sh
vm/stage.sh --from-source
```

`vm/stage.sh --check` checks that `app/.vm-out/` matches the current `vm/` tree hash and every entry
in `SHA256SUMS`. `app/Scripts/bundle-app.sh` copies those assets into `Ravine.app` (release builds
require them).

## Base Ubuntu image

`Ravine.app` does not bundle a Linux disk image. On the first Linux computer creation,
`ravine-engine` downloads the pinned Ubuntu 26.04 LTS arm64 cloud image into `<data>/base/`, checks
its SHA-256, converts it from qcow2 to whole-disk ext4, and boots it once offline with
`ravine-helper` to prepare `<data>/base/disk.raw` and its SSH keys.

For manual image work outside `ravine-engine`, `image/fetch-image.sh IMGDIR` and
`KERNEL=/path/to/Image HELPER=/path/to/helper image/prep-base.sh IMGDIR OUT` remain available.
The whole-disk ext4 layout on `/dev/vda` lets the kernel refuse raw writes to the mounted block
device.
