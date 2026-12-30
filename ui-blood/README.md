# Ravine's interface in Blood

This folder is a [Blood](https://github.com/anomalyco/blood) package. Blood is a programming
language, and its `ui` packages draw native windows without linking Swift or SwiftUI.

Ravine builds those packages from its own fork,
[`amontlabs/blood`](https://github.com/amontlabs/blood). Its `ravine` branch is an upstream release
plus Ravine's commits. [`RAVINE.md`](https://github.com/amontlabs/blood/blob/ravine/RAVINE.md) in
the fork lists each change and where it stands upstream.

| Path | Holds | Edited by hand? |
|---|---|---|
| `PIN` | The fork's tag, the commit that tag points to, and the compiler version | No, `bump.sh` writes it |
| `package.blood` | The package and its dependencies | Yes, except `toolchain`, `url` and `rev`, which `bump.sh` writes |
| `package.lock` | The commit and hash of each package | No, `blood pkg lock` writes it |
| `resources/Fonts/` | All four bundled IBM Plex `.woff2` fonts and `OFL.txt` | Only when updating fonts |
| `resources/BLOOD_NOTICES.txt` | Blood MIT notice, pinned fork metadata, and IBM Plex OFL note | No for tag/commit lines (`bump.sh` updates them) |
| `src/theme.blood` | Colors, sizes, geometry and interface text | Yes |
| `src/main.blood` | The windows: what each shows, and one turn of them | Yes |
| `src/app.blood`, `src/reads.blood`, `src/jobs.blood` | Window state, engine queries, and actions on this Mac and its servers | Yes |
| `src/trace.blood`, `src/app_trace.blood`, `src/hot_query.blood` | Always-on secret-safe flight recorder, runtime invariant sentinels, and live `lint`/`a11y`/`metrics` queries | Yes |
| `mac/` | macOS-specific AppKit, CoreText and Metal code (`ravine_mac.h` documents each function) | Yes |
| `Scripts/dev-hot.sh`, `Scripts/dev-ctl.sh` | Native hot-reload dev session (real VMs by default) and agent control CLI (`status`, `dump`, `lint`, `a11y`, `metrics`, `reload`, `restart`, `trace`, `logs`, `bundle`) | Yes |
| `Scripts/build-blood-app.sh` | Builds debug or release `RavineBlood.app` / `Ravine.app` bundles | Yes |
| `Scripts/release-dmg.sh` | Builds, signs, notarizes, staples and verifies a release DMG | Yes |
| `Scripts/test-blood-bundle.sh` | Self-tests packaging guards, font relocation, `bump.sh`, and DMG checks | Yes |
| `lib/` | Staged engine client library and header from `app/.zig-out` (git-ignored) | No, `Scripts/build-blood-app.sh` fills it |
| `dist/` | Built `.app` bundles and `.dmg` images (git-ignored) | No, `Scripts/build-blood-app.sh` and `release-dmg.sh` write here |

## Set up Blood on macOS

Run these commands from the repository root. You need Xcode with the Metal toolchain, Zig 0.17.1
and Node.js 26. Unpack [Blood 0.0.22](https://github.com/anomalyco/blood/releases/tag/v0.0.22)
and keep the compiler beside its license files.

`tools/ci/install-blood.sh` checks the compiler version and the fork commit against
[`PIN`](PIN). Run it once before development to fetch the fork if needed. You can skip this
step for the app build, which calls the installer itself.

| Tool | Where the installer looks, in order |
|---|---|
| Compiler | `BLOOD` (path to the executable), `$cache/blood-0.0.22/blood`, `blood` on `PATH`, then `.worktrees/toolchain/blood-0.0.22/blood` |
| Fork | `BLOOD_FORK_SRC` (path to the checkout), `$cache/blood-fork-<commit>`, then `.worktrees/blood-fork` |

`$cache` means `$RUNNER_TOOL_CACHE` when set and `~/.cache/ravine-tools` otherwise.
All linked worktrees share the main checkout's `.worktrees/` folder. If its fork has moved
past the pin, the installer stages the pinned commit in the cache and leaves the checkout alone.

## Run and inspect the app

Run one command from the repository root for a live hot-reload session with real VMs and full tracing:

```sh
ui-blood/Scripts/dev-hot.sh
```

With no arguments, `dev-hot.sh`:
- starts `ravine-engine` with `--driver helper` and the VM runtime in `app/.vm-out` (rebuilding `app/.zig-out` automatically when `engine/` changes),
- stores persistent dev VMs and an isolated encrypted secret vault (`--keychain-file`, never touching your macOS Keychain) under `~/.ravine-dev/<8-hex>`,
- enables `RAVINE_TRACE=full` from second 0 and keeps the last 10 runs under `ui-blood/.blood-dev/runs/` (`trace.jsonl` dumps, rotating `trace.events.jsonl` event stream, `app.log`, `engine.log`, `build.log`, `dev.log`, `build-last.json`, and `crash-<n>.json`),
- publishes `ui-blood/.blood-dev/session.json` (kept with `phase: "ended"` after quit for post-mortem inspection), and
- cleanly stops dev VMs on quit (pass `--keep-vms` to leave them running, `--keychain-in-memory` for ephemeral secrets, `--engine mock` for pre-seeded mock computers, `--engine none` to attach to an existing engine, `--live-data` to point at your real Ravine data, or `--clean` to discard cached dev builds while keeping `runs/`, `session.json` and `session-traced.json`).

Interactive hotkeys in the `dev-hot.sh` terminal: `r` reloads UI, `R` rebuilds and restarts the host, `s` writes a fresh dump, `q` quits cleanly.

### Agent-autonomous debugging loop (`dev-ctl` + LCU)

While `dev-hot.sh` is running (or right after a quit/crash), agents inspect and drive the live session directly with `ui-blood/Scripts/dev-ctl.sh` — never ask the owner to press hotkeys or paste PIDs, logs, or dumps:

```sh
ui-blood/Scripts/dev-ctl.sh status           # Live or post-mortem status, PIDs, gen, last build/errors
ui-blood/Scripts/dev-ctl.sh dump --lint      # Fresh C-resident state+ring dump + live layout/contrast lint
ui-blood/Scripts/dev-ctl.sh a11y             # Live AX tree, duplicate IDs, orphaned focus check
ui-blood/Scripts/dev-ctl.sh metrics          # Live node/style counts, turn time, broken invariants
ui-blood/Scripts/dev-ctl.sh trace -n 50      # Tail/filter trace.events.jsonl (--cat, --failures, --last, --since-reload)
ui-blood/Scripts/dev-ctl.sh logs app -n 100  # Tail app, engine, build, or dev logs
ui-blood/Scripts/dev-ctl.sh reload           # Wait for live UI to match disk & paint frame_ready
ui-blood/Scripts/dev-ctl.sh restart engine   # Restart app, host, or engine cleanly
ui-blood/Scripts/dev-ctl.sh bundle           # Save a self-contained diagnostic bundle & summary.md
```

Fatal signals (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`, and `SIGFPE`) write a `ravine_mac.crash` line to the trace and re-raise on the default disposition so macOS generates a `.ips` crash report (note: macOS caps stored `.ips` reports per process name at 25, past which `ips` in `crash-<n>.json` stays `null` until macOS resets the limit). A Blood panic raises no signal: it exits with status 101 (`_exit(101)`) and leaves no such line, so look for its message in `logs app` and for `code: 101` in `crash-<n>.json`.

For live GUI clicks and screenshots via LCU, approve `ui-blood/dist/RavineBloodDev.app` once with Touch ID (`~/.local/share/lcu/current/bin/lcu apps allow ui-blood/dist/RavineBloodDev.app`), check `dev-ctl.sh status` confirms `session.app.pid` is alive, and target `ravine.*` accessibility identifiers.

For a signed debug bundle with a trace, run `ui-blood/Scripts/launch-traced.sh --engine mock --build` (or `--engine local` for real VMs via `--driver helper`). It publishes `ui-blood/.blood-dev/session-traced.json` so `dev-ctl.sh --traced status|dump|trace|logs|bundle` works against it too. Standalone debug builds (`RavineBlood.app` debug) opened from Finder auto-trace to `~/Library/Logs/Ravine/ravine-debug.jsonl` when `RAVINE_TRACE` is unset (`RAVINE_TRACE=off` disables it; release builds never auto-trace).

## Check and test

```sh
tools/ci/check.sh blood-check             # Check the package and lint src/.
tools/ci/check.sh blood-refusals          # Run the compiler refusals and source scan.
tools/ci/check.sh blood-shim-tests        # Test the macOS shims and hot reload host.
tools/ci/check.sh blood-tests             # Run all Blood suites on macOS.
tools/ci/check.sh blood-app-bundle        # Build and verify the signed app.
tools/ci/check.sh blood-linux-shim-tests  # Run on Linux or macOS with cc and Zig.
```

The Linux shims need no Blood compiler. On Linux they use Clang if available, then `cc`.
Set `CC` to choose another C compiler.

`ui-blood/Scripts/e2e-live.sh` runs a Blood probe against an isolated test engine, then checks
the signed app's trace against a second engine. It checks both processes for leaks. Pass
`--skip-app` to run only the probe or `--rebuild` to rebuild the engine and app first.

The visual check renders 18 screens in light and dark mode without opening a window. It writes
36 Retina PNGs and `manifest.json` to the output folder. The installer finds the compiler and
fork under the main checkout's `.worktrees/` automatically. You need no environment variables.

```sh
ui-blood/Scripts/visual-regression.sh --out-dir "$HOME/Pictures/Ravine"
ui-blood/Scripts/visual-regression.sh --screen 02-workspace-record   # Fast single-screen Dark+Light check
```

The check tests layout and contrast, then compares the decoded pixels with
[`e2e/visual_baseline.json`](e2e/visual_baseline.json). After reviewing an intentional visual
change, run the command again with `--update-baseline` and commit the updated file.

<details>
<summary>Verify that an empty grid and histogram fail the check</summary>

This test corrupts a temporary copy of the baseline. It also checks that the renderer leaves
an unrelated PNG in the output folder untouched.

```sh
(
  set -eu
  out="$(mktemp -d)"
  trap 'rm -rf "$out"' EXIT
  echo sentinel > "$out/42-unrelated.png"
  node -e '
    const baseline = require("./ui-blood/e2e/visual_baseline.json");
    baseline.frames[0].grid_r = [];
    baseline.frames[0].lum_hist = [];
    console.log(JSON.stringify(baseline));
  ' > "$out/invalid.json"
  if ui-blood/Scripts/visual-regression.sh --out-dir "$out" --baseline "$out/invalid.json" 2>"$out/errors"; then
    exit 1
  fi
  grep -F 'grid_r must contain 160 finite numbers' "$out/errors"
  grep -F 'lum_hist must contain 16 finite numbers' "$out/errors"
  test "$(cat "$out/42-unrelated.png")" = sentinel
)
```

</details>

Each `src/*_tests.blood` file is a test suite, and several can run at once. `src/live_tests.blood`
starts `ravine-engine` from `app/.zig-out` against an isolated folder under `/tmp` with in-memory
secrets and hidden windows.

`refusals/check.sh` verifies that `blood check` rejects every mistake in `refusals/` around linear
secret bytes (dropping them, using them twice, printing them, or reading them outside
`src/secret.blood`) and around what the window records of itself (`src/trace.blood`), whose events
hold no text. It then scans the sources for what the compiler accepts, such as `std.hot`, bytes given
to the recorder outside `src/trace.blood`, or a fixed array or text/byte field in `src/trace.blood`.

`mac/shim_tests.m` tests `mac/` on its own; its top comment gives the compile and run commands.
`Scripts/test-blood-bundle.sh` verifies shell syntax, font layout, `bump.sh` lockstep, release
preflight guards, inside-out signing checks, and `release-dmg.sh` guards without needing network
access or Apple Developer ID certificates.

To stage the engine client library for a single suite, run
`ui-blood/Scripts/build-blood-app.sh --engine --stage-only`. Run direct `blood` commands from
`ui-blood/` so Blood finds `package.blood`. Use a separate `--db <dir>` for each checkout.

## Build the app

### Local debug build

```sh
ui-blood/Scripts/build-blood-app.sh
```

This builds `ui-blood/dist/RavineBlood.app` (bundle ID `com.amontlabs.ravine.blood`) with the engine,
precompiled `ravine_materials.metallib`, all four IBM Plex fonts, and third-party notices inside,
signs it ad hoc inside-out, verifies the signature and hypervisor entitlement, and checks that
`Contents/MacOS/Ravine` links only macOS system libraries and zero Swift or SwiftUI libraries.

Pass `--product-name Ravine` to build `ui-blood/dist/Ravine.app` (`com.amontlabs.ravine`),
`--bundle-id <id>` to override `CFBundleIdentifier`, or `--engine` to rebuild the engine first.

Debug and release builds both seal the pinned commit's `std/` into a fresh `BLOOD_STD_STORE`.
They run `blood pkg fetch --offline` against a local mirror of the fork to fill a private
`BLOOD_PKG_CACHE`. The build ignores inherited values of both variables.

`RavineBlood.app` uses `com.amontlabs.ravine.blood`, so macOS stores its preferences separately
from `Ravine.app` (`com.amontlabs.ravine`). Both share the engine data directory; set `RAVINE_DATA`
to test against an isolated folder. Without the VM runtime in `app/.vm-out` (staged by
`vm/stage.sh`), a debug app opens but creates no Linux computer. A stale `app/.linux-x86_64-out`
whose `.source` hash does not match the current tree is skipped in debug builds; set
`RAVINE_BUNDLE_LINUX=1` to require a fresh Linux server bundle in debug.

### Production release build and notarized DMG

Stage the macOS VM runtime and Linux x86_64 server payload first:

```sh
vm/stage.sh --target darwin-arm64
app/Scripts/stage-linux-server.sh
```

Build a hardened, Developer ID signed release app directly:

```sh
RAVINE_SIGN_IDENTITY=auto \
RAVINE_ENGINE_PROVISIONING_PROFILE=~/.config/ravine/profiles/RavineEngine.provisionprofile \
  ui-blood/Scripts/build-blood-app.sh release --product-name Ravine
```

Or build, package into a compressed UDZO DMG with an `/Applications` symlink, notarize, staple,
verify with `spctl`, and generate the `.sha256` checksum in one command:

```sh
ui-blood/Scripts/release-dmg.sh --product-name Ravine
```

`release-dmg.sh` also accepts `--product-name RavineBlood` (default), `--app <path.app>`,
`--skip-build`, `--skip-notarize`, `--version <X.Y.Z>`, `--build-number <N>`, `--out <path.dmg>`,
`--identity <id|auto>`, and `--notary-profile <name>` (default `ravine-notary`). For CI, set
`RAVINE_NOTARY_KEY`, `RAVINE_NOTARY_KEY_ID`, and `RAVINE_NOTARY_ISSUER` to authenticate with an App
Store Connect API key instead of a Keychain profile.

Release mode enforces the same fail-closed guards as `app/Scripts/bundle-app.sh`:

- Release builds always rebuild `engine/` in `safe` mode (unless `RAVINE_SKIP_ENGINE_LIB=1` is set)
  and verify that `ravine --version` matches the release version.
- The release version must match `.version` in `engine/build.zig.zon` and must not already be
  tagged at an earlier commit. `CFBundleShortVersionString`, `CFBundleVersion`, and
  `RavineConfiguration` are stamped into both the outer `Contents/Info.plist` and
  `Contents/Helpers/RavineEngine.app/Contents/Info.plist`.
- `RAVINE_BUNDLE_*` overrides are forbidden, `app/.vm-out` must pass
  `vm/stage.sh --target darwin-arm64 --check` with pinned `libkrun` (never local), and
  `app/.linux-x86_64-out` must pass `app/Scripts/stage-linux-server.sh --check` and match
  `--source-hash`.
- Developer ID signing embeds the `com.amontlabs.ravine.engine` provisioning profile and Data
  Protection Keychain entitlements into `Contents/Helpers/RavineEngine.app` (via
  `RAVINE_ENGINE_PROVISIONING_PROFILE` or `RAVINE_ENGINE_PROVISIONPROFILE`), signs every library,
  helper, nested app, and outer bundle strictly inside-out with `--options runtime --timestamp`
  (never `--deep`), runs `verify_hardened_bundle`, and verifies zero Swift or SwiftUI links in
  `otool -L Contents/MacOS/Ravine`.

## Fork workflow and `RAVINE.md` ledger

Ravine tracks every patch on top of upstream Blood in
[`RAVINE.md`](https://github.com/amontlabs/blood/blob/ravine/RAVINE.md) on the `ravine` branch of
`amontlabs/blood` (mirroring `vm/libkrun/`). Before tagging a new release in the fork, record each
commit and its upstream status in `RAVINE.md`, push an annotated tag named
`ravine-v<version>-r<N>`, and pin it in this repository:

```sh
ui-blood/bump.sh ravine-v0.0.22-r5
```

`bump.sh` checks that the tag exists on the remote via `git ls-remote --tags`, resolves its target
commit before modifying any file, atomically updates `PIN`, `package.blood`, `package.lock` (via
`blood pkg lock`), and `resources/BLOOD_NOTICES.txt`, and restores all four files if any step
fails (preserving backups if rollback itself fails). Tags follow `ravine-v<major>.<minor>.<patch>-r<N>`
(matching `tools/ci/install-blood.sh`); `--upstream-tag v<version>` optionally cross-checks the
embedded upstream version. To pin a commit before pushing its remote tag, pass
`--allow-unreleased --commit <40-hex-sha>` (it queries the remote and refuses both unreachable
remotes and existing tags at a different commit) and re-run `ui-blood/bump.sh <tag>` once the tag
is published.

`ui-blood/bump.sh --check` runs offline with no Blood binary and fails if `PIN`, `package.blood`,
`package.lock`, and `resources/BLOOD_NOTICES.txt` disagree or reference a local checkout. Pass
`--check --verify-remote` to also confirm the remote tag still points to `BLOOD_FORK_COMMIT`.

### Developing against a local fork checkout

With a checkout of `amontlabs/blood` beside this repository:

```sh
ui-blood/bump.sh --local-blood ../blood      # re-run after each commit in ../blood
export BLOOD_PKG_ALLOW_LOCAL=1
```

`package.blood` and `package.lock` then point at the local checkout's `HEAD`, and `package.blood`
carries a `// LOCAL BLOOD:` marker that `bump.sh --check` rejects before commit. Return to the
pinned fork tag with:

```sh
ui-blood/bump.sh --reset
```

## Fonts and third-party notices

All four bundled IBM Plex fonts and their SIL Open Font License live directly under
`ui-blood/resources/Fonts/` so Blood builds and visual tests have no dependency on `app/Sources/`:

- `ibm-plex-sans-400-normal.woff2`
- `ibm-plex-mono-400-normal.woff2`
- `ibm-plex-mono-500-normal.woff2`
- `ibm-plex-mono-400-italic.woff2`
- `OFL.txt`

`app/Resources/THIRD_PARTY_NOTICES.txt` is hashed by `vm/stage.sh` into `vm/release-sums.sha256`
and is never edited for Blood changes. Instead, `ui-blood/resources/BLOOD_NOTICES.txt` holds Blood's
MIT license, pinned fork tag and commit, and the IBM Plex OFL note. When `build-blood-app.sh`
assembles an app bundle, it concatenates `app/Resources/THIRD_PARTY_NOTICES.txt`,
`ui-blood/resources/BLOOD_NOTICES.txt`, and the Blood toolchain archive's `THIRD-PARTY-NOTICES.md`
and `UNICODE-LICENSE.txt` into `Contents/Resources/THIRD_PARTY_NOTICES.txt`.
