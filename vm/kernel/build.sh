#!/usr/bin/env bash
# Builds Ravine's guest kernel for one architecture into WORKDIR:
#   arm64    WORKDIR/Image   (the raw image libkrun loads on a Mac)
#   x86_64   WORKDIR/vmlinux (the ELF libkrun loads on Linux, entered over PVH)
# and WORKDIR/config, the configuration it was built with.
#
#   build.sh [--arch arm64|x86_64] WORKDIR
#
# Without --arch it builds for the machine it runs on, or arm64 on any other machine. It does
# not cross-compile: run it on Linux of the architecture it builds for.
set -euo pipefail

usage() {
  echo "usage: $0 [--arch arm64|x86_64] WORKDIR" >&2
  exit 64
}

case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  *) arch=arm64 ;;
esac
workdir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      [[ $# -ge 2 ]] || usage
      arch="$2"
      shift 2
      ;;
    -*) usage ;;
    *)
      [[ -z "$workdir" ]] || usage
      workdir="$1"
      shift
      ;;
  esac
done
[[ -n "$workdir" ]] || usage

# What each architecture calls itself in the kernel tree, the configuration it starts from and
# the file it builds.
case "$arch" in
  arm64)
    karch=arm64
    defconfig=defconfig
    target=Image
    built=arch/arm64/boot/Image
    ;;
  x86_64)
    karch=x86
    defconfig=x86_64_defconfig
    target=vmlinux
    built=vmlinux
    ;;
  *) usage ;;
esac

here=$(cd "$(dirname "$0")" && pwd)
fragment="$here/ravine-$arch.config"
mkdir -p "$workdir"
work=$(cd "$workdir" && pwd)
version=6.12.119
archive="linux-$version.tar.xz"
checksum=143b287965acb9e270095b95894e59e2eba306d7e1f6b260d4ba74fca70c0333
cd "$work"
if [[ ! -f "$archive" ]]; then
  curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v6.x/$archive" -o "$archive.download"
  mv "$archive.download" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -

build=$(mktemp -d "$work/build.XXXXXX")
trap 'rm -rf "$build"' EXIT
tar -C "$build" -xf "$archive"
source="$build/linux-$version"
for file in "$here"/patches/*.patch; do
  patch --batch --forward --fuzz=0 -s -d "$source" -p1 < "$file"
done

out="$build/out"
mkdir "$out"
make -C "$source" O="$out" ARCH="$karch" "$defconfig"
(cd "$out" && "$source/scripts/kconfig/merge_config.sh" -m .config "$fragment")
make -C "$source" O="$out" ARCH="$karch" olddefconfig
"$here/check-config.sh" "$out/.config" "$fragment"
make -C "$source" O="$out" ARCH="$karch" -j"${JOBS:-$(nproc)}" "$target"

if [[ "$arch" == x86_64 ]]; then
  # libkrun enters an ELF kernel at the address of its XEN_ELFNOTE_PHYS32_ENTRY note (type 18),
  # which only a kernel built with CONFIG_PVH carries.
  if ! readelf -n "$out/$built" | grep -Eq '^[[:space:]]*Xen[[:space:]].*(0x0*12\)|PHYS32_ENTRY)'; then
    echo "$0: vmlinux has no XEN_ELFNOTE_PHYS32_ENTRY note: libkrun cannot boot it" >&2
    exit 1
  fi
fi

mv "$out/$built" "$work/$target"
mv "$out/.config" "$work/config"
