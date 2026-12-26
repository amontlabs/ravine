# The Mac app

This folder holds `Ravine.app`, the Mac app, and the scripts that build it, run it with tracing on
and let an agent drive it.

## What is here

| Where | Holds |
|---|---|
| `Sources/CRavineClient` | The C interface to the engine's client library, `libravine_client.a` |
| `Sources/RavineClient` | `PresenterHandle`, server setup, CLI linking and the Swift wire models over `libravine_client.a` |
| `Sources/RavineAppCore` | `PresenterBridge`, `FleetStore`, `WindowState`, the view models and `AppTracer` |
| `Sources/RavineAppUI` | Pure AppKit views (no SwiftUI), `AppKitTracer` and the accessibility identifiers |
| `Sources/RavineApp` | The `@main` entry point, which only starts the app |
| `Scripts/build-engine-lib.sh` | Builds the engine's library and `ravine-engine` into `app/.zig-out` |
| `Scripts/stage-linux-server.sh` | Cross-compiles the Linux x86_64 server binaries and stages the 6-file Linux payload into `app/.linux-x86_64-out` |
| `Scripts/bundle-app.sh` | Builds `app/.build/Ravine.app` (ad hoc by default, or Developer ID signed) |
| `Scripts/release-dmg.sh` | Builds a Developer ID signed, notarized and stapled release DMG |
| `Scripts/launch-traced.sh` | Starts `Ravine.app` with tracing on and data of its own |
| `Tests/RavineLegacyFFI` | Test-only handle client (`LiveRavineClient`, `RavineClientHandle`, `RavineLibrary`) kept out of `Ravine.app` |
| `Tests/RavineClientTests` | Tests of `RavineClient` and the C library |
| `Tests/RavineAppTests` | Tests of `PresenterBridge`, `FleetStore`, `WindowState`, the view models and the AppKit views |
| `Tests/RavineE2ETests` | Tests that run `PresenterBridge` and `WindowState` against a real engine program |
| `Tests/RavineTestSupport` | Helpers the test targets share |

## Build and test

```sh
app/Scripts/bundle-app.sh debug
```

This builds `app/.build/Ravine.app` with `ravine-helper` (signed with the hypervisor entitlement)
under `Contents/MacOS/`, `ravine-engine` wrapped in `Contents/Helpers/RavineEngine.app` (so signed
releases embed a Developer ID provisioning profile for the macOS Data Protection Keychain), `ravine`
under `Contents/Helpers/` (avoiding a case-insensitive APFS collision with `Contents/MacOS/Ravine`),
and `Contents/Resources/THIRD_PARTY_NOTICES.txt`. Run `vm/stage.sh` first to stage the pinned Mac
VM runtime (`libkrun.dylib`, `gvproxy` and the arm64 Linux `Image`) into `app/.vm-out/`, and run
`app/Scripts/stage-linux-server.sh` to stage the pinned Linux x86_64 server payload (`ravine`,
`ravine-engine`, `ravine-helper`, `libkrun.so`, `gvproxy` and `vmlinux`) into
`app/.linux-x86_64-out/`; release builds (`bundle-app.sh release`) fail if any asset in either
directory is missing, or was staged from an older source tree. The bundle is signed
ad hoc, and its bundle identifier is `com.amontlabs.ravine`.

When `Ravine.app` opens and no engine listens on its data folder, it starts the bundled
`ravine-engine` detached in its own session (`--managed-by-app`) so running computers outlive the
app (`processes`). When you quit `Ravine.app` with zero active computers, it stops that
app-launched engine cleanly through `engine.stop`; with active computers, it prompts whether to
keep them running in the background or stop them and quit (configurable in Settings `⌘,`,
`quitting-the-mac-app`). If
`ravine-helper` and all three bundled VM runtime assets (`Image`, `libkrun.dylib` and `gvproxy`) —
or an existing base disk (`$RAVINE_BASE_DISK`, `<data>/base/disk.raw` or
`Contents/Resources/disk.raw`) — are present, it starts the engine with `--driver helper` and
prefers signed app-bundle runtime assets over `<data>/base/` (developer overrides `RAVINE_KERNEL`,
`RAVINE_LIBKRUN` and `RAVINE_GVPROXY` still win). When `<data>/base/disk.raw` does not exist yet,
`ravine-engine` downloads the pinned Ubuntu arm64 image, verifies its SHA-256, converts it to
whole-disk ext4 and prepares it offline on the first Linux computer creation. Set
`RAVINE_NO_AUTOSTART_ENGINE=1` to disable automatic launch (as `launch-traced.sh` does).

On a fresh checkout, `swift test` needs the engine's library first:

```sh
app/Scripts/build-engine-lib.sh
```

Its tests against an engine on a real socket, in every test target, also need the mock engine,
`ravine-e2e-engine`:

```sh
(cd engine && zig build e2e-engine --prefix ../app/.zig-out)
```

Then:

```sh
(cd app && swift test)
(cd app && swift test --filter RavineAppTests)
```

The second command runs one test target.

## Signed releases and notarization

Development builds (`bundle-app.sh debug`) sign ad hoc. To build a signed, notarized DMG for
distribution outside the Mac App Store:

1. Create a `Developer ID Application` certificate in Xcode (`Settings -> Accounts -> Manage
   Certificates -> + -> Developer ID Application`) so it is stored in your login Keychain.
2. Register the Explicit App ID `com.amontlabs.ravine.engine`, download its **Developer ID**
   provisioning profile, and save it at `~/.config/ravine/profiles/RavineEngine.provisionprofile`
   (or set `RAVINE_ENGINE_PROVISIONPROFILE`). `bundle-app.sh` embeds it into
   `Contents/Helpers/RavineEngine.app` so Developer ID builds can store secrets in the macOS Data
   Protection Keychain.
3. Store Apple notarization credentials under the `ravine-notary` Keychain profile once (an App Store
   Connect Team Key or an App-Specific Password from [account.apple.com](https://account.apple.com)):

   ```sh
   xcrun notarytool store-credentials "ravine-notary" \
     --key "/path/to/AuthKey_<KEY_ID>.p8" \
     --key-id "<KEY_ID>" \
     --issuer "<ISSUER_ID>"
   ```

4. Stage the Mac VM runtime and Linux x86_64 server payload, then build the DMG:

   ```sh
   vm/stage.sh
   app/Scripts/stage-linux-server.sh
   app/Scripts/release-dmg.sh
   ```

`release-dmg.sh` picks the `Developer ID Application` identity in Keychain automatically, signs
every bundled binary inside-out with Hardened Runtime (`--options runtime`) and a secure timestamp,
checks that no debug or DYLD entitlements are present, creates and signs
`app/.build/Ravine-<version>-arm64.dmg` with a matching `.sha256` file, submits it to Apple
notarization, staples the ticket and runs `spctl` Gatekeeper verification.

Pass `--version 0.1.0` to stamp `CFBundleShortVersionString` in the built bundle without editing
`app/Resources/Info.plist`, or `--skip-notarize` to test signing and packaging locally. In CI, set
`RAVINE_NOTARY_KEY`, `RAVINE_NOTARY_KEY_ID` and `RAVINE_NOTARY_ISSUER` to use an App Store Connect
API key instead of a Keychain profile.

To sign `Ravine.app` alone without packaging a DMG:

```sh
RAVINE_SIGN_IDENTITY=auto app/Scripts/bundle-app.sh release
```

## Tracing

`AppTracer` records what the app does with its input, focus, panels and store. It is off, and
does no work, until `RAVINE_TRACE` turns it on. `RAVINE_TRACE` takes one of these values:

| Value | What it does |
|---|---|
| `debug`, `1`, `true`, `on` or `yes` | Keeps a ring buffer of recent events, runs the invariant checks and prints to standard error |
| `full` or `all` | Does the same and also writes every event to the trace file as one JSON line |
| `off`, `0`, `false`, `no` or `disabled` | Turns tracing off |
| A comma-separated list of categories | Traces only those: `input`, `hitTest`, `focus`, `panel`, `store`, `invariants`. For example, `RAVINE_TRACE=focus,panel` |

Any other value turns tracing off.

These variables set where and how much it writes:

| Variable | What it sets | Default |
|---|---|---|
| `RAVINE_TRACE_FILE` | The file for the JSON lines and the state dumps. Setting it alone does not turn tracing on | none |
| `RAVINE_TRACE_MAX_EVENTS` | The most events written, to the file and to standard error together. `0` or `none` removes the limit | `100000` |
| `RAVINE_TRACE_MAX_BYTES` | The most bytes written, to the file and to standard error together. `0` or `none` removes the limit | `67108864` (64 MiB) |
| `RAVINE_TRACE_RING` | How many recent events the ring buffer keeps, from `1` to `4096` | `64` |

The app opens `RAVINE_TRACE_FILE` to append, with mode `0600`, and makes its missing folders with
mode `0700`. It refuses a link, symbolic or hard, a named pipe, a file another user owns and a
file that the group or other users can read. A refused file is reported as `writeFailed` in the
trace, and the app keeps running.

`kill -USR1 <pid>` writes the app's current state, and the app keeps running. This works only
while `RAVINE_TRACE` turns tracing on. With tracing off, the app does not handle `SIGUSR1`, and the
signal ends the app as it does any macOS program. The state goes to `RAVINE_TRACE_FILE`, or to
standard error when `RAVINE_TRACE_FILE` is not set, as with `RAVINE_TRACE=debug`. The app writes at
most one dump a second: a signal that comes sooner is dropped. The dump holds the main window and
its first responder, a summary of its view tree, the shell's panels and the frames of the top
bar's controls, the store, and the ring buffer.

An invariant check that fails does not stop the app. It writes the failure to the trace, adds one
to `failedChecks` and dumps the ring buffer. Each failure has one of these kinds:

| Kind | What failed |
|---|---|
| `assertion` | A condition the code states did not hold |
| `staleOverlayHit` | A panel's backdrop is still in the window once the panel has closed and settled, or a click landed on one after it settled while no panel is open |
| `orphanedFirstResponder` | Keyboard focus is on a view that is hidden (itself or by a view it is part of), detached from the window, in an unrelated window, or in a child window that is hidden or no longer attached |
| `topBarClickIntercepted` | A click inside one of the seven top bar controls (Overview, Switcher, Waiting, SSH, New computer, Jump to, Secrets) went to the window's drag area, to the title bar outside the content, or to a backdrop that has settled |
| `panelLifecycleMismatch` | A short time after a change, the panels or the computer switcher on screen differ from the ones `ShellState` shows |
| `keyWindowLost` | Right after Escape closed a panel, the visible window is no longer the key window while the app is active |
| `secretRedactionViolation` | A secret's value was about to reach the trace |

The trace never holds a secret. While a `SecretField` or an `NSSecureTextField` has the
keyboard focus, `AppTracer` knows it through `setSecretFieldActive`. What is typed then is written
as `<redacted>` in events, in failures and in state dumps. A value under a key that names a
secret, such as `password` or `Secret-Value`, is always written as `<redacted>`, whatever its case
or punctuation.

While a secret's field has the keyboard, the trace does not say how the secret is typed. It
records Escape, Return and Tab, without their modifiers and without whether the key repeats. Any
other key leaves at most one `input.secretInput` event for the whole time the field has the
keyboard, with no count of keys. No change of a modifier key is recorded. A dump of the view tree
lists an `NSSecureTextField` but nothing inside it, and never the width of its editor, which grows
with what is typed.

## Launching the app traced

```sh
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

This builds the app and `ravine-e2e-engine`, starts the engine with a mock driver, then starts the
app with `RAVINE_TRACE=full`. Both use a new data folder, so the owner's computers are never
touched. The script makes that folder under `$ATELIER_TMP` when its path is short enough and
outside the owner's data, else under `/private/tmp`. It prints one `key=value` a line:

```text
app_pid=28320
engine_pid=28315
bundle_id=com.amontlabs.ravine
app_bundle=/path/to/repo/app/.build/Ravine.app
run_dir=/private/tmp/ravine-traced-UDZWeN
data_dir=/private/tmp/ravine-traced-UDZWeN/d
trace_mode=full
trace_file=/private/tmp/ravine-traced-UDZWeN/trace.jsonl
app_log=/private/tmp/ravine-traced-UDZWeN/app.log
engine_log=/private/tmp/ravine-traced-UDZWeN/engine.log
dump_cmd=kill -USR1 28320
stop_cmd=kill 28320 28315
cleanup_cmd=rm -rf /private/tmp/ravine-traced-UDZWeN
```

The app and the engine keep running after the script exits. Run `stop_cmd` to stop them. Then
run `cleanup_cmd`, which removes `run_dir` and nothing else. With `--wait`, the script stays
until the app exits, stops the engine and exits with the app's status. It keeps `run_dir`, so
the trace can still be read.

The script starts `Ravine.app/Contents/MacOS/Ravine` itself, not through `open`, so the app keeps
the environment and the pid the script gives it. Run it from a shell that may start desktop
apps, such as an agent's shell in the `gui` role or the owner's terminal. A restricted shell
cannot start it.

`--engine local` starts the real `ravine-engine` instead. With `--engine none`, the default, the
app connects to an engine already running on its data folder, or waits for one. `--data <dir>`
names the data folder. Its path must be short, whatever `--engine` is: `<dir>/run/engine.sock`
fits in 103 bytes. An accented letter counts as two bytes. `--data` may not name the owner's
data or a folder in it, with any engine, nor a symbolic link to a folder that does not exist,
nor a folder whose `run` or `run/engine.sock` is a symbolic link. `--trace-file` may not name a
file in the owner's data, even with `--live-data`.

`--live-data` uses the owner's own data: `$RAVINE_DATA` when it is set, else
`~/Library/Application Support/Ravine`. It is the only way to the owner's data. Pass it only when
the owner asks. The script refuses `--engine mock` with `--live-data`.

The script finds the owner's data as the disk does, even before the folder exists: through a
link, a name in another case or another Unicode form, or `/System/Volumes/Data`. It guards the
folder under the home the system knows for the user as well as the one under `$HOME`, which may
name another folder.

`--trace` takes the values of `RAVINE_TRACE` above, and the script refuses any other word. With
`--trace off`, the script prints no `dump_cmd`: `SIGUSR1` ends an app that does not trace.

`app/Scripts/launch-traced.sh --help` lists every option.

## Driving the app with LCU

Agents drive `Ravine.app` through LCU (`~/.local/share/lcu/current/bin/lcu`). They do it in the
`gui` role, from `atelier agents`.

LCU controls an app only once the owner allows it. Once `app/.build/Ravine.app` is built, the owner
allows it once by passing the bundle path:

```sh
~/.local/share/lcu/current/bin/lcu apps allow app/.build/Ravine.app
```

Pass the `.app` path rather than `com.amontlabs.ravine`: LCU treats any argument ending in `.app` as a
bundle path, so `com.amontlabs.ravine` fails unless a folder with that name exists. The command reads
`com.amontlabs.ravine` from `Contents/Info.plist` and asks for Touch ID or the login password.
`~/.local/share/lcu/current/bin/lcu apps revoke com.amontlabs.ravine` takes the permission back.

An agent always starts the app with `launch-traced.sh`, on its own data folder, or works on
throwaway `e2e-*` computers. It never drives the owner's own computers unless the owner asks.

To connect from LCU, pass the `app_bundle` path that `launch-traced.sh` printed
(`cua.getApp(app_bundle)`). Several worktrees can hold a built `Ravine.app` with `com.amontlabs.ravine`,
making the bundle identifier ambiguous. Before calling `cua.getApp(app_bundle)`, check that
`app_pid` (and `engine_pid`, if printed) is still running. Otherwise LCU starts an untraced copy
against the default data folder.

LCU finds the app's controls by their accessibility identifiers:

| Identifier | Control |
|---|---|
| `ravine.topBar` | The top bar |
| `ravine.topBar.overview` | The top bar's overview button |
| `ravine.topBar.newComputer` | The top bar's new computer button |
| `ravine.topBar.secrets` | The top bar's secrets button |
| `ravine.topBar.jumpTo` | The top bar's jump to button |
| `ravine.topBar.switcher` | The top bar's computer switcher button |
| `ravine.topBar.waiting` | The top bar's waiting button for other computers |
| `ravine.topBar.sshCopy` | The top bar's SSH copy or SSH setup button |
| `ravine.topBar.sshPopover` | The top bar's SSH setup popover when SSH is not yet enabled |
| `ravine.overview.mode` | The choice of what the overview shows |
| `ravine.overview.newComputer` | The overview's new computer button |
| `ravine.overview.fork.name` | The name field of a new fork |
| `ravine.overview.history` | The list of the History pane |
| `ravine.overview.history.fold` | The button that folds or opens the History pane |
| `ravine.overview.history.filter` | The History pane's filter button |
| `ravine.overview.history.search` | The History pane's search field |
| `ravine.dock.secrets` | The secrets dock |
| `ravine.dock.boundary` | The boundary dock |
| `ravine.panel.secrets.add` | The secrets dock's add button |
| `ravine.panel.secrets.close` | The secrets dock's close button |
| `ravine.panel.secrets.nameField` | The new secret's name field |
| `ravine.panel.secrets.valueField` | The new secret's value field |
| `ravine.panel.secrets.hostsField` | The new secret's hosts field |
| `ravine.panel.secrets.cancelAdd` | The button that cancels adding a secret |
| `ravine.panel.secrets.submitAdd` | The button that adds the secret |
| `ravine.panel.newComputer` | The new computer panel |
| `ravine.panel.newComputer.close` | The new computer panel's close button |
| `ravine.panel.newComputer.nameField` | The new computer's name field |
| `ravine.panel.newComputer.cancel` | The new computer panel's cancel button |
| `ravine.panel.newComputer.create` | The new computer panel's create button |
| `ravine.panel.newComputer.progress` | The new computer panel's base Linux image setup progress |
| `ravine.panel.newComputer.hostPicker` | The new computer panel's server choice, shown once a remote server is added |
| `ravine.panel.hosts` | The servers panel (File, Servers…) |
| `ravine.panel.hosts.close` | The servers panel's close button |
| `ravine.panel.hosts.back` | The servers panel's back button (`< Servers`) |
| `ravine.panel.hosts.thisMac` | The `This Mac` row in the servers panel |
| `ravine.panel.hosts.addServer` | The `+ Add server` button in the servers panel list |
| `ravine.panel.hosts.nameField` | The new server's name field |
| `ravine.panel.hosts.targetField` | The new server's SSH destination field |
| `ravine.panel.hosts.dataDirField` | The new server's remote data folder field |
| `ravine.panel.hosts.add` | The `Check` button on the Add server address step |
| `ravine.panel.hosts.installAndAdd` | The `Install and add`, `Add server`, or `Update and add` button |
| `ravine.panel.hosts.checkAgain` | The `Check again` button in the Add server flow |
| `ravine.panel.hosts.openHost` | The `Open <server>` button after a server becomes live |
| `ravine.panel.hosts.remove` | The `Remove server` button on a server's detail view |
| `ravine.panel.hosts.removeFromMac` | The `Remove from this Mac` button in the remove confirmation |
| `ravine.panel.hosts.uninstall` | The `Uninstall and remove` button in the remove confirmation |
| `ravine.panel.hosts.growStore` | The `Grow store` button on a Linux server's detail view |
| `ravine.panel.hosts.enableSsh` | The `Enable SSH` button under `This Mac` |
| `ravine.panel.hosts.disableSsh` | The `Turn off` SSH button under `This Mac` |
| `ravine.panel.hosts.installCli` | The `Install CLI` button under `This Mac` |
| `ravine.panel.hosts.removeCli` | The `Remove link` CLI button under `This Mac` |
| `ravine.hosts.sidebar` | The list of servers and their computers beside the stage, once a remote server is added |
| `ravine.hosts.sidebar.manage` | The `Servers` button at the bottom of the servers sidebar |
| `ravine.dock.secrets.rootDisclosure` | The line above a remote server's secrets saying its root can read them |
| `ravine.panel.jumpTo` | The jump to panel |
| `ravine.panel.jumpTo.field` | The jump to panel's search field |
| `ravine.switcher.list` | The list of the computer switcher |
| `ravine.toast.overlay` | The layer that shows toasts |
| `ravine.menuBar.deck` | The deck in the menu bar |
| `ravine.settings` | The Settings window (`⌘,`) |

The backdrop behind an open panel has no identifier: it is hidden from accessibility.

## Debugging the app's interface

Focus, window activation, hit testing, menu shortcuts and the hidden title bar depend on the
window server. A script that runs the app's code in its own process, from an agent's shell, does
not get the same events from it. So a bug of this kind is reproduced only in the real app:

1. Build it with `app/Scripts/bundle-app.sh debug`.
2. Start it with `app/Scripts/launch-traced.sh --engine mock --trace full`.
3. Drive the steps of the bug through LCU, in the `gui` role.
4. Run `dump_cmd`, then read the trace file and the dump.

Do not link `app/.build/debug/*.o` into a throwaway `swiftc` script to reproduce such a bug. Do
not send it events with `NSApp.sendEvent` either.

Stop and ask the owner when LCU is missing or not allowed for `Ravine.app`. Do the same when the
bug does not show after two or three tries in the real app. Give the owner the command to run on
their screen:

```sh
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

Ask them to send back the trace file it prints. Name the parts of the code you suspect, with the
file and the line.
