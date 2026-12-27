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
  local size
  size="$(printf '%s' "$1" | LC_ALL=C tr 'a-z' 'A-Z')"
  [[ "$size" =~ ^[0-9]+[KMGT]?$ ]] || die "$1 is not a size: a number of bytes, or one with K, M, G or T (64G)"
  numfmt --from=iec "$size"
}

# Rejects empty paths and control characters (newlines, CR, tabs, etc.) so paths can never inject
# lines or fields into /etc/fstab or tool invocations.
check_path() {
  local label="$1" path="$2"
  [ -n "$path" ] || die "$label is empty"
  local LC_ALL=C
  case "$path" in
    *$'\n'* | *$'\r'* | *[[:cntrl:]]*)
      die "$label must not contain control characters"
      ;;
  esac
}

# Refuses a path whose final component is a symbolic link (even with trailing slashes).
refuse_symlink() {
  local label="$1" path="$2"
  while [ "$path" != "/" ] && [ "${path%/}" != "$path" ]; do
    path="${path%/}"
  done
  [ ! -L "$path" ] || die "$label ($path) must not be a symbolic link"
}

# A path as a field of /etc/fstab, whose fields blanks separate: a backslash, a space and a tab
# are written in octal. Control characters are refused up front so no newline can inject a mount.
fstab_field() {
  check_path "fstab path" "$1"
  local path="${1//\\/\\134}"
  path="${path// /\\040}"
  printf '%s' "${path//$'\t'/\\011}"
}

# Sets ownership and mode on an existing directory without following symlinks (O_DIRECTORY|O_NOFOLLOW
# + fchown/fchmod when python3 is available, else verified chown -h / chmod fallback).
set_dir_owner_mode() {
  local dir="$1" owner="$2" group="$3" mode="$4"
  check_path "DIR" "$dir"
  refuse_symlink "DIR" "$dir"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$dir" "$owner" "$group" "$mode" <<'PY' || return 1
import errno
import fcntl
import os
import stat
import sys

path, uid_s, gid_s, mode_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
uid, gid, mode = int(uid_s), int(gid_s), int(mode_s, 8)
expected = os.path.realpath(path)
flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(path, flags)
try:
    st = os.fstat(fd)
    if not stat.S_ISDIR(st.st_mode):
        raise OSError(errno.ENOTDIR, "not a directory", path)
    if sys.platform.startswith("linux"):
        fd_path = os.readlink(f"/proc/self/fd/{fd}")
    elif sys.platform == "darwin":
        buf = fcntl.fcntl(fd, 50, b"\x00" * 1024)  # F_GETPATH
        fd_path = os.fsdecode(buf.split(b"\x00", 1)[0])
    else:
        fd_path = expected
    if fd_path != expected:
        raise OSError(errno.ELOOP, f"path changed during open ({fd_path} != {expected})", path)
    os.fchown(fd, uid, gid)
    os.fchmod(fd, mode)
finally:
    os.close(fd)
PY
    return 0
  fi
  [ ! -L "$dir" ] && [ -d "$dir" ] || return 1
  chown -h "$owner:$group" "$dir" || return 1
  [ ! -L "$dir" ] && [ -d "$dir" ] || return 1
  chmod "$mode" "$dir"
}

# Sets ownership and mode on an existing regular file without following symlinks.
set_file_owner_mode() {
  local file="$1" owner="$2" group="$3" mode="$4"
  check_path "FILE" "$file"
  refuse_symlink "FILE" "$file"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$file" "$owner" "$group" "$mode" <<'PY' || return 1
import errno
import fcntl
import os
import stat
import sys

path, uid_s, gid_s, mode_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
uid, gid, mode = int(uid_s), int(gid_s), int(mode_s, 8)
expected = os.path.realpath(path)
flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(path, flags)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        raise OSError(errno.EINVAL, "not a regular file", path)
    if sys.platform.startswith("linux"):
        fd_path = os.readlink(f"/proc/self/fd/{fd}")
    elif sys.platform == "darwin":
        buf = fcntl.fcntl(fd, 50, b"\x00" * 1024)  # F_GETPATH
        fd_path = os.fsdecode(buf.split(b"\x00", 1)[0])
    else:
        fd_path = expected
    if fd_path != expected:
        raise OSError(errno.ELOOP, f"path changed during open ({fd_path} != {expected})", path)
    os.fchown(fd, uid, gid)
    os.fchmod(fd, mode)
finally:
    os.close(fd)
PY
    return 0
  fi
  [ ! -L "$file" ] && [ -f "$file" ] || return 1
  chown -h "$owner:$group" "$file" || return 1
  [ ! -L "$file" ] && [ -f "$file" ] || return 1
  chmod "$mode" "$file"
}

# How a store is mounted. Root mounts it, and what is in it is a user's: nothing of it is ever run as
# root for its set-user-ID bit, or opened as a device of the machine.
readonly mount_options=loop,noatime,nofail,nosuid,nodev

# Makes the folder $1 and those missing above it, as the user $2 of the group $3 when they may: one of
# root's would keep the user out of their own ~/.local.
folder() {
  setpriv --reuid="$2" --regid="$3" --clear-groups mkdir -p "$1" 2>/dev/null || mkdir -p "$1"
}

# Has a store that is there, its file $1 mounted on $2, be as `init` makes one now: the file root's
# alone, and mounted with `nosuid` and `nodev`, now and after a restart.
secure() {
  local file="$1" dir="$2" fstab new
  check_path "FILE" "$file"
  check_path "DIR" "$dir"
  set_file_owner_mode "$file" 0 0 0600 || return 1
  # The path's octal escapes would be read as such in a variable given to awk with -v.
  new="$(FIELDS="$(fstab_field "$file") $(fstab_field "$dir") " awk '
    index($0, ENVIRON["FIELDS"]) == 1 {
      if (("," $4 ",") !~ /,nosuid,/) $4 = $4 ",nosuid"
      if (("," $4 ",") !~ /,nodev,/) $4 = $4 ",nodev"
    }
    { print }' /etc/fstab)" || return 1
  if [ "$new" != "$(cat /etc/fstab)" ]; then
    # Whole or not at all: a machine does not start on half of it.
    fstab="$(mktemp /etc/fstab.XXXXXX)" || return 1
    { cp --attributes-only --preserve=all /etc/fstab "$fstab" && printf '%s\n' "$new" >"$fstab" && mv "$fstab" /etc/fstab; } ||
      { rm -f "$fstab"; return 1; }
  fi
  mount -o remount,nosuid,nodev "$dir"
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
  check_path "DIR" "$dir"
  need findmnt df
  dir="$(realpath "$dir")"
  check_path "DIR" "$dir"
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
  local dir="$1" file="${3:-}" owner group bytes
  check_path "DIR" "$dir"
  refuse_symlink "DIR" "$dir"
  if [ -n "$file" ]; then
    check_path "FILE" "$file"
    refuse_symlink "FILE" "$file"
  fi
  need_root "making"
  need mkfs.xfs losetup findmnt fallocate numfmt mount setpriv awk
  bytes="$(bytes_of "$2")"
  # A computer's disk is 8G: a smaller store holds none.
  [ "$bytes" -ge $((8 * 1024 * 1024 * 1024)) ] || die "a store is 8G at least, the size of one computer's disk: $2 is less"
  dir="$(realpath -m "$dir")"
  file="$(realpath -m "${file:-$dir.xfs}")"
  check_path "DIR" "$dir"
  check_path "FILE" "$file"
  refuse_symlink "DIR" "$dir"
  refuse_symlink "FILE" "$file"
  owner="${SUDO_UID:-$(id -u)}"
  group="${SUDO_GID:-$(id -g)}"

  [ ! -L "$file" ] && [ ! -e "$file" ] || die "$file is already there: a store is never made over a file"
  if [ -L "$dir" ]; then
    die "$dir is a symbolic link"
  elif [ -d "$dir" ]; then
    [ "$(findmnt -n -o TARGET --target "$dir")" != "$dir" ] || die "$dir already has a file system mounted on it"
    [ -z "$(ls -A "$dir")" ] || die "$dir holds files: move them away, make the store, and move them back"
  else
    [ ! -e "$dir" ] || die "$dir is not a directory"
    folder "$dir" "$owner" "$group"
  fi
  [ ! -L "$dir" ] && [ -d "$dir" ] || die "$dir is not a directory"
  folder "$(dirname "$file")" "$owner" "$group"

  # Root's, and private from its first moment: whoever opens it before it is reads the whole store,
  # keys and all, for as long as they hold it open. Nothing put at that name meanwhile is taken for it.
  [ ! -L "$file" ] || die "$file is a symbolic link"
  (umask 077 && set -C && : >"$file") || die "$file could not be made"
  # The whole size is allocated now: the store never finds the drive full under it later.
  fallocate -l "$bytes" "$file" || { rm -f "$file"; die "the drive has no room for a store of $2"; }
  mkfs.xfs -q -m reflink=1 "$file" || { rm -f "$file"; die "mkfs.xfs could not make the store"; }

  # In fstab, so the store is mounted again after a restart; nofail, so a lost file does not
  # stop the machine from starting.
  local fields
  fields="$(fstab_field "$file") $(fstab_field "$dir")"
  if ! grep -qsF "$fields " /etc/fstab; then
    # A last line with no end would take this one onto itself, and lose both.
    [ ! -s /etc/fstab ] || [ -z "$(tail -c 1 /etc/fstab)" ] || echo >>/etc/fstab
    echo "$fields xfs $mount_options 0 0" >>/etc/fstab
  fi
  mount "$dir" || die "the store was made at $file and could not be mounted on $dir"
  refuse_symlink "DIR" "$dir"
  [ "$(findmnt -n -o TARGET --mountpoint "$dir" 2>/dev/null || true)" = "$dir" ] ||
    die "$dir is not where the store is mounted"
  [ "$(findmnt -n -o FSTYPE --mountpoint "$dir" 2>/dev/null || true)" = xfs ] ||
    die "$dir is not mounted as xfs"
  # The line may be there from an earlier store at the same place.
  secure "$file" "$dir" || die "the store is mounted on $dir, and not with nosuid and nodev"
  # Keep the mounted root private to root while probing reflink, then hand it to owner:group
  # without following symlinks.
  set_dir_owner_mode "$dir" 0 0 0700 || die "could not lock permissions on $dir"

  # Asked of the file system itself, as the engine asks it.
  : >"$dir/.ravine-reflink-probe.src"
  dd if=/dev/zero of="$dir/.ravine-reflink-probe.src" bs=4096 count=1 status=none
  cp --reflink=always "$dir/.ravine-reflink-probe.src" "$dir/.ravine-reflink-probe.dst" ||
    die "the store is mounted on $dir and shares no blocks: this kernel's XFS has no reflink"
  rm -f "$dir/.ravine-reflink-probe.src" "$dir/.ravine-reflink-probe.dst"

  set_dir_owner_mode "$dir" "$owner" "$group" 0700 || die "could not set ownership on $dir"

  echo "made a store of $bytes bytes at $file, mounted on $dir"
  status "$dir"
}

# The size of the XFS mounted on DIR, which its file may be longer than: a growth cut short left it so.
store_bytes() {
  xfs_info "$1" | sed -n 's/^data .*bsize=\([0-9]*\) *blocks=\([0-9]*\).*/\1 \2/p' | {
    read -r size blocks && echo $((size * blocks))
  }
}

grow() {
  local dir size loop file before after target now length held room
  check_path "DIR" "$1"
  refuse_symlink "DIR" "$1"
  need_root "growing"
  need xfs_growfs xfs_info losetup blockdev findmnt fallocate truncate flock numfmt df awk mount
  dir="$(realpath "$1")"
  check_path "DIR" "$dir"
  loop="$(loop_of "$dir")"
  file="$(cat "/sys/block/${loop#/dev/}/loop/backing_file")"
  check_path "FILE" "$file"
  [ ! -L "$file" ] && [ -f "$file" ] || die "the store's file $file is not there"
  # The lock `ravine store grow` takes, held to the end: one growth measures and changes the file at a
  # time.
  exec 9<"$file"
  flock 9
  secure "$file" "$dir" || echo "linux-setup-xfs-store: $dir could not be mounted with nosuid and nodev, and is grown as it is" >&2
  before="$(df -B1 --output=size "$dir" | tail -n 1 | tr -d ' ')"
  length="$(stat -c %s "$file")"
  held="$(blockdev --getsize64 "$loop")"
  now="$(store_bytes "$dir")" || die "xfs_info does not say how large the store on $dir is"
  size="$2"
  if [[ "$size" == +* ]]; then
    target=$((now + $(bytes_of "${size#+}")))
  else
    target="$(bytes_of "$size")"
  fi
  [ "$target" -gt "$now" ] || die "the store is $now bytes: $2 does not make it larger"

  # The file first, every block of the growth allocated; then the loop device reads its new
  # size, and XFS takes all of the device. Computers keep running.
  if [ "$target" -gt "$length" ]; then
    # Asked before: an allocation that does not fit takes all the room that is left, and every other
    # program of the machine then has none until it is given back.
    room="$(df -B1 --output=avail "$file" | tail -n 1 | tr -d ' ')"
    [ $((target - length)) -le "$room" ] || die "the drive has no room for a store of $target bytes: the store is as it was"
    fallocate -l "$target" "$file" || {
      # What it took is given back, unless the loop device has it already.
      [ "$(blockdev --getsize64 "$loop")" != "$held" ] || [ "$held" -gt "$length" ] || truncate -s "$length" "$file"
      die "the drive has no room for a store of $target bytes: the store is as it was"
    }
  fi
  losetup -c "$loop"
  xfs_growfs "$dir" >/dev/null
  after="$(df -B1 --output=size "$dir" | tail -n 1 | tr -d ' ')"
  [ "$after" -gt "$before" ] || die "the file is $target bytes and the file system did not grow: run it again"
  echo "the store's file: $length -> $(stat -c %s "$file") bytes"
  echo "the file system:  $before -> $after bytes"
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  [ $# -ge 2 ] || usage
  case "$1" in
    init) [ $# -eq 3 ] || [ $# -eq 4 ] || usage; init "$2" "$3" "${4:-}" ;;
    grow) [ $# -eq 3 ] || usage; grow "$2" "$3" ;;
    status) [ $# -eq 2 ] || usage; status "$2" ;;
    *) usage ;;
  esac
fi
