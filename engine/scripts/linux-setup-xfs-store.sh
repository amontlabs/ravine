#!/bin/bash
# Ravine's store on a Linux host whose drive is ext4 (fork-shares-disk-blocks-v3).
#
# A fork of a computer shares its source's blocks. XFS and Btrfs do that, and ext4 does not, so
# on an ext4 drive the engine's data directory is an XFS file system kept in one file of that
# drive, of a size you choose, mounted through a loop device:
#
#   ~/.local/share/ravine.xfs   the store's file, allocated whole
#   ~/.local/share/ravine       the data directory, mounted from it
#
#   linux-setup-xfs-store.sh init DIR SIZE [FILE]   make the store, once, as root
#   linux-setup-xfs-store.sh grow DIR SIZE          make it larger while computers run, as root
#   linux-setup-xfs-store.sh status DIR             what DIR is on, and its room
#
# DIR is the engine's data directory (~/.local/share/ravine unless the engine is given another).
# SIZE is a number of bytes or one with K, M, G or T, each 1024 of the one before: 64G. For
# `grow` it is the store's new size, or with a + in front what is added to it: +32G.
# FILE is where the store's file goes, DIR.xfs when not given.
#
# `init` refuses a DIR that holds anything: move what is there away first, and back once the
# store is mounted. It adds the mount to /etc/fstab, so the store is there after a restart. A
# store only grows: to make one smaller, make a new one and move the computers.
#
# It needs xfsprogs (mkfs.xfs, xfs_growfs) and util-linux (losetup, findmnt, fallocate).
set -euo pipefail

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 64
}

die() {
  echo "linux-setup-xfs-store: $*" >&2
  exit 1
}

need() {
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed (install xfsprogs and util-linux)"
  done
}

need_root() {
  [ "$(id -u)" -eq 0 ] || die "$1 a store is root's alone: run it again with sudo"
}

# A size as bytes: 64G, 500M, 1073741824.
bytes_of() {
  local size="${1^^}"
  [[ "$size" =~ ^[0-9]+[KMGT]?$ ]] || die "$1 is not a size: a number of bytes, or one with K, M, G or T (64G)"
  numfmt --from=iec "$size"
}

# A path as a field of /etc/fstab, whose fields blanks separate: a backslash, a space and a tab
# are written in octal.
fstab_field() {
  local path="${1//\\/\\134}"
  path="${path// /\\040}"
  printf '%s' "${path//$'\t'/\\011}"
}

# The loop device DIR is mounted from, when DIR is the mount point of an XFS on one.
loop_of() {
  local dir="$1" source fstype target
  target="$(findmnt -n -o TARGET --target "$dir" 2>/dev/null || true)"
  [ "$target" = "$dir" ] || die "$dir is not where a store is mounted"
  source="$(findmnt -n -o SOURCE --target "$dir")"
  fstype="$(findmnt -n -o FSTYPE --target "$dir")"
  [ "$fstype" = xfs ] || die "$dir is on $fstype, not on an XFS store"
  [[ "$source" == /dev/loop* ]] || die "$dir is mounted from $source, a drive of its own, not from a store's file: grow it with its own tools"
  echo "$source"
}

status() {
  local dir="$1" source fstype
  need findmnt df
  [ -d "$dir" ] || die "$dir is not a directory"
  source="$(findmnt -n -o SOURCE --target "$dir")"
  fstype="$(findmnt -n -o FSTYPE --target "$dir")"
  echo "directory:    $dir"
  echo "file system:  $fstype, mounted at $(findmnt -n -o TARGET --target "$dir") from $source"
  echo "size:         $(df -B1 --output=size "$dir" | tail -n 1 | tr -d ' ') bytes"
  echo "free:         $(df -B1 --output=avail "$dir" | tail -n 1 | tr -d ' ') bytes"
  if [[ "$source" == /dev/loop* ]]; then
    echo "store's file: $(cat "/sys/block/${source#/dev/}/loop/backing_file")"
  fi
  case "$fstype" in
    xfs | btrfs) echo "forks:        share blocks when the file system was made to (the engine asks it when it starts)" ;;
    *) echo "forks:        $fstype shares no blocks: the engine does not start on it" ;;
  esac
}

init() {
  local dir="$1" file owner group bytes
  need_root "making"
  need mkfs.xfs losetup findmnt fallocate numfmt mount
  bytes="$(bytes_of "$2")"
  # A computer's disk is 8G: a smaller store holds none.
  [ "$bytes" -ge $((8 * 1024 * 1024 * 1024)) ] || die "a store is 8G at least, the size of one computer's disk: $2 is less"
  dir="$(realpath -m "$dir")"
  file="$(realpath -m "${3:-$dir.xfs}")"
  owner="${SUDO_UID:-$(id -u)}"
  group="${SUDO_GID:-$(id -g)}"

  [ ! -e "$file" ] || die "$file is already there: a store is never made over a file"
  if [ -d "$dir" ]; then
    [ "$(findmnt -n -o TARGET --target "$dir")" != "$dir" ] || die "$dir already has a file system mounted on it"
    [ -z "$(ls -A "$dir")" ] || die "$dir holds files: move them away, make the store, and move them back"
  else
    [ ! -e "$dir" ] || die "$dir is not a directory"
    mkdir -p "$dir"
  fi
  mkdir -p "$(dirname "$file")"

  # The whole size is allocated now: the store never finds the drive full under it later.
  fallocate -l "$bytes" "$file" || { rm -f "$file"; die "the drive has no room for a store of $2"; }
  chmod 600 "$file"
  chown "$owner:$group" "$file"
  mkfs.xfs -q -m reflink=1 "$file" || { rm -f "$file"; die "mkfs.xfs could not make the store"; }

  # In fstab, so the store is mounted again after a restart; nofail, so a lost file does not
  # stop the machine from starting.
  local fields
  fields="$(fstab_field "$file") $(fstab_field "$dir")"
  if ! grep -qsF "$fields " /etc/fstab; then
    # A last line with no end would take this one onto itself, and lose both.
    [ ! -s /etc/fstab ] || [ -z "$(tail -c 1 /etc/fstab)" ] || echo >>/etc/fstab
    echo "$fields xfs loop,noatime,nofail 0 0" >>/etc/fstab
  fi
  mount "$dir" || die "the store was made at $file and could not be mounted on $dir"
  chown "$owner:$group" "$dir"
  chmod 700 "$dir"

  # Asked of the file system itself, as the engine asks it.
  : >"$dir/.ravine-reflink-probe.src"
  dd if=/dev/zero of="$dir/.ravine-reflink-probe.src" bs=4096 count=1 status=none
  cp --reflink=always "$dir/.ravine-reflink-probe.src" "$dir/.ravine-reflink-probe.dst" ||
    die "the store is mounted on $dir and shares no blocks: this kernel's XFS has no reflink"
  rm -f "$dir/.ravine-reflink-probe.src" "$dir/.ravine-reflink-probe.dst"

  echo "made a store of $bytes bytes at $file, mounted on $dir"
  status "$dir"
}

grow() {
  local dir size loop file before after target now
  need_root "growing"
  need xfs_growfs losetup findmnt fallocate numfmt df
  dir="$(realpath "$1")"
  loop="$(loop_of "$dir")"
  file="$(cat "/sys/block/${loop#/dev/}/loop/backing_file")"
  [ -f "$file" ] || die "the store's file $file is not there"
  before="$(df -B1 --output=size "$dir" | tail -n 1 | tr -d ' ')"
  now="$(stat -c %s "$file")"
  size="$2"
  if [[ "$size" == +* ]]; then
    target=$((now + $(bytes_of "${size#+}")))
  else
    target="$(bytes_of "$size")"
  fi
  [ "$target" -gt "$now" ] || die "the store's file is $now bytes: $2 does not make it larger"

  # The file first, every block of the growth allocated; then the loop device reads its new
  # size, and XFS takes all of the device. Computers keep running.
  fallocate -l "$target" "$file" || die "the drive has no room for a store of $target bytes: the store is as it was"
  losetup -c "$loop"
  xfs_growfs "$dir" >/dev/null
  after="$(df -B1 --output=size "$dir" | tail -n 1 | tr -d ' ')"
  [ "$after" -gt "$before" ] || die "the file is $target bytes and the file system did not grow: run it again"
  echo "the store's file: $now -> $(stat -c %s "$file") bytes"
  echo "the file system:  $before -> $after bytes"
}

[ $# -ge 2 ] || usage
case "$1" in
  init) [ $# -eq 3 ] || [ $# -eq 4 ] || usage; init "$2" "$3" "${4:-}" ;;
  grow) [ $# -eq 3 ] || usage; grow "$2" "$3" ;;
  status) [ $# -eq 2 ] || usage; status "$(realpath "$2")" ;;
  *) usage ;;
esac
