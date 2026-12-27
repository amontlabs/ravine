#!/usr/bin/env bash
# Focused security tests for engine/scripts/linux-setup-xfs-store.sh (F-01):
# proves control-character / newline injection in DIR/FILE and symlink targets are refused,
# and verifies fd-based O_NOFOLLOW ownership/mode helpers reject symlinks without touching targets.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/linux-setup-xfs-store.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ravine-xfs-store-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# 1. Newline / CR / control-character injection in DIR and FILE is refused up front across commands.
bad_nl=$'/var/lib/ravine\n/dev/sda /evil ext4 defaults 0 0'
bad_cr=$'/var/lib/ravine\r/evil'
bad_tab=$'/var/lib/ravine\tevil'

for bad in "$bad_nl" "$bad_cr" "$bad_tab"; do
  if bash "$script" init "$bad" 8G >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not contain control characters' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: init accepted control char in DIR" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
  if bash "$script" init "$tmp/clean-dir" 8G "$bad" >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not contain control characters' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: init accepted control char in FILE" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
  if bash "$script" grow "$bad" 16G >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not contain control characters' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: grow accepted control char in DIR" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
  if bash "$script" status "$bad" >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not contain control characters' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: status accepted control char in DIR" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
done

# 2. fstab_field itself refuses control characters (defense in depth) and escapes spaces/backslashes.
if bash -c 'source "$1"; fstab_field "$2"' _ "$script" "$bad_nl" >"$tmp/out" 2>"$tmp/err" ||
  ! grep -Fq 'must not contain control characters' "$tmp/err"; then
  echo "test-linux-setup-xfs-store.sh: fstab_field accepted newline injection" >&2
  exit 1
fi
escaped="$(bash -c 'source "$1"; fstab_field "$2"' _ "$script" '/a b\c')"
if [ "$escaped" != '/a\040b\134c' ]; then
  echo "test-linux-setup-xfs-store.sh: unexpected fstab_field escaping: $escaped" >&2
  exit 1
fi

# 3. Symlink targets (including with trailing slash or dangling) are refused up front by init and grow.
real_dir="$tmp/real-dir"
mkdir -p "$real_dir"
chmod 755 "$real_dir"
real_file="$tmp/real-file"
printf 'keep\n' >"$real_file"
chmod 644 "$real_file"

ln -s "$real_dir" "$tmp/dir-link"
ln -s "$real_file" "$tmp/file-link"
ln -s "$tmp/nonexistent" "$tmp/dangling-link"

for link in "$tmp/dir-link" "$tmp/dir-link/" "$tmp/dangling-link"; do
  if bash "$script" init "$link" 8G >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not be a symbolic link' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: init accepted symlink DIR ($link)" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
done

for link in "$tmp/file-link" "$tmp/dangling-link"; do
  if bash "$script" init "$tmp/new-store" 8G "$link" >"$tmp/out" 2>"$tmp/err" ||
    ! grep -Fq 'must not be a symbolic link' "$tmp/err"; then
    echo "test-linux-setup-xfs-store.sh: init accepted symlink FILE ($link)" >&2
    cat "$tmp/err" >&2
    exit 1
  fi
done

if bash "$script" grow "$tmp/dir-link" 16G >"$tmp/out" 2>"$tmp/err" ||
  ! grep -Fq 'must not be a symbolic link' "$tmp/err"; then
  echo "test-linux-setup-xfs-store.sh: grow accepted symlink DIR" >&2
  cat "$tmp/err" >&2
  exit 1
fi

# 4. set_dir_owner_mode and set_file_owner_mode refuse symlinks (never modifying target permissions)
#    and succeed on real directories/files.
uid="$(id -u)"
gid="$(id -g)"

if bash -c 'source "$1"; set_dir_owner_mode "$2" "$3" "$4" 0700' _ "$script" "$tmp/dir-link" "$uid" "$gid" >/dev/null 2>&1; then
  echo "test-linux-setup-xfs-store.sh: set_dir_owner_mode followed symlink" >&2
  exit 1
fi
if bash -c 'source "$1"; set_file_owner_mode "$2" "$3" "$4" 0600' _ "$script" "$tmp/file-link" "$uid" "$gid" >/dev/null 2>&1; then
  echo "test-linux-setup-xfs-store.sh: set_file_owner_mode followed symlink" >&2
  exit 1
fi

# Verify target modes were NOT altered when symlink calls failed.
target_dir_mode="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$real_dir")"
target_file_mode="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$real_file")"
if [ "$target_dir_mode" != "0o755" ] || [ "$target_file_mode" != "0o644" ]; then
  echo "test-linux-setup-xfs-store.sh: symlink target mode changed ($target_dir_mode, $target_file_mode)" >&2
  exit 1
fi

# Verify real directory and file succeed and take the requested mode.
bash -c 'source "$1"; set_dir_owner_mode "$2" "$3" "$4" 0700' _ "$script" "$real_dir" "$uid" "$gid"
bash -c 'source "$1"; set_file_owner_mode "$2" "$3" "$4" 0600' _ "$script" "$real_file" "$uid" "$gid"
after_dir_mode="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$real_dir")"
after_file_mode="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$real_file")"
if [ "$after_dir_mode" != "0o700" ] || [ "$after_file_mode" != "0o600" ]; then
  echo "test-linux-setup-xfs-store.sh: real target mode not updated ($after_dir_mode, $after_file_mode)" >&2
  exit 1
fi

echo "test-linux-setup-xfs-store.sh: all checks passed"
