# Shared macOS Developer ID signing and verification helpers sourced by
# app/Scripts/bundle-app.sh and app/Scripts/release-dmg.sh.

# Extracts valid "Developer ID Application:" identities from `security find-identity -v -p codesigning`
# output read on stdin. Emits unique "<40-hex-sha1><TAB><display-name>" lines.
parse_developer_id_identities() {
  awk '
    match($0, /^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"(Developer ID Application:[^"]+)"/) {
      line = substr($0, RSTART, RLENGTH)
      sub(/^[[:space:]]*[0-9]+\)[[:space:]]+/, "", line)
      hash = substr(line, 1, 40)
      name = substr(line, 41)
      sub(/^[[:space:]]*"/, "", name)
      sub(/"$/, "", name)
      if (!(hash in seen)) {
        seen[hash] = 1
        printf "%s\t%s\n", hash, name
      }
    }
  '
}

# Resolves a requested signing identity ("", "-", "auto", or an explicit name/SHA-1).
# Sets RAVINE_RESOLVED_SIGN_ID (passed to `codesign --sign`) and
# RAVINE_RESOLVED_SIGN_LABEL (for human-readable messages).
resolve_sign_identity() {
  local requested="${1:--}"
  local caller="${2:-signing}"

  if [[ -z "$requested" || "$requested" == "-" ]]; then
    RAVINE_RESOLVED_SIGN_ID="-"
    RAVINE_RESOLVED_SIGN_LABEL="ad-hoc (-)"
    return 0
  fi

  if [[ "$requested" != "auto" ]]; then
    RAVINE_RESOLVED_SIGN_ID="$requested"
    RAVINE_RESOLVED_SIGN_LABEL="$requested"
    return 0
  fi

  local raw matches=()
  raw="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && matches+=("$line")
  done < <(printf '%s\n' "$raw" | parse_developer_id_identities)

  if [[ ${#matches[@]} -eq 0 ]]; then
    echo "$caller: no valid Developer ID Application identity found in Keychain." >&2
    echo "$caller: create one in Xcode -> Settings -> Accounts -> Manage Certificates -> '+' -> Developer ID Application." >&2
    return 1
  fi

  if [[ ${#matches[@]} -gt 1 ]]; then
    echo "$caller: multiple Developer ID Application identities found; set RAVINE_SIGN_IDENTITY to one of:" >&2
    local item h n
    for item in "${matches[@]}"; do
      h="${item%%	*}"
      n="${item#*	}"
      echo "  $h  \"$n\"" >&2
    done
    return 1
  fi

  RAVINE_RESOLVED_SIGN_ID="${matches[0]%%	*}"
  RAVINE_RESOLVED_SIGN_LABEL="${matches[0]#*	}"
  return 0
}

sign_library() {
  local identity="$1"
  local identifier="$2"
  local target="$3"

  if [[ "$identity" == "-" ]]; then
    codesign --force --sign - "$target"
  else
    codesign --force --timestamp --identifier "$identifier" --sign "$identity" "$target"
  fi
}

sign_executable() {
  local identity="$1"
  local identifier="$2"
  local target="$3"
  local entitlements="${4:-}"

  local args=(--force)
  if [[ "$identity" != "-" ]]; then
    args+=(--options runtime --timestamp --identifier "$identifier")
  fi
  if [[ -n "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  args+=(--sign "$identity" "$target")
  codesign "${args[@]}"
}

sign_bundle() {
  local identity="$1"
  local bundle="$2"

  if [[ "$identity" == "-" ]]; then
    codesign --force --sign - "$bundle"
  else
    codesign --force --options runtime --timestamp --sign "$identity" "$bundle"
  fi
}

# Strict verification for Developer ID signed bundles: checks deep signature integrity,
# Hardened Runtime and secure timestamp on every executable in Contents/MacOS/ and
# Contents/Helpers/, absence of forbidden debug/DYLD entitlements (`who-can-call-the-engine-v2`),
# and preservation of `com.apple.security.hypervisor` on ravine-helper.
verify_hardened_bundle() {
  local bundle="$1"
  local caller="${2:-signing}"

  codesign --verify --deep --strict --verbose=2 "$bundle"

  local bin info ents forbidden
  for bin in "$bundle/Contents/MacOS/"* "$bundle/Contents/Helpers/"*; do
    [[ -f "$bin" ]] || continue
    info="$(codesign -dvv "$bin" 2>&1)"
    if ! printf '%s\n' "$info" | grep -Eq 'flags=.*\(runtime\)'; then
      echo "$caller: missing Hardened Runtime flag on $bin" >&2
      return 1
    fi
    if ! printf '%s\n' "$info" | grep -Eq '^Timestamp='; then
      echo "$caller: missing secure timestamp on $bin" >&2
      return 1
    fi
    ents="$(codesign -d --entitlements - --xml "$bin" 2>/dev/null || true)"
    for forbidden in \
      com.apple.security.get-task-allow \
      com.apple.security.cs.allow-dyld-environment-variables \
      com.apple.security.cs.disable-library-validation; do
      if printf '%s\n' "$ents" | grep -Fq "$forbidden"; then
        echo "$caller: forbidden entitlement $forbidden present on $bin" >&2
        return 1
      fi
    done
  done

  local lib
  for lib in "$bundle/Contents/Frameworks/"*.dylib; do
    [[ -f "$lib" ]] || continue
    info="$(codesign -dvv "$lib" 2>&1)"
    if ! printf '%s\n' "$info" | grep -Eq '^Timestamp='; then
      echo "$caller: missing secure timestamp on $lib" >&2
      return 1
    fi
  done

  if [[ -f "$bundle/Contents/MacOS/ravine-helper" ]]; then
    ents="$(codesign -d --entitlements - --xml "$bundle/Contents/MacOS/ravine-helper" 2>/dev/null || true)"
    if ! printf '%s\n' "$ents" | grep -Fq "com.apple.security.hypervisor"; then
      echo "$caller: ravine-helper is missing com.apple.security.hypervisor entitlement" >&2
      return 1
    fi
  fi
}
