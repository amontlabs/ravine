# Ravine Linux Desktop Host Shim (`ui-blood/linux/`)

C11 + WGSL Linux desktop host backend for `RavineBlood`. It has the 48 FFI entry points and the 13 event tags of [`ui-blood/mac/ravine_mac.h`](../mac/ravine_mac.h), with the same signatures and return codes, on top of Blood's Linux Wayland/X11 + wgpu Vulkan + HarfBuzz/FreeType host (`pkg/ui/linux/`).

## Files

| File | Role |
|---|---|
| `ravine_linux.h` | Public C11/C23 FFI header declaring `ravine_linux_*`, platform-neutral `ravine_host_*` forwarders, event tags, bitfields, and the exact ABI compatibility table with `ravine_mac.h`. |
| `ravine_linux_internal.h` | Shared internal synchronization, POSIX pipe/sleep/clock, no-SIGPIPE write, and JSON escaping helpers. |
| `materials.wgsl` | Pixel-exact WGSL port of `ui-blood/mac/shell_shim.m`'s Metal materials (`rv_raised`, `rv_recess`, `rv_ridge`) matching `pkg/ui/linux/shaders.wgsl.inc`'s `QuadInst`, `FrameUniforms`, `ClipRect`, `QuadVOut`, and `@group(0)` bindings `0, 1, 3`. |
| `recipe_linux.c` | Bounded POSIX recipe runner (`pipe2`, `fork`, `setpgid(0, 0)`, Linux `PR_SET_PDEATHSIG(SIGKILL)`, `execve`, `poll` + `pidfd_open`, `waitid(..., WNOWAIT)`, repeated `kill(-pgid, SIGKILL)`). Enforces the 200-minute default policy (`RAVINE_RECIPE_TIMEOUT_MS`), singular/non-scientific timeout formatting, rolling 4096-byte UTF-8 tail, and `EMFILE`/`ENFILE` pipe-exhaustion safety. `stop_recipe` ends a running recipe through a pipe that wakes the runner at once. |
| `secret_linux.c` | Locked, zero-malloc secret input buffer using anonymous `mmap` + `mlock` + Linux `MADV_DONTDUMP`, explicit volatile zeroize on backspace/delete/take/clear/hide/close, single trailing newline strip + multi-line rejection (`RAVINE_LINUX_SECRET_LINES`), UTF-8 codepoint-boundary cursor editing, and clipboard copy disabled by design. |
| `text_pane_linux.c` | Read-only selectable UTF-8 text pane with lossy U+FFFD sanitization for truncated logs, three styles (wrapped, fixed-width, JSON with the Mac's token colours), selection preservation across unchanged updates, clipboard copy hook, incremental case-insensitive search, and Escape/Tab/Shift-Tab focus resigning. |
| `shell_shim_linux.c` | 256-entry event ring buffer + wake descriptor (`eventfd` on Linux, `pipe` fallback on POSIX), sleep/wake/activation events with a `login1` `PrepareForSleep` watcher, async-signal-safe `SIGUSR1` `0600` `O_NOFOLLOW` `fstat`-verified 1s rate-limited JSONL state dump, `org.freedesktop.portal.Settings` appearance queries through a runtime `dlopen("libsystemd.so.0")` bridge with headless fallback, the tray state that `set_status_item` keeps (the shim does not register an `org.kde.StatusNotifierItem` on the session bus yet, so the desktop shows no tray item), detached `setsid()` `ravine-engine` launcher (`ravine_launcher_resolve`) that tracks the engine it started until it answers, XDG folder/preference storage, Fontconfig font registration, material shader hook, and the wrappers over `libravine_client`'s stateless checks. |
| `preview_linux.c` | Isolated out-of-process `ravine-preview-linux` helper launcher + stdin proxy-lock JSON protocol (`WebKitNetworkSession` HTTP CONNECT proxy with failover disabled, `WebKitUserContentFilterStore` loopback rule list, link preview & WebRTC disabled, per-computer partitioned storage + safe no-symlink sweep, RFC 9562 v8 SHA-256 `preview_store` UUID derivation, process-group teardown, and one watcher thread per helper that makes the wake descriptor readable when the helper ends by itself). |
| `linux_shim_tests.c` | Standalone C11 test suite exercising every module natively and under sanitizers. |

## Entry points

Every entry point of `ravine_mac.h` exists here under two names with the same C signature: `ravine_linux_<name>`, and `ravine_host_<name>`, which forwards to it. `test_abi_full_parity` in `linux_shim_tests.c` reads both headers and fails when a prototype, a parameter name or a constant differs, or when the Mac header gains an entry point this one lacks.

| # | `<name>` | What it does |
|---|---|---|
| 1 | `poll_event` | Takes the next event off the queue: returns its tag and writes its argument to `*arg`. `RAVINE_LINUX_NONE` when the queue is empty. |
| 2 | `open_events` | Returns a descriptor that becomes readable when an event waits. |
| 3 | `register_fonts` | Registers the fonts of a folder with Fontconfig and returns how many it found. |
| 4 | `register_materials` | Registers the three WGSL materials for a window through the material hook. |
| 5 | `configure_main_window` | Records the main window, so that its frame and its closing are tracked. |
| 6 | `install_menus` | Takes the wake descriptor, loads the preferences, reads the desktop's appearance and starts the sleep watcher. |
| 7 | `set_menus` | Sets the computers the menus list and the commands that are enabled. |
| 8 | `set_appearance` | Keeps the look (system, dark or light) and posts `APPEARANCE`. |
| 9 | `answer_quit` | Answers a quit that was asked for. Returns 1 when one was waiting. |
| 10 | `set_status_item` | Keeps how many computers wait and whether the engine is connected, which is what the tray item will show once the shim registers one. |
| 11 | `configure_deck` | Records the deck window. |
| 12 | `secret_show` | Shows the locked secret field at a place in a window. |
| 13 | `secret_focus` | Gives the secret field the keyboard. |
| 14 | `secret_resign` | Takes the keyboard away from the secret field. |
| 15 | `secret_hide` | Hides the secret field and zeroes what it held. |
| 16 | `secret_take` | Hands over the bytes of the secret and empties the field, whatever the outcome. |
| 17 | `text_pane_show` | Shows read-only text, wrapped or fixed-width. |
| 18 | `text_pane_show_styled` | Shows read-only text in one of three styles: `PANE_WRAP`, `PANE_MONO`, or `PANE_JSON`, which colours JSON tokens for texts of up to 16384 bytes. |
| 19 | `text_pane_hide` | Hides the text pane. |
| 20 | `preview_open` | Opens a preview window on a computer's port through the proxy-locked helper. Returns 0 and keeps no helper when no thread can be started to watch for the helper's end. |
| 21 | `preview_allow` | Replaces the ports a preview may reach. |
| 22 | `preview_close` | Closes one preview. |
| 23 | `preview_close_all` | Closes every preview. |
| 24 | `preview_sweep` | Removes the web data of every computer whose store UUID is not in the given list. A store that an open preview uses is kept. |
| 25 | `preview_store` | Writes the UUID of the web data of a computer in a history. |
| 26 | `clock` | Returns the time in nanoseconds since 1970 and writes how many seconds the local clock is ahead of UTC. |
| 27 | `utc_offset_at` | Returns how many seconds east of UTC the local timezone was at a given Unix epoch second (DST-accurate). |
| 28 | `key_char` | Returns the character a key code types with no modifier in the current keyboard layout, 0 for none. |
| 29 | `folder` | Writes the path of the data, resources or programs folder. |
| 30 | `quit_choice` | Returns what quitting does while computers are active: 0 asks, 1 leaves them running, 2 stops them. |
| 31 | `keep_quit_choice` | Saves that choice. |
| 32 | `history_height` | Returns the saved height of the Overview history split, or `fallback` when none is saved. |
| 33 | `set_history_height` | Saves a height. One that is not finite or not above 0 is ignored. |
| 34 | `start_engine` | Starts `ravine-engine` detached on a data folder. Returns 0 when an engine already runs there, or when the engine this process started has not answered and is still alive. It also returns 0, and starts no engine, when no thread can be started to wait for the engine's end. |
| 35 | `engine_answered` | Tells the shim the engine it started is live. A later `stop_unconnected_engine` then leaves it alone. |
| 36 | `stop_unconnected_engine` | Sends `SIGTERM` to the engine this process started, if that engine has not answered and has not ended. Returns 1 when it sent the signal. |
| 37 | `run_recipe` | Runs `ravine computers setup` on a worker thread and posts `RECIPE_DONE` when it ends. |
| 38 | `recipe_is_running` | Returns 1 while a recipe runs. |
| 39 | `stop_recipe` | Asks the running recipe to stop: `SIGTERM` to its process group, then `SIGKILL`. The recipe ends with `RECIPE_DONE` 0 and the error "The recipe was stopped." Does nothing when no recipe runs. |
| 40 | `recipe_error` | Writes why the last recipe failed. |
| 41 | `text_check` | Checks a text of one `RAVINE_TEXT_*` kind. |
| 42 | `hosts_infer_name` | Suggests a server name from an SSH target. |
| 43 | `version_info` | Writes the client library's version JSON. |
| 44 | `extension_files_check` | Checks the files an extension manifest names. |
| 45 | `extension_refusal_about` | Writes the sentence that explains one refusal of a manifest. |
| 46 | `trace_mask` | Returns the event kinds that `RAVINE_TRACE` records, or 0 when tracing is off. |
| 47 | `trace_event` | Records one JSON event of a recorded kind, and writes a dump when asked to. |
| 48 | `trace_state` | Keeps the app's state for the next dumps, and checks that the native views on screen are the ones the app means to show. |

`text_check` and `extension_files_check` return 0 when nothing is refused. When they refuse, they return the byte length of the reason and write it to `out` if it fits in `cap`, so a buffer that is too small never reads as "valid". They return `UINT64_MAX` on invalid arguments or an internal error. The three other wrappers return the byte length they wrote, or 0.

### Without `libravine_client`

The five wrappers call `libravine_client` only when the shim is compiled with `-DRAVINE_LINUX_WITH_CLIENT=1`. Without it nothing can be checked, so `text_check` and `extension_files_check` return `UINT64_MAX` and the three others return 0.

## Events

`poll_event` returns one of these tags. The numbers are those of `ravine_mac.h`, and each tag also has a `RAVINE_HOST_` and a `RAVINE_MAC_` name.

| Tag | Name | Argument |
|---|---|---|
| 1 | `RAVINE_LINUX_APPEARANCE` | Dark, more-contrast and less-motion bits, with the chosen look in bits 8 and 9. |
| 2 | `RAVINE_LINUX_REOPEN` | 0. The app was activated again from the desktop or its launcher. |
| 3 | `RAVINE_LINUX_QUIT` | 1 when the session logs out or shuts down. `answer_quit` answers it. |
| 4 | `RAVINE_LINUX_STATUS_ITEM` | 0. The tray item was clicked. |
| 5 | `RAVINE_LINUX_SECRET_KEY` | Return 13, Escape 27, Tab 9 or Shift-Tab 25 in the secret field. |
| 6 | `RAVINE_LINUX_SECRET_FOCUS` | 1 when the secret field takes the keyboard, 0 when it loses it. |
| 7 | `RAVINE_LINUX_SECRET_LINES` | 0. Text of several lines was pasted in the secret field and refused. |
| 8 | `RAVINE_LINUX_PANE_KEY` | Escape 27, Tab 9 or Shift-Tab 25 in the text pane. |
| 9 | `RAVINE_LINUX_PREVIEW_CLOSED` | The preview whose window the person closed. The wake descriptor becomes readable when the helper ends, so a loop that sleeps on it gets this event without waiting for another one. |
| 10 | `RAVINE_LINUX_RECIPE_DONE` | 1 when the recipe succeeded, 0 when it failed, timed out or was stopped. |
| 11 | `RAVINE_LINUX_WILL_SLEEP` | 0. The machine is about to sleep. |
| 12 | `RAVINE_LINUX_DID_WAKE` | 0. The machine woke. |
| 13 | `RAVINE_LINUX_BECAME_ACTIVE` | 0. One of the app's windows took the keyboard. |

Tags 32 to 41 are the menu commands, from `RAVINE_LINUX_NEW_COMPUTER` to `RAVINE_LINUX_QUIT_OTHER`.

The queue holds 256 events and follows the Mac's rules. An appearance replaces an appearance that is last in the queue, and a sleep, wake or activation event replaces one of the same tag that is last in the queue. When the queue is full, a quit, a closed preview, a finished recipe or a sleep, wake or activation event takes the place of the oldest ordinary event. If there is no ordinary event, it takes the place of the oldest sleep, wake or activation event. A quit, a closed preview and a finished recipe are never dropped for another event.

### Sleep, wake and activation

`install_menus` starts a thread that listens for `PrepareForSleep` from `org.freedesktop.login1` on the system bus. `PrepareForSleep(true)` posts `WILL_SLEEP` and `PrepareForSleep(false)` posts `DID_WAKE`. The thread uses the `libsystemd.so.0` the shim already loads with `dlopen`, so the binary links no D-Bus library. It does not start when `DBUS_SESSION_BUS_ADDRESS` is unset or empty, when `libsystemd.so.0` is missing, or when the system bus cannot be reached. `ravine_linux_sleep_watch_active()` tells whether it is listening.

The windowing host reports focus with `ravine_linux_note_app_active(bool)`. `BECAME_ACTIVE` is posted each time the value goes from false to true. A host with another source of power events, or a test, calls `ravine_linux_note_sleep(bool)`.

## Preferences

`$XDG_CONFIG_HOME/ravine/prefs.conf` (`~/.config/ravine/prefs.conf` without `XDG_CONFIG_HOME`) holds one `key=value` per line:

| Key | Values |
|---|---|
| `appearance` | `system`, `dark` or `light` |
| `quit_behavior` | `ask`, `keep_running` or `stop_computers` |
| `history_height` | The Overview history height in points, as a plain decimal such as `312.5`. Written once a height is set. |
| `history_auto` | `false` once a height is set. Any other value, or no line, means the height is automatic and `history_height` is not used. |

## Linking from Blood

`ui-blood/package.blood` has a `linux: Link` block that compiles the five shim sources with `-DRAVINE_LINUX_WITH_CLIENT=1` and links `libravine_client` from `ui-blood/lib/`. Blood uses it only for Linux targets.

A Linux build does not link yet. `MacSys` in `ui-blood/src/presenter.blood` binds 47 of the 48 entry points, each to `ravine_mac_<name>`. It leaves out `install_menus`, which `open_events` calls itself. An `extern service` function takes one symbol name, the same for every OS. The Linux shim exports all 48 entry points as `ravine_linux_<name>` and `ravine_host_<name>`, so the 47 symbols that `MacSys` binds stay undefined on Linux. The presenter and both shims have to agree on one name per entry point first. `ravine_host_<name>` exists for that: the presenter would bind it, `ffi.symbols` would list `"ravine_host_*"`, and the Mac shim would export it too.

## Build and Verify

`tools/ci/check.sh blood-linux-shim-tests` runs the suite in four native builds (plain, `-O2`, ASan+UBSan, and `-DRAVINE_LINUX_WITH_CLIENT=1` against the mocks in the test file) and links static `x86_64-linux-musl` and `aarch64-linux-musl` binaries with `zig cc`.

Run the tests from this folder, which is where they look for `materials.wgsl` and `../mac/ravine_mac.h`:

```sh
cd ui-blood/linux
cc -std=c11 -Wall -Wextra -Werror \
  linux_shim_tests.c shell_shim_linux.c recipe_linux.c secret_linux.c text_pane_linux.c preview_linux.c \
  -lpthread -lm -o /tmp/linux_shim_tests && /tmp/linux_shim_tests

cc -std=c11 -O2 -Wall -Wextra -Werror \
  linux_shim_tests.c shell_shim_linux.c recipe_linux.c secret_linux.c text_pane_linux.c preview_linux.c \
  -lpthread -lm -o /tmp/linux_shim_tests_o2 && /tmp/linux_shim_tests_o2

cc -std=c11 -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -Wall -Wextra -Werror \
  linux_shim_tests.c shell_shim_linux.c recipe_linux.c secret_linux.c text_pane_linux.c preview_linux.c \
  -lpthread -lm -o /tmp/linux_shim_tests_asan && /tmp/linux_shim_tests_asan
```

These commands are clean with Clang. GCC 13 also reports `-Wformat-truncation` on path-building `snprintf` calls, so add `-Wno-format-truncation` when `cc` is GCC.

Cross-compile every Linux translation unit for `x86_64-linux-musl` with zero warnings:

```sh
for f in recipe_linux.c secret_linux.c text_pane_linux.c shell_shim_linux.c preview_linux.c linux_shim_tests.c; do
  zig cc -target x86_64-linux-musl -std=c11 -Wall -Wextra -Werror -c "ui-blood/linux/$f" -o "/tmp/${f%.c}.o"
done
```

Compile with `libravine_client` enabled (`-DRAVINE_LINUX_WITH_CLIENT=1`) when linking against the staged engine client library from `engine/include/ravine_client.h`.
