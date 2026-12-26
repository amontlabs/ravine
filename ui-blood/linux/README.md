# Ravine Linux Desktop Host Shim (`ui-blood/linux/`)

C11 + WGSL Linux desktop host backend for `RavineBlood`, mirroring all 32 FFI entry points and event tags of [`ui-blood/mac/ravine_mac.h`](../mac/ravine_mac.h) on top of Blood's Linux Wayland/X11 + wgpu Vulkan + HarfBuzz/FreeType host (`pkg/ui/linux/`).

## Files

| File | Role |
|---|---|
| `ravine_linux.h` | Public C11/C23 FFI header declaring `ravine_linux_*`, platform-neutral `ravine_host_*` forwarders, event tags, bitfields, and the exact ABI compatibility table with `ravine_mac.h`. |
| `ravine_linux_internal.h` | Shared internal synchronization, POSIX pipe/sleep/clock, no-SIGPIPE write, and JSON escaping helpers. |
| `materials.wgsl` | Pixel-exact WGSL port of `ui-blood/mac/shell_shim.m`'s Metal materials (`rv_raised`, `rv_recess`, `rv_ridge`) matching `pkg/ui/linux/shaders.wgsl.inc`'s `QuadInst`, `FrameUniforms`, `ClipRect`, `QuadVOut`, and `@group(0)` bindings `0, 1, 3`. |
| `recipe_linux.c` | Bounded POSIX recipe runner (`pipe2`, `fork`, `setpgid(0, 0)`, Linux `PR_SET_PDEATHSIG(SIGKILL)`, `execve`, `poll` + `pidfd_open`, `waitid(..., WNOWAIT)`, repeated `kill(-pgid, SIGKILL)`). Enforces the 200-minute default policy (`RAVINE_RECIPE_TIMEOUT_MS`), singular/non-scientific timeout formatting, rolling 4096-byte UTF-8 tail, and `EMFILE`/`ENFILE` pipe-exhaustion safety. |
| `secret_linux.c` | Locked, zero-malloc secret input buffer using anonymous `mmap` + `mlock` + Linux `MADV_DONTDUMP`, explicit volatile zeroize on backspace/delete/take/clear/hide/close, single trailing newline strip + multi-line rejection (`RAVINE_LINUX_SECRET_LINES`), UTF-8 codepoint-boundary cursor editing, and clipboard copy disabled by design. |
| `text_pane_linux.c` | Read-only selectable UTF-8 text pane with lossy U+FFFD sanitization for truncated logs, selection preservation across unchanged updates, clipboard copy hook, incremental case-insensitive search, and Escape/Tab/Shift-Tab focus resigning. |
| `shell_shim_linux.c` | 256-entry event ring buffer + wake descriptor (`eventfd` on Linux, `pipe` fallback on POSIX), async-signal-safe `SIGUSR1` `0600` `O_NOFOLLOW` `fstat`-verified 1s rate-limited JSONL state dump, `org.freedesktop.portal.Settings` & `org.kde.StatusNotifierItem` runtime `dlopen("libsystemd.so.0")` bridge with headless fallback, detached `setsid()` `ravine-engine` launcher (`ravine_launcher_resolve`), XDG folder/preference storage, Fontconfig font registration, and material shader hook. |
| `preview_linux.c` | Isolated out-of-process `ravine-preview-linux` helper launcher + stdin proxy-lock JSON protocol (`WebKitNetworkSession` HTTP CONNECT proxy with failover disabled, `WebKitUserContentFilterStore` loopback rule list, link preview & WebRTC disabled, per-computer partitioned storage + safe no-symlink sweep, RFC 9562 v8 SHA-256 `preview_store` UUID derivation, and process-group teardown). |
| `linux_shim_tests.c` | Standalone C11 test suite exercising every module natively and under sanitizers. |

## Build and Verify

Run the C11 unit test suite natively (plain, `-O2`, and ASan+UBSan):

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

Cross-compile every Linux translation unit for `x86_64-linux-musl` with zero warnings:

```sh
for f in recipe_linux.c secret_linux.c text_pane_linux.c shell_shim_linux.c preview_linux.c linux_shim_tests.c; do
  zig cc -target x86_64-linux-musl -std=c11 -Wall -Wextra -Werror -c "ui-blood/linux/$f" -o "/tmp/${f%.c}.o"
done
```

Compile with `libravine_client` enabled (`-DRAVINE_LINUX_WITH_CLIENT=1`) when linking against the staged engine client library from `engine/include/ravine_client.h`.
