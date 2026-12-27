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
# Sets RAVINE_RESOLVED_SIGN_ID (passed to `codesign --sign`),
# RAVINE_RESOLVED_SIGN_LABEL (for human-readable messages), and
# RAVINE_RESOLVED_TEAM_ID (10-char Apple Team ID if parsed from the identity name, else empty).
resolve_sign_identity() {
  local requested="${1:--}"
  local caller="${2:-signing}"

  RAVINE_RESOLVED_TEAM_ID=""

  if [[ -z "$requested" || "$requested" == "-" ]]; then
    RAVINE_RESOLVED_SIGN_ID="-"
    RAVINE_RESOLVED_SIGN_LABEL="ad-hoc (-)"
    return 0
  fi

  local raw
  raw="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  if [[ "$requested" != "auto" ]]; then
    RAVINE_RESOLVED_SIGN_ID="$requested"
    RAVINE_RESOLVED_SIGN_LABEL="$requested"
    # If the requested identity matches one of the Keychain Developer ID entries (by SHA-1 or name),
    # extract its Team ID so provisioning profile validation checks the team.
    local line h n
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      h="${line%%	*}"
      n="${line#*	}"
      if [[ "$requested" == "$h" || "$requested" == "$n" ]]; then
        RAVINE_RESOLVED_SIGN_LABEL="$n"
        if [[ "$n" =~ \(([A-Z0-9]{10})\)$ ]]; then
          RAVINE_RESOLVED_TEAM_ID="${BASH_REMATCH[1]}"
        fi
        break
      fi
    done < <(printf '%s\n' "$raw" | parse_developer_id_identities)
    if [[ -z "$RAVINE_RESOLVED_TEAM_ID" && "$requested" =~ \(([A-Z0-9]{10})\)$ ]]; then
      RAVINE_RESOLVED_TEAM_ID="${BASH_REMATCH[1]}"
    fi
    return 0
  fi

  local matches=()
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
  if [[ "$RAVINE_RESOLVED_SIGN_LABEL" =~ \(([A-Z0-9]{10})\)$ ]]; then
    RAVINE_RESOLVED_TEAM_ID="${BASH_REMATCH[1]}"
  fi
  return 0
}

# Validates a macOS Developer ID provisioning profile for `com.amontlabs.ravine.engine`.
# Sets RAVINE_ENGINE_PROFILE_PATH, RAVINE_ENGINE_TEAM_ID and RAVINE_ENGINE_APP_ID on success.
validate_engine_provisionprofile() {
  local profile="$1"
  local expected_team="${2:-}"

  [[ -f "$profile" ]] || return 1

  local tmp_plist
  tmp_plist="$(mktemp "${TMPDIR:-/tmp}/ravine-profile.XXXXXX.plist")"
  if ! security cms -D -i "$profile" >"$tmp_plist" 2>/dev/null; then
    rm -f "$tmp_plist"
    return 1
  fi

  local app_id team_id all_devices
  app_id="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$tmp_plist" 2>/dev/null || true)"
  team_id="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" "$tmp_plist" 2>/dev/null || true)"
  all_devices="$(/usr/libexec/PlistBuddy -c "Print :ProvisionsAllDevices" "$tmp_plist" 2>/dev/null || true)"
  rm -f "$tmp_plist"

  [[ "$all_devices" == "true" ]] || return 1
  [[ "$team_id" =~ ^[A-Z0-9]{10}$ ]] || return 1
  [[ "$app_id" == "${team_id}.com.amontlabs.ravine.engine" ]] || return 1
  if [[ -n "$expected_team" && "$team_id" != "$expected_team" ]]; then
    return 1
  fi

  RAVINE_ENGINE_PROFILE_PATH="$profile"
  RAVINE_ENGINE_TEAM_ID="$team_id"
  RAVINE_ENGINE_APP_ID="$app_id"
  return 0
}

# Locates a valid Developer ID provisioning profile for `com.amontlabs.ravine.engine` so signed
# builds can access the macOS Data Protection Keychain (`secret-values-v2`).
resolve_engine_provisionprofile() {
  local expected_team="${1:-}"
  local caller="${2:-signing}"

  RAVINE_ENGINE_PROFILE_PATH=""
  RAVINE_ENGINE_TEAM_ID=""
  RAVINE_ENGINE_APP_ID=""

  if [[ -n "${RAVINE_ENGINE_PROVISIONPROFILE:-}" ]]; then
    if validate_engine_provisionprofile "$RAVINE_ENGINE_PROVISIONPROFILE" "$expected_team"; then
      return 0
    fi
    echo "$caller: invalid RAVINE_ENGINE_PROVISIONPROFILE: $RAVINE_ENGINE_PROVISIONPROFILE" >&2
    echo "$caller: expected a Developer ID (ProvisionsAllDevices=true) profile for com.amontlabs.ravine.engine${expected_team:+ (team $expected_team)}" >&2
    return 1
  fi

  local default_profile="$HOME/.config/ravine/profiles/RavineEngine.provisionprofile"
  if validate_engine_provisionprofile "$default_profile" "$expected_team"; then
    return 0
  fi

  local dir candidate
  for dir in "$HOME/.config/ravine/profiles" "$HOME/Library/MobileDevice/Provisioning Profiles"; do
    [[ -d "$dir" ]] || continue
    for candidate in "$dir"/*.provisionprofile; do
      [[ -f "$candidate" ]] || continue
      if validate_engine_provisionprofile "$candidate" "$expected_team"; then
        return 0
      fi
    done
  done

  echo "$caller: no Developer ID provisioning profile found for com.amontlabs.ravine.engine${expected_team:+ (team $expected_team)}." >&2
  echo "$caller: Developer ID signed ravine-engine requires a provisioning profile for the Data Protection Keychain." >&2
  echo "$caller: place the profile at ~/.config/ravine/profiles/RavineEngine.provisionprofile or set RAVINE_ENGINE_PROVISIONPROFILE." >&2
  return 1
}

write_engine_entitlements() {
  local team_id="$1"
  local app_id="$2"
  local out_plist="$3"

  if [[ ! "$team_id" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "signing: invalid Apple Team ID: $team_id" >&2
    return 1
  fi
  if [[ ! "$app_id" =~ ^[A-Z0-9]{10}\.[A-Za-z0-9.-]+$ ]]; then
    echo "signing: invalid application identifier: $app_id" >&2
    return 1
  fi

  cat >"$out_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>${app_id}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${team_id}</string>
	<key>keychain-access-groups</key>
	<array>
		<string>${app_id}</string>
	</array>
</dict>
</plist>
EOF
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
  local entitlements="${3:-}"

  local args=(--force)
  if [[ "$identity" != "-" ]]; then
    args+=(--options runtime --timestamp)
  fi
  if [[ -n "$entitlements" ]]; then
    args+=(--entitlements "$entitlements")
  fi
  args+=(--sign "$identity" "$bundle")
  codesign "${args[@]}"
}

# Strict verification for Developer ID signed bundles: checks deep signature integrity,
# Hardened Runtime and secure timestamp on every executable in Contents/MacOS/,
# Contents/Helpers/ and Contents/Helpers/RavineEngine.app/Contents/MacOS/,
# absence of forbidden debug/DYLD entitlements (`who-can-call-the-engine-v2`),
# Data Protection Keychain provisioning on RavineEngine.app (`secret-values-v2`),
# and preservation of `com.apple.security.hypervisor` on ravine-helper.
verify_hardened_bundle() {
  local bundle="$1"
  local caller="${2:-signing}"

  local engine_bundle="$bundle/Contents/Helpers/RavineEngine.app"
  local req
  for req in \
    "$bundle/Contents/MacOS/Ravine" \
    "$bundle/Contents/MacOS/ravine-helper" \
    "$bundle/Contents/MacOS/gvproxy" \
    "$bundle/Contents/Helpers/ravine" \
    "$engine_bundle/Contents/MacOS/ravine-engine"; do
    if [[ ! -f "$req" || ! -x "$req" ]]; then
      echo "$caller: bundle is missing required executable $req" >&2
      return 1
    fi
  done
  for req in \
    "$bundle/Contents/Frameworks/libkrun.dylib" \
    "$bundle/Contents/Resources/Image"; do
    if [[ ! -s "$req" ]]; then
      echo "$caller: bundle is missing required VM runtime asset $req" >&2
      return 1
    fi
  done

  codesign --verify --deep --strict --verbose=2 "$engine_bundle"
  codesign --verify --deep --strict --verbose=2 "$bundle"

  local bin info ents forbidden
  for bin in \
    "$bundle/Contents/MacOS/"* \
    "$bundle/Contents/Helpers/"* \
    "$engine_bundle/Contents/MacOS/"*; do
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
    if ! ents="$(codesign -d --entitlements - --xml "$bin" 2>/dev/null)"; then
      echo "$caller: failed to inspect entitlements on $bin" >&2
      return 1
    fi
    for forbidden in \
      com.apple.security.get-task-allow \
      com.apple.security.cs.allow-dyld-environment-variables \
      com.apple.security.cs.disable-library-validation \
      com.apple.security.cs.disable-executable-page-protection \
      com.apple.security.cs.allow-unsigned-executable-memory \
      com.apple.security.cs.debugger; do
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

  if ! ents="$(codesign -d --entitlements - --xml "$bundle/Contents/MacOS/ravine-helper" 2>/dev/null)"; then
    echo "$caller: failed to inspect entitlements on ravine-helper" >&2
    return 1
  fi
  if ! printf '%s\n' "$ents" | grep -Fq "com.apple.security.hypervisor"; then
    echo "$caller: ravine-helper is missing com.apple.security.hypervisor entitlement" >&2
    return 1
  fi

  local engine_bin="$engine_bundle/Contents/MacOS/ravine-engine"
  if [[ ! -f "$engine_bundle/Contents/embedded.provisionprofile" ]]; then
    echo "$caller: RavineEngine.app is missing Contents/embedded.provisionprofile" >&2
    return 1
  fi
  if ! ents="$(codesign -d --entitlements - --xml "$engine_bin" 2>/dev/null)"; then
    echo "$caller: failed to inspect entitlements on ravine-engine" >&2
    return 1
  fi
  if ! printf '%s\n' "$ents" | grep -Fq "keychain-access-groups"; then
    echo "$caller: ravine-engine is missing keychain-access-groups entitlement" >&2
    return 1
  fi
  if ! printf '%s\n' "$ents" | grep -Fq "com.apple.application-identifier"; then
    echo "$caller: ravine-engine is missing com.apple.application-identifier entitlement" >&2
    return 1
  fi

  local linux_res="$bundle/Contents/Resources/linux_x86_64"
  if [[ -d "$linux_res" ]]; then
    local lf
    for lf in ravine ravine-engine ravine-helper libkrun.so gvproxy vmlinux; do
      if [[ ! -s "$linux_res/$lf" ]]; then
        echo "$caller: Contents/Resources/linux_x86_64 is missing $lf" >&2
        return 1
      fi
      if [[ -x "$linux_res/$lf" ]]; then
        echo "$caller: Contents/Resources/linux_x86_64/$lf must be non-executable (0644) for notarization" >&2
        return 1
      fi
    done
  fi
}
