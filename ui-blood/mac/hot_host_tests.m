// Native unit and real-dylib reload tests for `mac/hot_host.m`.
//
// Compile & run (plain and ASan/UBSan):
//   xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -Wl,-export_dynamic \
//     mac/hot_host_tests.m mac/hot_host.m -framework Foundation -framework AppKit -o /tmp/hot_host_tests
//   /tmp/hot_host_tests
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#include "hot_host.h"
#include "ravine_mac.h"
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(...) do { \
    g_checks++; \
    if (!(__VA_ARGS__)) { \
        g_failed++; \
        fprintf(stderr, "  FAILED %s:%d: %s\n", __func__, __LINE__, #__VA_ARGS__); \
    } \
} while (0)

// MARK: Test stubs for shell_shim.m and libravine_client.a symbols

static uint64_t g_stub_mat_host = 0;
static uint8_t g_stub_mat_bytes[64];
static size_t g_stub_mat_len = 0;
static uint32_t g_stub_mat_ret = 1;
static uint32_t g_stub_mat_calls = 0;

uint32_t rv_register_materials_metallib(uint64_t host, const uint8_t *data, size_t len) {
    g_stub_mat_calls++;
    g_stub_mat_host = host;
    g_stub_mat_len = len;
    if (data && len > 0) {
        size_t n = len < sizeof g_stub_mat_bytes ? len : sizeof g_stub_mat_bytes;
        memcpy(g_stub_mat_bytes, data, n);
    }
    return g_stub_mat_ret;
}

static uint64_t g_stub_closed_presenter = 0;
static int32_t g_stub_closed_mode = -1;
static uint32_t g_stub_close_calls = 0;

int32_t ravine_presenter_close(RavinePresenter p, int32_t quit_mode, uint32_t timeout_ms) {
    (void)timeout_ms;
    g_stub_close_calls++;
    g_stub_closed_presenter = p;
    g_stub_closed_mode = quit_mode;
    return 0;
}

static char g_stub_dump_req[128];
static char g_stub_dump_reason[32];
static bool g_stub_dump_ret = true;
static uint32_t g_stub_dump_calls = 0;

bool rv_trace_dump_req(const char *req_id, const char *reason) {
    g_stub_dump_calls++;
    strlcpy(g_stub_dump_req, req_id, sizeof g_stub_dump_req);
    strlcpy(g_stub_dump_reason, reason, sizeof g_stub_dump_reason);
    return g_stub_dump_ret;
}

// MARK: Helpers

static void write_str_fd(int fd, const char *s) {
    size_t len = strlen(s), off = 0;
    while (off < len) {
        ssize_t n = write(fd, s + off, len - off);
        if (n > 0) off += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
}

static bool write_file_bytes(const char *path, const uint8_t *data, size_t len, mode_t mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd < 0) return false;
    (void)fchmod(fd, mode);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n > 0) off += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else { close(fd); return false; }
    }
    return close(fd) == 0;
}

static void clear_hot_env(void) {
    unsetenv("RAVINE_HOT_CTL_FD");
    unsetenv("RAVINE_HOT_CTL_SOCK");
    unsetenv("RAVINE_HOT_GEN_DIR");
    unsetenv("RAVINE_HOT_STATE_FILE");
    unsetenv("RAVINE_HOT_INITIAL_DYLIB");
    unsetenv("RAVINE_HOT_DLCLOSE");
}

static bool compile_test_dylib(const char *src_path, const char *dylib_path, const char *c_code) {
    if (!write_file_bytes(src_path, (const uint8_t *)c_code, strlen(c_code), 0600)) return false;
    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid == 0) {
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
            close(devnull);
        }
        execlp("clang", "clang", "-std=c23", "-dynamiclib", "-Wl,-undefined,dynamic_lookup",
            "-Wall", "-Wextra", "-Werror", src_path, "-o", dylib_path, (char *)NULL);
        _exit(127);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// MARK: Tests

static void test_control_pipe_framing_and_confinement(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char gen_dir[PATH_MAX], outside_dir[PATH_MAX];
    snprintf(gen_dir, sizeof gen_dir, "%s/gen_ctl", tmp_dir);
    snprintf(outside_dir, sizeof outside_dir, "%s/outside_ctl", tmp_dir);
    CHECK(mkdir(gen_dir, 0700) == 0);
    CHECK(mkdir(outside_dir, 0700) == 0);

    char valid_dylib[PATH_MAX], outside_dylib[PATH_MAX], valid_mat[PATH_MAX], outside_mat[PATH_MAX];
    snprintf(valid_dylib, sizeof valid_dylib, "%s/ui_gen1.dylib", gen_dir);
    snprintf(outside_dylib, sizeof outside_dylib, "%s/evil.dylib", outside_dir);
    snprintf(valid_mat, sizeof valid_mat, "%s/ravine_materials_1.metallib", gen_dir);
    snprintf(outside_mat, sizeof outside_mat, "%s/evil.metallib", outside_dir);

    const uint8_t dummy_dylib[] = { 'M', 'A', 'C', 'H' };
    const uint8_t dummy_mat[] = { 'M', 'T', 'L', 'B', 1, 2, 3, 4 };
    CHECK(write_file_bytes(valid_dylib, dummy_dylib, sizeof dummy_dylib, 0600));
    CHECK(write_file_bytes(outside_dylib, dummy_dylib, sizeof dummy_dylib, 0600));
    CHECK(write_file_bytes(valid_mat, dummy_mat, sizeof dummy_mat, 0600));
    CHECK(write_file_bytes(outside_mat, dummy_mat, sizeof dummy_mat, 0600));

    // Symlink inside gen_dir pointing outside must be rejected by realpath confinement.
    char symlink_dylib[PATH_MAX];
    snprintf(symlink_dylib, sizeof symlink_dylib, "%s/escape.dylib", gen_dir);
    CHECK(symlink(outside_dylib, symlink_dylib) == 0);

    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char fd_str[32];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);

    int32_t hot_fd = ravine_mac_hot_fd();
    CHECK(hot_fd >= 0);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    // 1. Partial read across two writes.
    write_str_fd(pipe_fds[1], "toast Hel");
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);
    write_str_fd(pipe_fds[1], "lo dev\n");
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    uint8_t toast_buf[128] = { 0 };
    uint64_t tlen = ravine_mac_hot_toast(toast_buf, sizeof toast_buf);
    CHECK(tlen == 9);
    CHECK(memcmp(toast_buf, "Hello dev", 9) == 0);

    // UTF-8 safe truncation when caller buffer is small.
    write_str_fd(pipe_fds[1], "toast café!\n");
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    uint8_t small_toast[4] = { 0 };
    // "caf" = 3 bytes, "é" = 2 bytes (0xC3 0xA9), so cap=4 must trim to 3 bytes ("caf").
    uint64_t slen = ravine_mac_hot_toast(small_toast, sizeof small_toast);
    CHECK(slen == 3);
    CHECK(memcmp(small_toast, "caf", 3) == 0);

    // 2. Oversized line (> 4096 B) must be dropped without breaking the next valid command.
    char big[RAVINE_HOT_MAX_CMD_LINE + 64];
    memcpy(big, "toast ", 6);
    memset(big + 6, 'A', sizeof big - 8);
    big[sizeof big - 2] = '\n';
    big[sizeof big - 1] = '\0';
    write_str_fd(pipe_fds[1], big);
    write_str_fd(pipe_fds[1], "toast after-overflow\n");
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    tlen = ravine_mac_hot_toast(toast_buf, sizeof toast_buf);
    CHECK(tlen == 14 && memcmp(toast_buf, "after-overflow", 14) == 0);

    // 3. Embedded NUL byte line must be rejected.
    const char nul_cmd[] = "toast bad\0hidden\ntoast clean\n";
    CHECK(write(pipe_fds[1], nul_cmd, sizeof nul_cmd - 1) == (ssize_t)(sizeof nul_cmd - 1));
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    tlen = ravine_mac_hot_toast(toast_buf, sizeof toast_buf);
    CHECK(tlen == 5 && memcmp(toast_buf, "clean", 5) == 0);

    // 4. Path confinement: outside path, traversal path, symlink escape, and outside checkpoint are rejected.
    char cmd_line[PATH_MAX + 64];
    snprintf(cmd_line, sizeof cmd_line, "reload %s\n", outside_dylib);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(cmd_line, sizeof cmd_line, "reload %s/../outside_ctl/evil.dylib\n", gen_dir);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\n", symlink_dylib);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(cmd_line, sizeof cmd_line, "materials %s\n", outside_mat);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(cmd_line, sizeof cmd_line, "checkpoint %s/evil.bui1\n", outside_dir);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    // 5. Coalesced multi-line valid commands preserve distinct FIFO order.
    char batch[PATH_MAX * 3];
    snprintf(batch, sizeof batch, "materials %s\nreload %s\ncheckpoint\n", valid_mat, valid_dylib);
    write_str_fd(pipe_fds[1], batch);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_MATERIALS);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_RELOAD);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_CHECKPOINT);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    // 6. Materials reload reads exact bytes and updates materials_ready.
    g_stub_mat_calls = 0;
    g_stub_mat_ret = 1;
    CHECK(ravine_mac_hot_materials_ready() == 0);
    CHECK(ravine_mac_hot_reload_materials(0xBEEFuLL) == 1);
    CHECK(g_stub_mat_calls == 1);
    CHECK(g_stub_mat_host == 0xBEEFuLL);
    CHECK(g_stub_mat_len == sizeof dummy_mat);
    CHECK(memcmp(g_stub_mat_bytes, dummy_mat, sizeof dummy_mat) == 0);
    CHECK(ravine_mac_hot_materials_ready() == 1);

    // Failed registration keeps previous materials_ready intact and returns 0.
    g_stub_mat_ret = 0;
    CHECK(ravine_mac_hot_reload_materials(0xBEEFuLL) == 0);
    CHECK(ravine_mac_hot_materials_ready() == 1);
    ravine_mac_hot_set_materials_ready(0);
    CHECK(ravine_mac_hot_materials_ready() == 0);

    // 7. EOF on pipe closes internal FD so hot_fd() becomes -1 (no kqueue EOF busy-spin).
    close(pipe_fds[1]);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);
    CHECK(ravine_mac_hot_fd() == -1);
    close(pipe_fds[0]);

    ravine_mac_hot_reset();
    clear_hot_env();
}

static void test_control_uds_channel(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char sock_path[104];
    snprintf(sock_path, sizeof sock_path, "%s/hot.sock", tmp_dir);
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(srv >= 0);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof addr.sun_path);
    CHECK(bind(srv, (const struct sockaddr *)&addr, sizeof addr) == 0);
    CHECK(listen(srv, 4) == 0);

    setenv("RAVINE_HOT_CTL_SOCK", sock_path, 1);
    int32_t cli_fd = ravine_mac_hot_fd();
    CHECK(cli_fd >= 0);

    if (cli_fd >= 0) {
        struct pollfd pfd = { .fd = srv, .events = POLLIN };
        int pr = poll(&pfd, 1, 2000);
        CHECK(pr == 1);
        if (pr == 1) {
            int peer = accept(srv, NULL, NULL);
            CHECK(peer >= 0);
            if (peer >= 0) {
                write_str_fd(peer, "toast uds-ok\r\n");
                CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
                uint8_t buf[32] = { 0 };
                uint64_t len = ravine_mac_hot_toast(buf, sizeof buf);
                CHECK(len == 6 && memcmp(buf, "uds-ok", 6) == 0);
                close(peer);
            }
        }
    }

    close(srv);
    unlink(sock_path);
    ravine_mac_hot_reset();
    clear_hot_env();
}

static void test_handoff_ram_and_atomic_disk_checkpoint(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char gen_dir[PATH_MAX], state_path[PATH_MAX], custom_ckpt[PATH_MAX];
    snprintf(gen_dir, sizeof gen_dir, "%s/gen_ckpt", tmp_dir);
    snprintf(state_path, sizeof state_path, "%s/last_state.bui1", tmp_dir);
    snprintf(custom_ckpt, sizeof custom_ckpt, "%s/one_shot.bui1", gen_dir);
    CHECK(mkdir(gen_dir, 0700) == 0);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);
    setenv("RAVINE_HOT_STATE_FILE", state_path, 1);

    CHECK(ravine_mac_hot_handoff_len() == 0);

    // Valid BUI1 header (12 bytes: magic="BUI1", ver=1, payload_len=4) + 4 bytes payload.
    const uint8_t payload[16] = {
        'B', 'U', 'I', '1',
        1, 0, 0, 0,
        4, 0, 0, 0,
        0xDE, 0xAD, 0xBE, 0xEF,
    };
    CHECK(ravine_mac_hot_put_handoff(payload, sizeof payload) == 1);
    CHECK(ravine_mac_hot_handoff_len() == sizeof payload);

    // Verify 0600 permissions on disk checkpoint.
    struct stat st;
    CHECK(stat(state_path, &st) == 0);
    CHECK((st.st_mode & 0777) == 0600);
    CHECK((size_t)st.st_size == sizeof payload);

    // Taking with a too-small buffer must fail (return 0) WITHOUT clearing RAM!
    uint8_t tiny[4] = { 0 };
    CHECK(ravine_mac_hot_take_handoff(tiny, sizeof tiny) == 0);
    CHECK(ravine_mac_hot_handoff_len() == sizeof payload);

    // Taking with enough room copies and clears RAM.
    uint8_t out[32] = { 0 };
    CHECK(ravine_mac_hot_take_handoff(out, sizeof out) == sizeof payload);
    CHECK(memcmp(out, payload, sizeof payload) == 0);
    CHECK(ravine_mac_hot_handoff_len() == 0);

    // Simulate cold start in a fresh process: reset RAM, keep RAVINE_HOT_STATE_FILE -> auto-loads!
    ravine_mac_hot_reset();
    CHECK(ravine_mac_hot_handoff_len() == sizeof payload);
    memset(out, 0, sizeof out);
    CHECK(ravine_mac_hot_take_handoff(out, sizeof out) == sizeof payload);
    CHECK(memcmp(out, payload, sizeof payload) == 0);
    CHECK(ravine_mac_hot_handoff_len() == 0);

    // One-shot `checkpoint <path>` applies to exactly one put_handoff, then reverts to RAVINE_HOT_STATE_FILE.
    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char fd_str[32], cmd_buf[PATH_MAX + 32];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    snprintf(cmd_buf, sizeof cmd_buf, "checkpoint %s\n", custom_ckpt);
    write_str_fd(pipe_fds[1], cmd_buf);
    ravine_mac_hot_reset();
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    unlink(state_path);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_CHECKPOINT);
    CHECK(ravine_mac_hot_put_handoff(payload, sizeof payload) == 1);
    CHECK(stat(custom_ckpt, &st) == 0 && (st.st_mode & 0777) == 0600);
    CHECK(stat(state_path, &st) != 0);
    // Second put_handoff must write back to RAVINE_HOT_STATE_FILE (one-shot cleared).
    unlink(custom_ckpt);
    CHECK(ravine_mac_hot_put_handoff(payload, sizeof payload) == 1);
    CHECK(stat(custom_ckpt, &st) != 0);
    CHECK(stat(state_path, &st) == 0);
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    unsetenv("RAVINE_HOT_CTL_FD");

    // Unwritable checkpoint path must cause put_handoff to return 0.
    ravine_mac_hot_reset();
    char bad_state_path[PATH_MAX];
    snprintf(bad_state_path, sizeof bad_state_path, "%s/no_such_dir/state.bui1", tmp_dir);
    setenv("RAVINE_HOT_STATE_FILE", bad_state_path, 1);
    CHECK(ravine_mac_hot_put_handoff(payload, sizeof payload) == 0);
    setenv("RAVINE_HOT_STATE_FILE", state_path, 1);

    // Corrupt/non-BUI1, version=0, length-mismatch, world-readable, or FIFO state files must be refused.
    ravine_mac_hot_reset();
    CHECK(chmod(state_path, 0644) == 0);
    CHECK(ravine_mac_hot_handoff_len() == 0);

    ravine_mac_hot_reset();
    const uint8_t bad_magic[12] = { 'X', 'Y', 'Z', '1', 1, 0, 0, 0, 0, 0, 0, 0 };
    CHECK(write_file_bytes(state_path, bad_magic, sizeof bad_magic, 0600));
    CHECK(ravine_mac_hot_handoff_len() == 0);

    ravine_mac_hot_reset();
    const uint8_t bad_ver[12] = { 'B', 'U', 'I', '1', 0, 0, 0, 0, 0, 0, 0, 0 };
    CHECK(write_file_bytes(state_path, bad_ver, sizeof bad_ver, 0600));
    CHECK(ravine_mac_hot_handoff_len() == 0);

    ravine_mac_hot_reset();
    const uint8_t bad_len[16] = { 'B', 'U', 'I', '1', 1, 0, 0, 0, 99, 0, 0, 0, 1, 2, 3, 4 };
    CHECK(write_file_bytes(state_path, bad_len, sizeof bad_len, 0600));
    CHECK(ravine_mac_hot_handoff_len() == 0);

    // FIFO at RAVINE_HOT_STATE_FILE must return immediately (O_NONBLOCK) and be rejected.
    ravine_mac_hot_reset();
    char fifo_path[PATH_MAX];
    snprintf(fifo_path, sizeof fifo_path, "%s/state.fifo", tmp_dir);
    CHECK(mkfifo(fifo_path, 0600) == 0);
    setenv("RAVINE_HOT_STATE_FILE", fifo_path, 1);
    CHECK(ravine_mac_hot_handoff_len() == 0);
    unlink(fifo_path);
    setenv("RAVINE_HOT_STATE_FILE", state_path, 1);

    // Reject NULL with non-zero length and oversized buffers.
    CHECK(ravine_mac_hot_put_handoff(NULL, 10) == 0);
    CHECK(ravine_mac_hot_put_handoff(payload, (size_t)RAVINE_HOT_MAX_HANDOFF_BYTES + 1) == 0);

    unlink(state_path);
    ravine_mac_hot_reset();
    clear_hot_env();
}

static void test_detached_windows_table(void) {
    ravine_mac_hot_reset();

    CHECK(ravine_mac_hot_detached_count() == 0);
    CHECK(ravine_mac_hot_detached_put(0, 0, 1, 800.0f, 600.0f, 1, NULL, 0) == 0);
    CHECK(ravine_mac_hot_detached_put(0, 101, 1, 800.0f, 600.0f, 1, NULL, 8) == 0);

    const uint8_t morph0[] = { 1, 2, 3, 4, 5 };
    const uint8_t morph1[] = { 9, 8, 7 };
    CHECK(ravine_mac_hot_detached_put(0, 0x1001uLL, 1, 1280.5f, 760.25f, 1, morph0, sizeof morph0) == 1);
    CHECK(ravine_mac_hot_detached_put(1, 0x1002uLL, 0, 360.0f, 460.0f, 0, morph1, sizeof morph1) == 1);
    CHECK(ravine_mac_hot_detached_count() == 2);

    CHECK(ravine_mac_hot_detached_win_id(0) == 0);
    CHECK(ravine_mac_hot_detached_handle(0) == 0x1001uLL);
    CHECK(ravine_mac_hot_detached_visible(0) == 1);
    CHECK(fabsf(ravine_mac_hot_detached_width(0) - 1280.5f) < 0.001f);
    CHECK(fabsf(ravine_mac_hot_detached_height(0) - 760.25f) < 0.001f);
    CHECK(ravine_mac_hot_detached_focused(0) == 1);
    CHECK(ravine_mac_hot_detached_morph_len(0) == sizeof morph0);

    uint8_t mbuf[16] = { 0 };
    CHECK(ravine_mac_hot_detached_morph_copy(0, mbuf, 2) == 0);
    CHECK(ravine_mac_hot_detached_morph_copy(0, mbuf, sizeof mbuf) == sizeof morph0);
    CHECK(memcmp(mbuf, morph0, sizeof morph0) == 0);

    // Updating an existing win_id overwrites in place (no duplicate slot).
    const uint8_t morph0_new[] = { 42, 43 };
    CHECK(ravine_mac_hot_detached_put(0, 0x2001uLL, 1, 900.0f, 700.0f, 0, morph0_new, sizeof morph0_new) == 1);
    CHECK(ravine_mac_hot_detached_count() == 2);
    CHECK(ravine_mac_hot_detached_handle(0) == 0x2001uLL);
    CHECK(ravine_mac_hot_detached_morph_len(0) == sizeof morph0_new);
    CHECK(ravine_mac_hot_detached_morph_copy(0, mbuf, sizeof mbuf) == sizeof morph0_new);
    CHECK(memcmp(mbuf, morph0_new, sizeof morph0_new) == 0);

    // Fill to RAVINE_HOT_MAX_DETACHED (8), then verify 9th is refused.
    for (uint32_t id = 2; id < RAVINE_HOT_MAX_DETACHED; id++) {
        CHECK(ravine_mac_hot_detached_put(id, 0x3000uLL + id, 1, 100.0f, 100.0f, 0, NULL, 0) == 1);
    }
    CHECK(ravine_mac_hot_detached_count() == RAVINE_HOT_MAX_DETACHED);
    CHECK(ravine_mac_hot_detached_put(99, 0x9999uLL, 1, 100.0f, 100.0f, 0, NULL, 0) == 0);

    // Out-of-bounds getters return safe zeroes.
    CHECK(ravine_mac_hot_detached_handle(99) == 0);
    CHECK(ravine_mac_hot_detached_morph_len(99) == 0);
    CHECK(ravine_mac_hot_detached_morph_copy(99, mbuf, sizeof mbuf) == 0);

    ravine_mac_hot_detached_clear();
    CHECK(ravine_mac_hot_detached_count() == 0);
    ravine_mac_hot_reset();
}

static void test_real_dylib_reload_loop_and_fallback(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char gen_dir[PATH_MAX], state_path[PATH_MAX];
    snprintf(gen_dir, sizeof gen_dir, "%s/gen_dl", tmp_dir);
    snprintf(state_path, sizeof state_path, "%s/dl_state.bui1", tmp_dir);
    CHECK(mkdir(gen_dir, 0700) == 0);

    char src1[PATH_MAX], dylib1[PATH_MAX], src2[PATH_MAX], dylib2[PATH_MAX], bad_dylib[PATH_MAX];
    snprintf(src1, sizeof src1, "%s/gen1.c", tmp_dir);
    snprintf(dylib1, sizeof dylib1, "%s/ui_gen1.dylib", gen_dir);
    snprintf(src2, sizeof src2, "%s/gen2.c", tmp_dir);
    snprintf(dylib2, sizeof dylib2, "%s/ui_gen2.dylib", gen_dir);
    snprintf(bad_dylib, sizeof bad_dylib, "%s/ui_bad.dylib", gen_dir);

    // Gen 1: sets presenter handle, puts BUI1 handoff + detached window, polls RELOAD, returns 10.
    const char *gen1_code =
        "#include <stdint.h>\n"
        "#include <stddef.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "extern void ravine_mac_hot_presenter_set(uint64_t p);\n"
        "extern uint32_t ravine_mac_hot_put_handoff(const uint8_t *d, size_t n);\n"
        "extern void ravine_mac_hot_detached_clear(void);\n"
        "extern uint32_t ravine_mac_hot_detached_put(uint32_t, uint64_t, uint32_t, float, float, uint32_t, const uint8_t *, size_t);\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    if (ravine_mac_hot_poll_cmd() != 1u) return 41;\n"
        "    ravine_mac_hot_presenter_set(0xCAFEBABEuLL);\n"
        "    const uint8_t bui[16] = {'B','U','I','1',1,0,0,0,4,0,0,0,11,22,33,44};\n"
        "    if (ravine_mac_hot_put_handoff(bui, sizeof bui) != 1u) return 42;\n"
        "    ravine_mac_hot_detached_clear();\n"
        "    const uint8_t morph[3] = {7, 8, 9};\n"
        "    if (ravine_mac_hot_detached_put(0u, 0xA1B2C3D4uLL, 1u, 1110.0f, 720.0f, 1u, morph, sizeof morph) != 1u) return 43;\n"
        "    return 10;\n"
        "}\n";

    // Gen 2: verifies presenter handle, BUI1 handoff, and detached window survived intact, then quits (0)
    // WITHOUT closing presenter so host safety net is also proven.
    const char *gen2_code =
        "#include <stdint.h>\n"
        "#include <stddef.h>\n"
        "#include <string.h>\n"
        "extern uint64_t ravine_mac_hot_presenter_get(void);\n"
        "extern uint64_t ravine_mac_hot_handoff_len(void);\n"
        "extern uint64_t ravine_mac_hot_take_handoff(uint8_t *out, size_t cap);\n"
        "extern uint32_t ravine_mac_hot_detached_count(void);\n"
        "extern uint64_t ravine_mac_hot_detached_handle(uint32_t idx);\n"
        "extern uint64_t ravine_mac_hot_detached_morph_copy(uint32_t idx, uint8_t *out, size_t cap);\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    if (ravine_mac_hot_presenter_get() != 0xCAFEBABEuLL) return 51;\n"
        "    if (ravine_mac_hot_handoff_len() != 16uLL) return 52;\n"
        "    uint8_t bui[32] = {0};\n"
        "    if (ravine_mac_hot_take_handoff(bui, sizeof bui) != 16uLL) return 53;\n"
        "    if (bui[12] != 11 || bui[15] != 44) return 54;\n"
        "    if (ravine_mac_hot_detached_count() != 1u) return 55;\n"
        "    if (ravine_mac_hot_detached_handle(0u) != 0xA1B2C3D4uLL) return 56;\n"
        "    uint8_t morph[8] = {0};\n"
        "    if (ravine_mac_hot_detached_morph_copy(0u, morph, sizeof morph) != 3uLL) return 57;\n"
        "    if (morph[0] != 7 || morph[1] != 8 || morph[2] != 9) return 58;\n"
        "    return 0;\n"
        "}\n";

    CHECK(compile_test_dylib(src1, dylib1, gen1_code));
    CHECK(compile_test_dylib(src2, dylib2, gen2_code));

    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char reload_cmd[PATH_MAX + 32];
    snprintf(reload_cmd, sizeof reload_cmd, "reload %s\n", dylib2);
    write_str_fd(pipe_fds[1], reload_cmd);

    char fd_str[32];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);
    setenv("RAVINE_HOT_STATE_FILE", state_path, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib1, 1);

    g_stub_close_calls = 0;
    g_stub_closed_presenter = 0;
    g_stub_closed_mode = -1;

    CHECK(ravine_mac_hot_host_main() == 0);
    struct stat st;
    CHECK(stat(dylib1, &st) != 0);
    CHECK(stat(state_path, &st) != 0);
    CHECK(g_stub_close_calls == 1);
    CHECK(g_stub_closed_presenter == 0xCAFEBABEuLL);
    CHECK(g_stub_closed_mode == RAVINE_QUIT_DETACH);

    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // Test 2: CHECKPOINT (11) preserves state_path on disk; broken dlopen falls back EVEN with RAVINE_HOT_DLCLOSE=1.
    ravine_mac_hot_reset();
    const char *fallback_code =
        "#include <stdint.h>\n"
        "#include <stddef.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "extern uint64_t ravine_mac_hot_toast(uint8_t *out, size_t cap);\n"
        "extern uint32_t ravine_mac_hot_put_handoff(const uint8_t *d, size_t n);\n"
        "static int calls = 0;\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    calls++;\n"
        "    if (calls == 1) {\n"
        "        if (ravine_mac_hot_poll_cmd() != 1u) return 61;\n"
        "        return 10;\n"
        "    }\n"
        "    if (ravine_mac_hot_poll_cmd() != 4u) return 62;\n"
        "    uint8_t msg[128] = {0};\n"
        "    if (ravine_mac_hot_toast(msg, sizeof msg) == 0) return 63;\n"
        "    const uint8_t bui[12] = {'B','U','I','1',1,0,0,0,0,0,0,0};\n"
        "    if (ravine_mac_hot_put_handoff(bui, sizeof bui) != 1u) return 64;\n"
        "    return 11;\n"
        "}\n";
    char src3[PATH_MAX], dylib3[PATH_MAX];
    snprintf(src3, sizeof src3, "%s/gen3.c", tmp_dir);
    snprintf(dylib3, sizeof dylib3, "%s/ui_gen3.dylib", gen_dir);
    CHECK(compile_test_dylib(src3, dylib3, fallback_code));
    const uint8_t garbage[] = "not a mach-o dylib";
    CHECK(write_file_bytes(bad_dylib, garbage, sizeof garbage, 0600));

    CHECK(pipe(pipe_fds) == 0);
    snprintf(reload_cmd, sizeof reload_cmd, "reload %s\n", bad_dylib);
    write_str_fd(pipe_fds[1], reload_cmd);
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib3, 1);
    setenv("RAVINE_HOT_DLCLOSE", "1", 1);

    CHECK(ravine_mac_hot_host_main() == 0);
    CHECK(stat(state_path, &st) == 0 && (st.st_mode & 0777) == 0600);
    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // Test 3: Coalesced reload skip unlinks superseded dylib_b BEFORE genC runs (and genA after genC loads).
    ravine_mac_hot_reset();
    char src_a[PATH_MAX], dylib_a[PATH_MAX], src_b[PATH_MAX], dylib_b[PATH_MAX];
    char src_c[PATH_MAX], dylib_c[PATH_MAX], src_nosym[PATH_MAX], dylib_nosym[PATH_MAX];
    snprintf(src_a, sizeof src_a, "%s/genA.c", tmp_dir);
    snprintf(dylib_a, sizeof dylib_a, "%s/ui_genA.dylib", gen_dir);
    snprintf(src_b, sizeof src_b, "%s/genB.c", tmp_dir);
    snprintf(dylib_b, sizeof dylib_b, "%s/ui_genB.dylib", gen_dir);
    snprintf(src_c, sizeof src_c, "%s/genC.c", tmp_dir);
    snprintf(dylib_c, sizeof dylib_c, "%s/ui_genC.dylib", gen_dir);
    snprintf(src_nosym, sizeof src_nosym, "%s/nosym.c", tmp_dir);
    snprintf(dylib_nosym, sizeof dylib_nosym, "%s/ui_nosym.dylib", gen_dir);

    const char *gen_a_code =
        "#include <stdint.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    if (ravine_mac_hot_poll_cmd() != 1u) return 71;\n"
        "    return 10;\n"
        "}\n";
    const char *gen_b_code =
        "#include <stdint.h>\n"
        "int32_t ravine_mac_hot_run(void) { return 72; }\n";
    const char *gen_c_code =
        "#include <stdint.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    if (ravine_mac_hot_poll_cmd() != 0u) return 73;\n"
        "    return 0;\n"
        "}\n";
    const char *nosym_code =
        "#include <stdint.h>\n"
        "int32_t unrelated_symbol(void) { return 0; }\n";

    CHECK(compile_test_dylib(src_a, dylib_a, gen_a_code));
    CHECK(compile_test_dylib(src_b, dylib_b, gen_b_code));
    CHECK(compile_test_dylib(src_c, dylib_c, gen_c_code));
    CHECK(compile_test_dylib(src_nosym, dylib_nosym, nosym_code));

    CHECK(pipe(pipe_fds) == 0);
    char two_reloads[PATH_MAX * 2 + 32];
    snprintf(two_reloads, sizeof two_reloads, "reload %s\nreload %s\n", dylib_b, dylib_c);
    write_str_fd(pipe_fds[1], two_reloads);
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib_a, 1);
    setenv("RAVINE_HOT_DLCLOSE", "1", 1);

    CHECK(ravine_mac_hot_host_main() == 0);
    CHECK(stat(dylib_a, &st) != 0);
    CHECK(stat(dylib_b, &st) != 0); // Superseded dylib_b unlinked!
    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // Test 4: Fallback when a reload returns 10 with no valid pending dylib (empty/missing path).
    ravine_mac_hot_reset();
    const char *missing_fallback_code =
        "#include <stdint.h>\n"
        "#include <stddef.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "extern uint64_t ravine_mac_hot_toast(uint8_t *out, size_t cap);\n"
        "static int calls = 0;\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    calls++;\n"
        "    if (calls == 1) return 10;\n"
        "    if (ravine_mac_hot_poll_cmd() != 4u) return 81;\n"
        "    uint8_t msg[128] = {0};\n"
        "    if (ravine_mac_hot_toast(msg, sizeof msg) == 0) return 82;\n"
        "    return 0;\n"
        "}\n";
    char src4[PATH_MAX], dylib4[PATH_MAX];
    snprintf(src4, sizeof src4, "%s/gen4.c", tmp_dir);
    snprintf(dylib4, sizeof dylib4, "%s/ui_gen4.dylib", gen_dir);
    CHECK(compile_test_dylib(src4, dylib4, missing_fallback_code));
    unsetenv("RAVINE_HOT_CTL_FD");
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib4, 1);
    CHECK(ravine_mac_hot_host_main() == 0);

    // Test 5: Two consecutive distinct bad dylibs both fall back to gen1, then good gen2 succeeds.
    ravine_mac_hot_reset();
    char bad_dylib_2[PATH_MAX], src_multi1[PATH_MAX], dylib_multi1[PATH_MAX];
    char src_multi2[PATH_MAX], dylib_multi2[PATH_MAX];
    snprintf(bad_dylib_2, sizeof bad_dylib_2, "%s/ui_bad2.dylib", gen_dir);
    snprintf(src_multi1, sizeof src_multi1, "%s/multi1.c", tmp_dir);
    snprintf(dylib_multi1, sizeof dylib_multi1, "%s/ui_multi1.dylib", gen_dir);
    snprintf(src_multi2, sizeof src_multi2, "%s/multi2.c", tmp_dir);
    snprintf(dylib_multi2, sizeof dylib_multi2, "%s/ui_multi2.dylib", gen_dir);
    CHECK(write_file_bytes(bad_dylib_2, garbage, sizeof garbage, 0600));

    // Pipe write-end is passed via RAVINE_TEST_PIPE_W so multi1 can enqueue each distinct next
    // reload target on turns 1 (bad1), 2 (bad2), and 3 (multi2) after verifying fallback toasts.
    CHECK(pipe(pipe_fds) == 0);
    const char *multi1_code =
        "#include <stdint.h>\n"
        "#include <stddef.h>\n"
        "#include <stdlib.h>\n"
        "#include <stdio.h>\n"
        "#include <string.h>\n"
        "#include <unistd.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "extern uint64_t ravine_mac_hot_toast(uint8_t *out, size_t cap);\n"
        "static int turn = 0;\n"
        "static void send_reload(const char *env_key) {\n"
        "    int wfd = atoi(getenv(\"RAVINE_TEST_PIPE_W\"));\n"
        "    const char *p = getenv(env_key);\n"
        "    char line[1200];\n"
        "    int n = snprintf(line, sizeof line, \"reload %s\\n\", p);\n"
        "    if (n > 0) (void)write(wfd, line, (size_t)n);\n"
        "}\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    turn++;\n"
        "    if (turn == 1) {\n"
        "        send_reload(\"RAVINE_TEST_BAD1\");\n"
        "        if (ravine_mac_hot_poll_cmd() != 1u) return 91;\n"
        "        return 10;\n"
        "    }\n"
        "    if (turn == 2) {\n"
        "        if (ravine_mac_hot_poll_cmd() != 4u) return 92;\n"
        "        uint8_t msg[128] = {0};\n"
        "        if (ravine_mac_hot_toast(msg, sizeof msg) == 0) return 93;\n"
        "        send_reload(\"RAVINE_TEST_BAD2\");\n"
        "        if (ravine_mac_hot_poll_cmd() != 1u) return 94;\n"
        "        return 10;\n"
        "    }\n"
        "    if (turn == 3) {\n"
        "        if (ravine_mac_hot_poll_cmd() != 4u) return 95;\n"
        "        uint8_t msg[128] = {0};\n"
        "        if (ravine_mac_hot_toast(msg, sizeof msg) == 0) return 96;\n"
        "        send_reload(\"RAVINE_TEST_GOOD2\");\n"
        "        if (ravine_mac_hot_poll_cmd() != 1u) return 97;\n"
        "        return 10;\n"
        "    }\n"
        "    return 98;\n"
        "}\n";
    const char *multi2_code =
        "#include <stdint.h>\n"
        "int32_t ravine_mac_hot_run(void) { return 0; }\n";

    CHECK(compile_test_dylib(src_multi1, dylib_multi1, multi1_code));
    CHECK(compile_test_dylib(src_multi2, dylib_multi2, multi2_code));

    char wfd_str[32];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    snprintf(wfd_str, sizeof wfd_str, "%d", pipe_fds[1]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib_multi1, 1);
    setenv("RAVINE_TEST_PIPE_W", wfd_str, 1);
    setenv("RAVINE_TEST_BAD1", bad_dylib, 1);
    setenv("RAVINE_TEST_BAD2", bad_dylib_2, 1);
    setenv("RAVINE_TEST_GOOD2", dylib_multi2, 1);

    CHECK(ravine_mac_hot_host_main() == 0);
    CHECK(stat(dylib_multi1, &st) != 0); // Unlinked once good gen2 loaded!
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    unsetenv("RAVINE_TEST_PIPE_W");
    unsetenv("RAVINE_TEST_BAD1");
    unsetenv("RAVINE_TEST_BAD2");
    unsetenv("RAVINE_TEST_GOOD2");

    // Test 6: Missing `ravine_mac_hot_run` symbol in initial dylib fails cleanly (non-zero, no crash).
    ravine_mac_hot_reset();
    unsetenv("RAVINE_HOT_CTL_FD");
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib_nosym, 1);
    CHECK(ravine_mac_hot_host_main() != 0);

    ravine_mac_hot_reset();
    clear_hot_env();
}

typedef struct {
    int saved_stderr;
    int read_fd;
} StderrCapture;

static bool stderr_capture_begin(StderrCapture *cap) {
    fflush(stderr);
    int fds[2];
    if (pipe(fds) != 0) return false;
    int flags = fcntl(fds[0], F_GETFL);
    if (flags >= 0) (void)fcntl(fds[0], F_SETFL, flags | O_NONBLOCK);
    int saved = dup(STDERR_FILENO);
    if (saved < 0) {
        close(fds[0]);
        close(fds[1]);
        return false;
    }
    if (dup2(fds[1], STDERR_FILENO) < 0) {
        close(saved);
        close(fds[0]);
        close(fds[1]);
        return false;
    }
    close(fds[1]);
    cap->saved_stderr = saved;
    cap->read_fd = fds[0];
    return true;
}

static size_t stderr_capture_end(StderrCapture *cap, char *buf, size_t buf_cap) {
    fflush(stderr);
    (void)dup2(cap->saved_stderr, STDERR_FILENO);
    close(cap->saved_stderr);
    size_t len = 0;
    while (len + 1 < buf_cap) {
        ssize_t n = read(cap->read_fd, buf + len, buf_cap - 1 - len);
        if (n > 0) len += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    buf[len] = '\0';
    close(cap->read_fd);
    return len;
}

static void test_structured_confirmation_logs(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char gen_dir[PATH_MAX];
    snprintf(gen_dir, sizeof gen_dir, "%s/gen_logs", tmp_dir);
    CHECK(mkdir(gen_dir, 0700) == 0);

    // 1. Materials reload emits `[ravine-hot] materials_confirmed` on success and `materials_failed` on failure.
    char mat_path[PATH_MAX];
    snprintf(mat_path, sizeof mat_path, "%s/ravine_materials_1.metallib", gen_dir);
    const uint8_t dummy_mat[] = { 'M', 'T', 'L', 'B', 7, 8, 9, 10 };
    CHECK(write_file_bytes(mat_path, dummy_mat, sizeof dummy_mat, 0600));

    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char cmd_line[PATH_MAX + 64], fd_str[32];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);

    snprintf(cmd_line, sizeof cmd_line, "materials %s\n", mat_path);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_MATERIALS);

    StderrCapture cap;
    char captured[8192];
    g_stub_mat_ret = 1;
    CHECK(stderr_capture_begin(&cap));
    uint32_t ok_mat = ravine_mac_hot_reload_materials(0x1234uLL);
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(ok_mat == 1);
    CHECK(strstr(captured, "[ravine-hot] materials_confirmed path=") != NULL);
    CHECK(strstr(captured, "[ravine-hot] materials_failed") == NULL);

    g_stub_mat_ret = 0;
    CHECK(stderr_capture_begin(&cap));
    uint32_t bad_mat = ravine_mac_hot_reload_materials(0x1234uLL);
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(bad_mat == 0);
    CHECK(strstr(captured, "[ravine-hot] materials_failed path=") != NULL);
    CHECK(strstr(captured, "[ravine-hot] materials_confirmed") == NULL);
    g_stub_mat_ret = 1;
    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // 2. Real dylib swap emits `[ravine-hot] started gen=1` and `[ravine-hot] swap_confirmed gen=2`.
    ravine_mac_hot_reset();
    char src1[PATH_MAX], dylib1[PATH_MAX], src2[PATH_MAX], dylib2[PATH_MAX], bad_dylib[PATH_MAX];
    snprintf(src1, sizeof src1, "%s/log_gen1.c", tmp_dir);
    snprintf(dylib1, sizeof dylib1, "%s/ui_gen1.dylib", gen_dir);
    snprintf(src2, sizeof src2, "%s/log_gen2.c", tmp_dir);
    snprintf(dylib2, sizeof dylib2, "%s/ui_gen2.dylib", gen_dir);
    snprintf(bad_dylib, sizeof bad_dylib, "%s/ui_gen9.dylib", gen_dir);

    const char *g1 =
        "#include <stdint.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    if (ravine_mac_hot_poll_cmd() != 1u) return 31;\n"
        "    return 10;\n"
        "}\n";
    const char *g2 =
        "#include <stdint.h>\n"
        "int32_t ravine_mac_hot_run(void) { return 0; }\n";
    CHECK(compile_test_dylib(src1, dylib1, g1));
    CHECK(compile_test_dylib(src2, dylib2, g2));

    CHECK(pipe(pipe_fds) == 0);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\n", dylib2);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib1, 1);

    CHECK(stderr_capture_begin(&cap));
    int32_t rc_swap = ravine_mac_hot_host_main();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(rc_swap == 0);
    CHECK(strstr(captured, "[ravine-hot] started gen=1 path=") != NULL);
    CHECK(strstr(captured, "[ravine-hot] swap_confirmed gen=2 path=") != NULL);
    CHECK(strstr(captured, "[ravine-hot] swap_failed") == NULL);
    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // 3. Failed dylib swap emits `[ravine-hot] swap_failed` and NEVER emits `swap_confirmed`.
    ravine_mac_hot_reset();
    char src_fb[PATH_MAX], dylib_fb[PATH_MAX];
    snprintf(src_fb, sizeof src_fb, "%s/log_fb.c", tmp_dir);
    snprintf(dylib_fb, sizeof dylib_fb, "%s/ui_gen5.dylib", gen_dir);
    const char *gfb =
        "#include <stdint.h>\n"
        "extern uint32_t ravine_mac_hot_poll_cmd(void);\n"
        "static int runs = 0;\n"
        "int32_t ravine_mac_hot_run(void) {\n"
        "    runs++;\n"
        "    if (runs == 1) {\n"
        "        if (ravine_mac_hot_poll_cmd() != 1u) return 32;\n"
        "        return 10;\n"
        "    }\n"
        "    return 0;\n"
        "}\n";
    CHECK(compile_test_dylib(src_fb, dylib_fb, gfb));
    const uint8_t garbage[] = "corrupt mach-o";
    CHECK(write_file_bytes(bad_dylib, garbage, sizeof garbage, 0600));

    CHECK(pipe(pipe_fds) == 0);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\n", bad_dylib);
    write_str_fd(pipe_fds[1], cmd_line);
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    setenv("RAVINE_HOT_INITIAL_DYLIB", dylib_fb, 1);

    CHECK(stderr_capture_begin(&cap));
    int32_t rc_fb = ravine_mac_hot_host_main();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(rc_fb == 0);
    CHECK(strstr(captured, "[ravine-hot] started gen=5 path=") != NULL);
    CHECK(strstr(captured, "[ravine-hot] swap_failed path=") != NULL);
    CHECK(strstr(captured, "fallback_gen=5") != NULL);
    CHECK(strstr(captured, "[ravine-hot] swap_confirmed") == NULL);
    close(pipe_fds[0]);
    close(pipe_fds[1]);

    ravine_mac_hot_reset();
    clear_hot_env();
}

static bool query_is(const char *wanted) {
    uint8_t got[RAVINE_HOT_MAX_REQ_BYTES + 16] = { 0 };
    uint64_t len = ravine_mac_hot_query(got, sizeof got);
    return len == strlen(wanted) && memcmp(got, wanted, len) == 0;
}

// `dump` is answered in the host, `query` waits for Blood, and what is neither of them well said is refused.
static void test_dump_and_query_commands(void) {
    clear_hot_env();
    ravine_mac_hot_reset();
    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char fd_str[32], captured[8192];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    CHECK(query_is(""));

    StderrCapture cap;
    g_stub_dump_calls = 0;
    g_stub_dump_ret = true;
    CHECK(stderr_capture_begin(&cap));
    write_str_fd(pipe_fds[1], "dump req_1-A\r\n");
    uint32_t cmd = ravine_mac_hot_poll_cmd();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(cmd == RAVINE_HOT_CMD_NONE);
    CHECK(g_stub_dump_calls == 1 && strcmp(g_stub_dump_req, "req_1-A") == 0 && strcmp(g_stub_dump_reason, "ctl") == 0);
    CHECK(strcmp(captured, "[ravine-hot] dump_confirmed req=req_1-A\n") == 0);

    g_stub_dump_ret = false;
    CHECK(stderr_capture_begin(&cap));
    write_str_fd(pipe_fds[1], "dump r2\n");
    (void)ravine_mac_hot_poll_cmd();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(g_stub_dump_calls == 2 && strcmp(captured, "[ravine-hot] dump_failed req=r2\n") == 0);
    g_stub_dump_ret = true;

    // 64 bytes are the longest id, and each of these is no request: nothing of it is acted on or answered.
    char id64[65], line[256];
    memset(id64, 'x', 64);
    id64[64] = '\0';
    CHECK(stderr_capture_begin(&cap));
    snprintf(line, sizeof line, "dump %s\n", id64);
    write_str_fd(pipe_fds[1], line);
    snprintf(line, sizeof line, "dump %sx\n", id64);
    write_str_fd(pipe_fds[1], line);
    write_str_fd(pipe_fds[1], "dump\ndump \ndump a b\ndump a/b\ndump \xC3\xA9\ndump a \n");
    write_str_fd(pipe_fds[1], "query r1\nquery r1 \nquery  lint\nquery r1 rm\nquery r1 lint x\nquery r.1 lint\nquery r1  lint\n");
    snprintf(line, sizeof line, "query %sx lint\n", id64);
    write_str_fd(pipe_fds[1], line);
    cmd = ravine_mac_hot_poll_cmd();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(cmd == RAVINE_HOT_CMD_NONE && g_stub_dump_calls == 3 && strcmp(g_stub_dump_req, id64) == 0);
    CHECK(strstr(captured, "[ravine-hot] dump_confirmed req=x") == captured && strstr(captured + 1, "[ravine-hot]") == NULL);

    // Every verb, one at a time and in order, beside a command of another kind.
    write_str_fd(pipe_fds[1], "query a lint\nquery b_2 a11y\ncheckpoint\nquery c metrics\nquery d-4 dump\n");
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_QUERY && query_is("a lint") && query_is("a lint"));
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_CHECKPOINT && query_is("a lint"));
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_QUERY && query_is("b_2 a11y"));
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_QUERY && query_is("c metrics"));
    uint8_t small[8];
    CHECK(ravine_mac_hot_query(small, sizeof small) == 0 && ravine_mac_hot_query(NULL, 64) == 0);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_QUERY && query_is("d-4 dump"));
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    // The longest query is whole, and one more than can wait is refused, not put in another's place.
    snprintf(line, sizeof line, "%s metrics", id64);
    CHECK(stderr_capture_begin(&cap));
    write_str_fd(pipe_fds[1], "query ");
    write_str_fd(pipe_fds[1], line);
    write_str_fd(pipe_fds[1], "\n");
    for (int i = 1; i <= RAVINE_HOT_MAX_QUERIES; i++) {
        char one[32];
        snprintf(one, sizeof one, "query q%d lint\n", i);
        write_str_fd(pipe_fds[1], one);
    }
    cmd = ravine_mac_hot_poll_cmd();
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(cmd == RAVINE_HOT_CMD_QUERY && query_is(line) && strstr(captured, "rejected query: 8 wait already") != NULL);
    for (int i = 1; i < RAVINE_HOT_MAX_QUERIES; i++) {
        char one[32];
        snprintf(one, sizeof one, "q%d lint", i);
        CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_QUERY && query_is(one));
    }
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    ravine_mac_hot_reset();
    CHECK(query_is(""));
    close(pipe_fds[0]);
    close(pipe_fds[1]);
    clear_hot_env();
}

static void test_reply_and_frame_ready(void) {
    ravine_mac_hot_reset();
    StderrCapture cap;
    char captured[8192];

    // A reply is one line whatever it holds, so nothing in it can pass for a line of the host's own.
    const char forged[] = "{\"req\":\"r1\",\r\n\t\"a\":\"x\n[ravine-hot] swap_confirmed gen=9\n\",\"b\":\"\xE2\x80\xA8[ravine-hot] frame_ready\xE2\x80\xA9 \xE2\x80\xA6\"}";
    CHECK(stderr_capture_begin(&cap));
    uint32_t replied = ravine_mac_hot_reply((const uint8_t *)forged, sizeof forged - 1);
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(replied == 1);
    CHECK(strcmp(captured, "[ravine-hot] query_reply {\"req\":\"r1\",\"a\":\"x[ravine-hot] swap_confirmed gen=9\","
        "\"b\":\"\\u2028[ravine-hot] frame_ready\\u2029 \xE2\x80\xA6\"}\n") == 0);
    CHECK(stderr_capture_begin(&cap));
    uint32_t none = ravine_mac_hot_reply(NULL, 3) + ravine_mac_hot_reply((const uint8_t *)"{}", 0);
    CHECK(stderr_capture_end(&cap, captured, sizeof captured) == 0 && none == 0);

    // The longest reply passes whole through a pipe that holds much less, here one that does not block its writer.
    size_t most = RAVINE_HOT_MAX_REPLY_BYTES;
    uint8_t *big = malloc(most + 1);
    memset(big, 'z', most + 1);
    CHECK(stderr_capture_begin(&cap));
    (void)fcntl(STDERR_FILENO, F_SETFL, fcntl(STDERR_FILENO, F_GETFL) | O_NONBLOCK);
    __block size_t got = 0, ends = 0;
    int from = cap.read_fd;
    dispatch_group_t reader = dispatch_group_create();
    dispatch_group_async(reader, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char part[16384];
        struct pollfd more = { .fd = from, .events = POLLIN };
        while (ends == 0 && poll(&more, 1, 5000) > 0) {
            ssize_t n = read(from, part, sizeof part);
            if (n <= 0) break;
            got += (size_t)n;
            for (ssize_t i = 0; i < n; i++) ends += part[i] == '\n';
        }
    });
    uint32_t whole = ravine_mac_hot_reply(big, most);
    dispatch_group_wait(reader, DISPATCH_TIME_FOREVER);
    uint32_t longer = ravine_mac_hot_reply(big, most + 1);
    CHECK(stderr_capture_end(&cap, captured, sizeof captured) == 0);
    CHECK(whole == 1 && longer == 0 && ends == 1 && got == strlen("[ravine-hot] query_reply ") + most + 1);
    free(big);

    // Every frame may say it, and each generation is heard of once.
    CHECK(stderr_capture_begin(&cap));
    static const uint32_t gens[] = { 0, 0, 1, 1, 3, 3, 1, 4 };
    for (size_t i = 0; i < sizeof gens / sizeof *gens; i++) ravine_mac_hot_frame_ready(gens[i]);
    (void)stderr_capture_end(&cap, captured, sizeof captured);
    CHECK(strcmp(captured, "[ravine-hot] frame_ready gen=0\n[ravine-hot] frame_ready gen=1\n"
        "[ravine-hot] frame_ready gen=3\n[ravine-hot] frame_ready gen=4\n") == 0);
    ravine_mac_hot_reset();
}

static void test_wave_c_hardening_regressions(const char *tmp_dir) {
    clear_hot_env();
    ravine_mac_hot_reset();

    char gen_dir[PATH_MAX], bad_dir[PATH_MAX];
    snprintf(gen_dir, sizeof gen_dir, "%s/gen_wave_c", tmp_dir);
    snprintf(bad_dir, sizeof bad_dir, "%s/bad_gen_wave_c", tmp_dir);
    CHECK(mkdir(gen_dir, 0700) == 0);
    CHECK(mkdir(bad_dir, 0700) == 0);

    char src_ok[PATH_MAX], good_dylib[PATH_MAX], gw_dylib[PATH_MAX], ww_dylib[PATH_MAX], hl_dylib[PATH_MAX];
    char good_mat[PATH_MAX], gw_mat[PATH_MAX], hl_mat[PATH_MAX], bad_dir_dylib[PATH_MAX];
    snprintf(src_ok, sizeof src_ok, "%s/wc_ok.c", tmp_dir);
    snprintf(good_dylib, sizeof good_dylib, "%s/ui_gen1.dylib", gen_dir);
    snprintf(gw_dylib, sizeof gw_dylib, "%s/ui_gw.dylib", gen_dir);
    snprintf(ww_dylib, sizeof ww_dylib, "%s/ui_ww.dylib", gen_dir);
    snprintf(hl_dylib, sizeof hl_dylib, "%s/ui_hl.dylib", gen_dir);
    snprintf(good_mat, sizeof good_mat, "%s/ravine_materials_1.metallib", gen_dir);
    snprintf(gw_mat, sizeof gw_mat, "%s/ravine_materials_gw.metallib", gen_dir);
    snprintf(hl_mat, sizeof hl_mat, "%s/ravine_materials_hl.metallib", gen_dir);
    snprintf(bad_dir_dylib, sizeof bad_dir_dylib, "%s/ui_gen1.dylib", bad_dir);

    const char *ok_code =
        "#include <stdint.h>\n"
        "int32_t ravine_mac_hot_run(void) { return 0; }\n";
    CHECK(compile_test_dylib(src_ok, good_dylib, ok_code));
    CHECK(chmod(good_dylib, 0700) == 0);
    const uint8_t dummy_dylib[] = { 'M', 'A', 'C', 'H' };
    const uint8_t dummy_mat[] = { 'M', 'T', 'L', 'B', 1, 2, 3, 4 };
    CHECK(write_file_bytes(gw_dylib, dummy_dylib, sizeof dummy_dylib, 0620));
    CHECK(chmod(gw_dylib, 0620) == 0);
    CHECK(write_file_bytes(ww_dylib, dummy_dylib, sizeof dummy_dylib, 0666));
    CHECK(chmod(ww_dylib, 0666) == 0);
    CHECK(write_file_bytes(good_mat, dummy_mat, sizeof dummy_mat, 0600));
    CHECK(write_file_bytes(gw_mat, dummy_mat, sizeof dummy_mat, 0664));
    CHECK(chmod(gw_mat, 0664) == 0);
    CHECK(write_file_bytes(bad_dir_dylib, dummy_dylib, sizeof dummy_dylib, 0600));

    // H4a: Fail closed when RAVINE_HOT_GEN_DIR is unset or empty.
    unsetenv("RAVINE_HOT_GEN_DIR");
    setenv("RAVINE_HOT_INITIAL_DYLIB", good_dylib, 1);
    CHECK(ravine_mac_hot_host_main() != 0);
    ravine_mac_hot_reset();

    int pipe_fds[2];
    CHECK(pipe(pipe_fds) == 0);
    char fd_str[32], cmd_line[PATH_MAX + 64];
    snprintf(fd_str, sizeof fd_str, "%d", pipe_fds[0]);
    setenv("RAVINE_HOT_CTL_FD", fd_str, 1);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\nmaterials %s\n", good_dylib, good_mat);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);

    // H4b: Group/world-writable artifacts and hardlinks (st_nlink > 1) are rejected.
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);
    CHECK(link(good_dylib, hl_dylib) == 0);
    CHECK(link(good_mat, hl_mat) == 0);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\nreload %s\nreload %s\nmaterials %s\nmaterials %s\n",
        gw_dylib, ww_dylib, hl_dylib, gw_mat, hl_mat);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);
    CHECK(unlink(hl_dylib) == 0);
    CHECK(unlink(hl_mat) == 0);

    // H4c: Group/world-writable RAVINE_HOT_GEN_DIR is rejected even for a 0600 file inside it.
    CHECK(chmod(bad_dir, 0777) == 0);
    setenv("RAVINE_HOT_GEN_DIR", bad_dir, 1);
    snprintf(cmd_line, sizeof cmd_line, "reload %s\n", bad_dir_dylib);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);
    CHECK(chmod(bad_dir, 0770) == 0);
    write_str_fd(pipe_fds[1], cmd_line);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_NONE);
    CHECK(chmod(bad_dir, 0700) == 0);
    setenv("RAVINE_HOT_GEN_DIR", gen_dir, 1);

    // M11: trim_utf8_bound strips stray trailing continuation bytes instead of leaving isolated lead or invalid UTF-8.
    const uint8_t emoji_stray[] = { 't','o','a','s','t',' ', 0xF0, 0x9F, 0x98, 0x80, 0x80, 'X', '\n' };
    CHECK(write(pipe_fds[1], emoji_stray, sizeof emoji_stray) == (ssize_t)sizeof emoji_stray);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    uint8_t tbuf[16] = { 0 };
    uint64_t tlen = ravine_mac_hot_toast(tbuf, 5);
    CHECK(tlen == 4 && tbuf[0] == 0xF0 && tbuf[1] == 0x9F && tbuf[2] == 0x98 && tbuf[3] == 0x80);

    const uint8_t ascii_stray[] = { 't','o','a','s','t',' ', 'A', 0x80, 0x80, 0x80, 0x80, 'X', '\n' };
    CHECK(write(pipe_fds[1], ascii_stray, sizeof ascii_stray) == (ssize_t)sizeof ascii_stray);
    CHECK(ravine_mac_hot_poll_cmd() == RAVINE_HOT_CMD_TOAST);
    tlen = ravine_mac_hot_toast(tbuf, 5);
    CHECK(tlen == 1 && tbuf[0] == 'A');
    tlen = ravine_mac_hot_toast(tbuf, 3);
    CHECK(tlen == 1 && tbuf[0] == 'A');

    close(pipe_fds[0]);
    close(pipe_fds[1]);

    // L4: Failed disk write in put_handoff must NOT clobber prior RAM handoff.
    ravine_mac_hot_reset();
    clear_hot_env();
    char state_ok[PATH_MAX], state_bad[PATH_MAX];
    snprintf(state_ok, sizeof state_ok, "%s/l4_state.bui1", tmp_dir);
    snprintf(state_bad, sizeof state_bad, "%s/no_such_dir/l4_state.bui1", tmp_dir);
    const uint8_t p1[16] = { 'B','U','I','1', 1,0,0,0, 4,0,0,0, 0x11,0x22,0x33,0x44 };
    const uint8_t p2[16] = { 'B','U','I','1', 1,0,0,0, 4,0,0,0, 0xAA,0xBB,0xCC,0xDD };
    setenv("RAVINE_HOT_STATE_FILE", state_ok, 1);
    CHECK(ravine_mac_hot_put_handoff(p1, sizeof p1) == 1);
    setenv("RAVINE_HOT_STATE_FILE", state_bad, 1);
    CHECK(ravine_mac_hot_put_handoff(p2, sizeof p2) == 0);
    uint8_t got[32] = { 0 };
    CHECK(ravine_mac_hot_take_handoff(got, sizeof got) == sizeof p1);
    CHECK(memcmp(got, p1, sizeof p1) == 0);
    unlink(state_ok);

    ravine_mac_hot_reset();
    clear_hot_env();
}

int main(void) {
    @autoreleasepool {
        char tmpl[] = "/private/tmp/ravine-hot-test-XXXXXX";
        char *tmp_dir = mkdtemp(tmpl);
        if (!tmp_dir) {
            perror("mkdtemp");
            return 2;
        }

        test_control_pipe_framing_and_confinement(tmp_dir);
        test_control_uds_channel(tmp_dir);
        test_handoff_ram_and_atomic_disk_checkpoint(tmp_dir);
        test_detached_windows_table();
        test_real_dylib_reload_loop_and_fallback(tmp_dir);
        test_structured_confirmation_logs(tmp_dir);
        test_dump_and_query_commands();
        test_reply_and_frame_ready();
        test_wave_c_hardening_regressions(tmp_dir);

        NSString *nsTmp = [NSString stringWithUTF8String:tmp_dir];
        [[NSFileManager defaultManager] removeItemAtPath:nsTmp error:nil];

        printf("hot_host_tests: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed == 0 ? 0 : 1;
    }
}
