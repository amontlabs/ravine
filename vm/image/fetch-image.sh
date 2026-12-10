#!/bin/bash
# Downloads Ubuntu 26.04's cloud image for one architecture into DIR, checks it against its pinned
# SHA-256, and leaves DIR/rootfs.raw: the image's root filesystem alone, ext4 on the whole disk
# with no partition table, its /etc/fstab mounting only /. Ravine boots it as /dev/vda with its
# own kernel, no initrd, so Ubuntu's kernel and initrd are not fetched.
#
#   fetch-image.sh [--arch arm64|amd64] DIR
#
# Without --arch the image is this machine's: amd64 on x86_64, arm64 on any other. It is
# Canonical's release-20261129, the image ravine-engine downloads
# (engine/src/drivers/base_image.zig holds the same sums). UBUNTU_URL names another release's
# directory instead; its image is checked against that directory's SHA256SUMS.
#
# Needs curl, shasum and python3. Re-running it reuses a download whose sum still matches.
set -euo pipefail
usage() { echo "usage: $0 [--arch arm64|amd64] DIR" >&2; exit 64; }

case "$(uname -m)" in
  x86_64 | amd64) ARCH=amd64 ;;
  *) ARCH=arm64 ;;
esac
D=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) [ $# -ge 2 ] || usage; ARCH="$2"; shift ;;
    -*) usage ;;
    *) [ -z "$D" ] || usage; D="$1" ;;
  esac
  shift
done
[ -n "$D" ] || usage

# The image's SHA-256 in release-20261129's SHA256SUMS.
case "$ARCH" in
  arm64) PINNED=acb311a9343b123eab094ffd2bc21ba29dea96a39d40f24f0aff3feef1492a89 ;;
  amd64) PINNED=28e6cfe70a195c262710462f8047639f7948b48adcb4a3f1417fe1a53850ab6d ;;
  *) usage ;;
esac
HERE="$(cd "$(dirname "$0")" && pwd)"
URL="${UBUNTU_URL:-https://cloud-images.ubuntu.com/releases/resolute/release-20261129}"
IMG="ubuntu-26.04-server-cloudimg-$ARCH.img"

mkdir -p "$D"
cd "$D"
if [ -n "${UBUNTU_URL:-}" ]; then
  curl -fsSL -o SHA256SUMS.part "$URL/SHA256SUMS"
  mv SHA256SUMS.part SHA256SUMS
  want="$(awk -v n="$IMG" '$2 == n || $2 == "*" n { print $1 }' SHA256SUMS)"
  [ "$(printf '%s\n' "$want" | grep -c .)" -eq 1 ] || { echo "$IMG: not listed once in SHA256SUMS" >&2; exit 1; }
else
  want="$PINNED"
fi
sum() { shasum -a 256 "$1" | awk '{print $1}'; }
if [ ! -f "$IMG" ] || [ "$(sum "$IMG")" != "$want" ]; then
  rm -f "$IMG"
  curl -fSL --retry 2 -o "$IMG.part" "$URL/$IMG"
  mv "$IMG.part" "$IMG"
fi
have="$(sum "$IMG")"
[ "$have" = "$want" ] || { echo "$IMG: sha256 $have, expected $want" >&2; rm -f "$IMG"; exit 1; }
echo "$IMG sha256 ok $have"

trap 'rm -f disk.raw rootfs.raw.part' EXIT
python3 -I "$HERE/diskprep.py" qcow2raw "$IMG" disk.raw
python3 -I "$HERE/diskprep.py" rootfs disk.raw rootfs.raw.part
rm -f disk.raw
python3 -I "$HERE/diskprep.py" fstab rootfs.raw.part > fstab.txt
python3 -I "$HERE/diskprep.py" check rootfs.raw.part
mv rootfs.raw.part rootfs.raw
echo "$have  $IMG" > rootfs.raw.source
ls -ls rootfs.raw
