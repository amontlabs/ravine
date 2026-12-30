/*
 * linux_shim_tests.c: Comprehensive C11 unit & integration test suite for ui-blood/linux/.
 *
 * Build & run natively on macOS or Linux (plain, -O2, and ASan+UBSan):
 *   cc -std=c11 -Wall -Wextra -Werror \
 *     linux_shim_tests.c shell_shim_linux.c recipe_linux.c secret_linux.c text_pane_linux.c preview_linux.c \
 *     -lpthread -lm -o /tmp/linux_shim_tests
 *   /tmp/linux_shim_tests
 */
#if defined(__linux__)
#  ifndef _GNU_SOURCE
#    define _GNU_SOURCE
#  endif
#elif defined(__APPLE__)
#  ifndef _DARWIN_C_SOURCE
#    define _DARWIN_C_SOURCE
#  endif
#else
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include "ravine_linux.h"
#include "ravine_linux_internal.h"

#ifdef RAVINE_LINUX_WITH_CLIENT
#  include "../../engine/include/ravine_client.h"
#endif

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#if defined(__linux__)
#  include <linux/capability.h>
#  include <linux/filter.h>
#  include <linux/seccomp.h>
#  include <stddef.h>
#  include <sys/mman.h>
#  include <sys/prctl.h>
#  include <sys/syscall.h>
#  include <sys/uio.h>
#endif
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#  include <mach-o/dyld.h>
#  include <mach/mach.h>
#  include <mach/mach_vm.h>
#endif

#if defined(__has_feature)
#  if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#    define RV_SANITIZED 1
#  endif
#endif
#if !defined(RV_SANITIZED) && (defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__))
#  define RV_SANITIZED 1
#endif
#ifndef RV_SANITIZED
#  define RV_SANITIZED 0
#endif

static int g_checks = 0;
static int g_failed = 0;
static char g_self_exe[PATH_MAX];
/* True where no PrepareForSleep watcher can have been started: no desktop session, or no Linux. */
static bool g_no_sleep_watch = false;

#define CHECK(expr) do { \
    g_checks++; \
    if (!(expr)) { \
        g_failed++; \
        fprintf(stderr, "  FAILED %s:%d: %s\n", __func__, __LINE__, #expr); \
    } \
} while (0)

/* --------------------------------------------------------------------------
 * Test helpers
 * -------------------------------------------------------------------------- */

static void resolve_self_exe(const char *argv0) {
#if defined(__linux__)
    ssize_t n = readlink("/proc/self/exe", g_self_exe, sizeof g_self_exe - 1);
    if (n > 0) {
        g_self_exe[n] = '\0';
        return;
    }
#elif defined(__APPLE__)
    uint32_t sz = (uint32_t)sizeof g_self_exe;
    if (_NSGetExecutablePath(g_self_exe, &sz) == 0) {
        char real[PATH_MAX];
        if (realpath(g_self_exe, real) != NULL) {
            snprintf(g_self_exe, sizeof g_self_exe, "%s", real);
        }
        return;
    }
#endif
    if (argv0 && realpath(argv0, g_self_exe) == NULL) {
        snprintf(g_self_exe, sizeof g_self_exe, "%s", argv0);
    }
}

static void drain_events(void) {
    uint64_t arg = 0;
    while (ravine_linux_poll_event(&arg) != RAVINE_LINUX_NONE) {}
}

static bool next_event_is(uint32_t want_kind, uint64_t want_arg) {
    uint64_t got = 0;
    uint32_t kind = ravine_linux_poll_event(&got);
    if (kind != want_kind || got != want_arg) {
        fprintf(stderr, "  event %u %llu, wanted %u %llu\n",
                kind, (unsigned long long)got, want_kind, (unsigned long long)want_arg);
        return false;
    }
    return true;
}

static bool wait_for_event(uint32_t want_kind, uint64_t *out_arg, uint32_t timeout_ms) {
    uint64_t end = rv_linux_awake_ms() + timeout_ms;
    while (rv_linux_awake_ms() <= end) {
        uint64_t arg = 0;
        uint32_t kind = ravine_linux_poll_event(&arg);
        if (kind == want_kind) {
            if (out_arg) *out_arg = arg;
            return true;
        }
        if (kind == RAVINE_LINUX_NONE) rv_linux_sleep_ms(5);
    }
    return false;
}

static bool wait_for_file(const char *path, uint32_t timeout_ms) {
    uint64_t end = rv_linux_awake_ms() + timeout_ms;
    while (rv_linux_awake_ms() <= end) {
        if (access(path, F_OK) == 0) return true;
        rv_linux_sleep_ms(10);
    }
    return false;
}

/* Whether this process has no child at all, running or ended and not yet waited for. It waits for
 * none: WNOWAIT leaves whatever it finds as it was. */
static bool no_child_left(void) {
    siginfo_t info;
    memset(&info, 0, sizeof info);
    return waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT) < 0 && errno == ECHILD;
}

static void drain_wake(int wake_r) {
    char b[16];
    while (read(wake_r, b, sizeof b) > 0) {}
}

static bool write_file_mode(const char *path, const char *content, mode_t mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd < 0) return false;
    size_t len = strlen(content);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, content + off, len - off);
        if (n > 0) off += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else { close(fd); return false; }
    }
    close(fd);
    return chmod(path, mode) == 0;
}

static char *read_entire_file(const char *path, size_t *out_len) {
    if (out_len) *out_len = 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0) {
        close(fd);
        return NULL;
    }
    size_t sz = (size_t)st.st_size;
    char *buf = malloc(sz + 1u);
    if (!buf) {
        close(fd);
        return NULL;
    }
    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(fd, buf + got, sz - got);
        if (n > 0) got += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    close(fd);
    buf[got] = '\0';
    if (out_len) *out_len = got;
    return buf;
}

static void rm_rf(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) return;
    if (!S_ISDIR(st.st_mode)) {
        (void)unlink(path);
        return;
    }
    DIR *d = opendir(path);
    if (d) {
        struct dirent *ent = NULL;
        while ((ent = readdir(d)) != NULL) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
            char child[PATH_MAX];
            snprintf(child, sizeof child, "%s/%s", path, ent->d_name);
            rm_rf(child);
        }
        closedir(d);
    }
    (void)rmdir(path);
}

static bool make_temp_dir(char out[PATH_MAX], const char *tag) {
    snprintf(out, PATH_MAX, "/tmp/ravine-linux-test-%s-XXXXXX", tag);
    return mkdtemp(out) != NULL;
}

static bool is_valid_utf8_bytes(const uint8_t *buf, size_t len) {
    size_t i = 0;
    while (i < len) {
        uint8_t b = buf[i];
        if (b < 0x80u) {
            i++;
            continue;
        }
        size_t want = (b >= 0xC2u && b <= 0xDFu) ? 2u
                    : (b >= 0xE0u && b <= 0xEFu) ? 3u
                    : (b >= 0xF0u && b <= 0xF4u) ? 4u : 0u;
        if (want == 0 || i + want > len) return false;
        for (size_t k = 1; k < want; k++) {
            if ((buf[i + k] & 0xC0u) != 0x80u) return false;
        }
        if ((b == 0xE0u && buf[i + 1] < 0xA0u) ||
            (b == 0xEDu && buf[i + 1] > 0x9Fu) ||
            (b == 0xF0u && buf[i + 1] < 0x90u) ||
            (b == 0xF4u && buf[i + 1] > 0x8Fu)) {
            return false;
        }
        i += want;
    }
    return true;
}

/* --------------------------------------------------------------------------
 * Synthetic clock for deterministic 200-minute recipe tests
 * -------------------------------------------------------------------------- */

static _Atomic uint64_t g_clock_ahead_ms = 0;
static _Atomic uint64_t g_clock_held_ms = 0;

static uint64_t fake_awake_ms(void) {
    uint64_t held = atomic_load_explicit(&g_clock_held_ms, memory_order_acquire);
    if (held != 0) return held;
    return rv_linux_awake_ms() + atomic_load_explicit(&g_clock_ahead_ms, memory_order_acquire);
}

/* --------------------------------------------------------------------------
 * Process memory scanner for zero-residue secret verification
 * -------------------------------------------------------------------------- */

static int copies_in_memory(const uint8_t *masked, size_t len) {
#if RV_SANITIZED
    (void)masked;
    (void)len;
    return 0;
#elif defined(__APPLE__)
    int found = 0;
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    size_t page_sz = (size_t)sysconf(_SC_PAGESIZE);
    for (;; at += size) {
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &count, &object) != KERN_SUCCESS) {
            return found;
        }
        if ((info.protection & 3) != 3 || size >= (1ULL << 30)) continue;
        for (mach_vm_address_t page = at; page < at + size; page += page_sz) {
            int state = 0, shared = 0;
            if (mach_vm_page_query(mach_task_self(), page, &state, &shared) != KERN_SUCCESS) continue;
            if (!(state & VM_PAGE_QUERY_PAGE_PRESENT)) continue;
            const uint8_t *base = (const uint8_t *)(uintptr_t)page;
            for (size_t off = 0; off + len <= page_sz; off++) {
                size_t i = 0;
                while (i < len && base[off + i] == (uint8_t)~masked[i]) i++;
                if (i == len) found++;
            }
        }
    }
#elif defined(__linux__)
    int found = 0;
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) return -1;
    const size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    const size_t capacity = page_size + len - 1;
    uint8_t *buf = mmap(NULL, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (buf == MAP_FAILED) {
        fclose(f);
        return -1;
    }
    char line[512];
    while (fgets(line, sizeof line, f)) {
        unsigned long long lo = 0, hi = 0;
        char perms[8] = { 0 };
        if (sscanf(line, "%llx-%llx %7s", &lo, &hi, perms) != 3) continue;
        if (perms[0] != 'r' || perms[1] != 'w') continue;
        if (hi <= lo || (hi - lo) >= (1ULL << 28)) continue;
        if (strstr(line, "[vvar]") || strstr(line, "[vdso]")) continue;
        /* rw-p can contain guard pages. Copy through the kernel, retaining only enough
         * overlap to find a value split across adjacent readable pages. */
        size_t carry = 0;
        for (uintptr_t page = lo; page < hi; page += page_size) {
            if (page >= (uintptr_t)buf && page < (uintptr_t)buf + capacity) {
                carry = 0;
                continue;
            }
            struct iovec local = { buf + carry, page_size }, remote = { (void *)page, page_size };
            ssize_t n;
            do {
                n = process_vm_readv(getpid(), &local, 1, &remote, 1, 0);
            } while (n < 0 && errno == EINTR);
            if (n < 0 && errno == EFAULT) {
                carry = 0;
                continue;
            }
            if (n != (ssize_t)page_size) {
                found = -1;
                goto done;
            }
            size_t span = carry + page_size;
            for (size_t off = 0; off + len <= span; off++) {
                size_t i = 0;
                while (i < len && buf[off + i] == (uint8_t)~masked[i]) i++;
                if (i == len) found++;
            }
            carry = len - 1;
            memmove(buf, buf + span - carry, carry);
        }
    }
    if (ferror(f)) found = -1;
done:
    munmap(buf, capacity);
    fclose(f);
    return found;
#else
    (void)masked;
    (void)len;
    return 0;
#endif
}

/* --------------------------------------------------------------------------
 * Subprocess helpers: --fork-race, --starve, --preview-helper
 * -------------------------------------------------------------------------- */

static volatile sig_atomic_t g_fork_race_term = 0;
static int g_fork_race_pipe_w = -1;

static void fork_race_on_term(int sig) {
    (void)sig;
    g_fork_race_term = 1;
    if (g_fork_race_pipe_w >= 0) {
        char b = 1;
        ssize_t n = write(g_fork_race_pipe_w, &b, 1);
        (void)n;
    }
}

static void fork_race_record_pid(int fd, pid_t pid) {
    char buf[32];
    int len = snprintf(buf, sizeof buf, "%d\n", (int)pid);
    if (len > 0) {
        ssize_t n = write(fd, buf, (size_t)len);
        (void)n;
    }
}

static int subproc_fork_race(const char *folder, int keep_leader_alive) {
    char pids_path[PATH_MAX], begun_path[PATH_MAX];
    snprintf(pids_path, sizeof pids_path, "%s/pids", folder);
    snprintf(begun_path, sizeof begun_path, "%s/begun", folder);

    int pids_fd = open(pids_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (pids_fd < 0) return 2;

    int notify[2] = { -1, -1 };
    if (rv_linux_pipe_cloexec(notify) != 0) {
        close(pids_fd);
        return 2;
    }

    fork_race_record_pid(pids_fd, getpid());

    g_fork_race_term = 0;
    g_fork_race_pipe_w = notify[1];
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = fork_race_on_term;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);

    pid_t gc = fork();
    if (gc < 0) return 2;
    if (gc == 0) {
        signal(SIGTERM, SIG_IGN);
        close(notify[1]);
        fork_race_record_pid(pids_fd, getpid());
        int bfd = open(begun_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (bfd >= 0) close(bfd);
        char b = 0;
        while (read(notify[0], &b, 1) < 0 && errno == EINTR) {}
        close(notify[0]);
        for (int i = 0; i < 30; i++) {
            pid_t sub = fork();
            if (sub == 0) {
                signal(SIGTERM, SIG_IGN);
                fork_race_record_pid(pids_fd, getpid());
                close(pids_fd);
                for (int s = 0; s < 300; s++) rv_linux_sleep_ms(100);
                _exit(0);
            }
            if (sub > 0) fork_race_record_pid(pids_fd, sub);
            rv_linux_sleep_ms(15);
        }
        close(pids_fd);
        for (int s = 0; s < 300; s++) rv_linux_sleep_ms(100);
        _exit(0);
    }

    close(notify[0]);
    if (!keep_leader_alive) {
        while (!g_fork_race_term) rv_linux_sleep_ms(5);
        close(notify[1]);
        close(pids_fd);
        _exit(0);
    }
    for (int s = 0; s < 300; s++) rv_linux_sleep_ms(100);
    close(notify[1]);
    close(pids_fd);
    _exit(0);
}

static uint64_t recipe_alone_subproc(void) {
    uint64_t arg = 99;
    const char *p = "/ignored";
    const char *d = "/tmp/d";
    const char *r = "dev";
    const char *n = "box";
    const char *m = "isolated";
    if (ravine_linux_run_recipe(
            (const uint8_t *)p, strlen(p),
            (const uint8_t *)d, strlen(d),
            (const uint8_t *)r, strlen(r),
            NULL, 0,
            (const uint8_t *)n, strlen(n),
            (const uint8_t *)m, strlen(m)) != 1) {
        return arg;
    }
    for (int i = 0; i < 1000; i++) {
        uint32_t ev = ravine_linux_poll_event(&arg);
        if (ev == RAVINE_LINUX_RECIPE_DONE) return arg;
        rv_linux_sleep_ms(5);
    }
    return 99;
}

static int subproc_starve(int room, const char *ravine_script) {
    enum { MOST = 256 };
    int filler[MOST];
    int n = 0;

    /* Warm up with /bin/sh -c true equivalent. */
    const char *true_bin = (access("/usr/bin/true", X_OK) == 0) ? "/usr/bin/true" : "/bin/true";
    setenv("RAVINE_CLI_BIN", true_bin, 1);
    uint64_t warm = recipe_alone_subproc();
    if (warm != 1) {
        uint8_t werr[4096];
        uint64_t wlen = ravine_linux_recipe_error(werr, sizeof werr);
        fprintf(stderr, "  [starve room=%d] warm=%llu werr=[%.*s]\n",
                room, (unsigned long long)warm, (int)(wlen > 120 ? 120 : wlen), (const char *)werr);
        return 2;
    }

    struct rlimit few;
    few.rlim_cur = MOST;
    few.rlim_max = MOST;
    if (setrlimit(RLIMIT_NOFILE, &few) != 0) {
        fprintf(stderr, "  [starve room=%d] setrlimit errno=%d\n", room, errno);
        return 2;
    }

    while (n < MOST) {
        int fd = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (fd < 0) break;
        filler[n++] = fd;
    }
    if (n < room) {
        fprintf(stderr, "  [starve room=%d] n=%d < room\n", room, n);
        return 2;
    }
    for (int i = 0; i < room; i++) {
        close(filler[--n]);
    }

    setenv("RAVINE_CLI_BIN", ravine_script, 1);
    uint64_t was_done = recipe_alone_subproc();

    uint8_t errbuf[4096];
    uint64_t elen = ravine_linux_recipe_error(errbuf, sizeof errbuf);

    /* Ensure fd 0 (stdin) was never accidentally closed! */
    bool stdin_ok = (fcntl(STDIN_FILENO, F_GETFD) != -1);

    while (n > 0) close(filler[--n]);

    setenv("RAVINE_CLI_BIN", true_bin, 1);
    uint64_t after_done = recipe_alone_subproc();
    if (!stdin_ok || was_done > 1 || (was_done == 0) != (elen > 0) || after_done != 1) {
        uint8_t aerr[4096];
        uint64_t alen = ravine_linux_recipe_error(aerr, sizeof aerr);
        fprintf(stderr, "  [starve room=%d] stdin_ok=%d was_done=%llu elen=%llu after_done=%llu err=[%.*s] after_err=[%.*s]\n",
                room, (int)stdin_ok, (unsigned long long)was_done, (unsigned long long)elen,
                (unsigned long long)after_done, (int)(elen > 80 ? 80 : elen), (const char *)errbuf,
                (int)(alen > 80 ? 80 : alen), (const char *)aerr);
        return 2;
    }
    static const char want[] = "The ravine command could not be started.";
    bool exact_not_started = (was_done == 0 && elen == sizeof(want) - 1u && memcmp(errbuf, want, elen) == 0);
    return exact_not_started ? 0 : 1;
}

static int subproc_preview_helper(const char *log_path, const char *pid_path, int mode) {
    int pfd = open(pid_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (pfd >= 0) {
        char pbuf[32];
        int pn = snprintf(pbuf, sizeof pbuf, "%d\n", (int)getpid());
        if (pn > 0) {
            ssize_t wr = write(pfd, pbuf, (size_t)pn);
            (void)wr;
        }
        close(pfd);
    }

    if (mode == 2) {
        /* Stalled helper: never reads stdin so the control pipe fills and stays full. */
        for (int i = 0; i < 300; i++) rv_linux_sleep_ms(100);
        return 0;
    }

    int lfd = open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (lfd < 0) return 2;

    char buf[4096];
    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
        if (n > 0) {
            ssize_t wr = write(lfd, buf, (size_t)n);
            (void)wr;
            if (mode == 1) {
                close(lfd);
                return 0;
            }
            if (strstr(buf, "\"op\":\"close\"") != NULL) {
                close(lfd);
                return 0;
            }
        } else if (n == 0) {
            break;
        } else if (errno != EINTR) {
            break;
        }
    }
    close(lfd);
    return 0;
}

static int subproc_cloexec_stdio(const char *script_path) {
    /* Close stdin & stdout so pipe2/open can reuse fd 0/1; recipe_linux must clear FD_CLOEXEC. */
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    setenv("RAVINE_CLI_BIN", script_path, 1);
    uint64_t arg = recipe_alone_subproc();
    if (arg != 0) return 2;
    uint8_t err[256];
    uint64_t len = ravine_linux_recipe_error(err, sizeof err);
    return (len == 14 && memcmp(err, "stdio-ok-check", 14) == 0) ? 0 : 3;
}

#ifdef RAVINE_LINUX_WITH_CLIENT
static bool g_mock_lock_free = true;
static const char *g_mock_plan_json = NULL;
static char g_mock_spawn_plan[1024];
static char g_mock_spawn_log[PATH_MAX];
static bool g_mock_spawn_log_null = false;
static int  g_mock_spawn_calls = 0;
/* When set, ravine_launcher_spawn starts this script as `<script> --data <data> --managed-by-app`. */
static char g_mock_spawn_script[PATH_MAX];
static char g_mock_spawn_data[PATH_MAX];

/* What the stateless checks answer, and what they were asked. Buffers handed out and not yet freed
 * are counted, so that a wrapper that keeps one is seen. */
static _Atomic int g_mock_live_bufs = 0;
static _Atomic int g_mock_client_calls = 0;
static int32_t     g_mock_status_code = RAVINE_OK;
static const char *g_mock_status_message = NULL;
static const char *g_mock_out_text = NULL;
static bool        g_mock_record = true;
static int32_t     g_mock_seen_kind = 0;
static char        g_mock_seen[4][128];
static size_t      g_mock_seen_len[4];

static RavineBuf mock_buf(const char *text) {
    if (!text) return (RavineBuf){ NULL, 0 };
    size_t len = strlen(text);
    uint8_t *copy = malloc(len + 1u);
    if (!copy) return (RavineBuf){ NULL, 0 };
    memcpy(copy, text, len + 1u);
    atomic_fetch_add(&g_mock_live_bufs, 1);
    return (RavineBuf){ copy, len };
}

static RavineStatus mock_status(void) {
    atomic_fetch_add(&g_mock_client_calls, 1);
    return (RavineStatus){ .code = g_mock_status_code, .message = mock_buf(g_mock_status_message) };
}

static void mock_see(int slot, RavineStr text) {
    if (!g_mock_record) return;
    size_t n = text.len < sizeof g_mock_seen[slot] - 1u ? text.len : sizeof g_mock_seen[slot] - 1u;
    if (text.ptr && n > 0) memcpy(g_mock_seen[slot], text.ptr, n);
    g_mock_seen[slot][n] = '\0';
    g_mock_seen_len[slot] = text.len;
}

static void mock_answers(int32_t code, const char *message, const char *out_text) {
    g_mock_status_code = code;
    g_mock_status_message = message;
    g_mock_out_text = out_text;
}

static bool mock_saw(int slot, const char *want) {
    return g_mock_seen_len[slot] == strlen(want) && strcmp(g_mock_seen[slot], want) == 0;
}

RavineStatus ravine_buf_free(RavineBuf *buf) {
    if (buf && buf->ptr) {
        free(buf->ptr);
        buf->ptr = NULL;
        buf->len = 0;
        atomic_fetch_sub(&g_mock_live_bufs, 1);
    }
    return (RavineStatus){ .code = RAVINE_OK, .message = { NULL, 0 } };
}

RavineStatus ravine_launcher_lock_free(RavineStr data_dir, bool *out_free) {
    (void)data_dir;
    if (out_free) *out_free = g_mock_lock_free;
    return (RavineStatus){ .code = RAVINE_OK, .message = { NULL, 0 } };
}

RavineStatus ravine_launcher_resolve(RavineStr config_json, RavineBuf *out_plan_json) {
    (void)config_json;
    if (!g_mock_plan_json || !out_plan_json) {
        return (RavineStatus){ .code = RAVINE_INVALID_ARGUMENT, .message = { NULL, 0 } };
    }
    *out_plan_json = mock_buf(g_mock_plan_json);
    if (!out_plan_json->ptr) return (RavineStatus){ .code = RAVINE_OUT_OF_MEMORY, .message = { NULL, 0 } };
    return (RavineStatus){ .code = RAVINE_OK, .message = { NULL, 0 } };
}

RavineStatus ravine_launcher_spawn(RavineStr plan_json, RavineStr log_path, RavineStr env_json, int32_t *out_pid) {
    (void)env_json;
    g_mock_spawn_calls++;
    size_t plen = plan_json.len < sizeof g_mock_spawn_plan - 1u ? plan_json.len : sizeof g_mock_spawn_plan - 1u;
    if (plan_json.ptr && plen > 0) memcpy(g_mock_spawn_plan, plan_json.ptr, plen);
    g_mock_spawn_plan[plen] = '\0';
    g_mock_spawn_log_null = (log_path.ptr == NULL || log_path.len == 0);
    if (!g_mock_spawn_log_null) {
        size_t llen = log_path.len < sizeof g_mock_spawn_log - 1u ? log_path.len : sizeof g_mock_spawn_log - 1u;
        memcpy(g_mock_spawn_log, log_path.ptr, llen);
        g_mock_spawn_log[llen] = '\0';
    } else {
        g_mock_spawn_log[0] = '\0';
    }
    if (g_mock_spawn_script[0] != '\0') {
        pid_t pid = fork();
        if (pid < 0) return (RavineStatus){ .code = RAVINE_INVALID_ARGUMENT, .message = { NULL, 0 } };
        if (pid == 0) {
            (void)setsid();
            execl(g_mock_spawn_script, g_mock_spawn_script, "--data", g_mock_spawn_data, "--managed-by-app", (char *)NULL);
            _exit(127);
        }
        if (out_pid) *out_pid = (int32_t)pid;
        return (RavineStatus){ .code = RAVINE_OK, .message = { NULL, 0 } };
    }
    if (out_pid) *out_pid = 999999;
    return (RavineStatus){ .code = RAVINE_OK, .message = { NULL, 0 } };
}

RavineStatus ravine_text_check(int32_t kind, RavineStr text) {
    if (g_mock_record) g_mock_seen_kind = kind;
    mock_see(0, text);
    return mock_status();
}

RavineStatus ravine_hosts_infer_name(RavineStr ssh_target, RavineBuf *out_name) {
    mock_see(0, ssh_target);
    if (out_name && g_mock_status_code == RAVINE_OK) *out_name = mock_buf(g_mock_out_text);
    return mock_status();
}

RavineStatus ravine_version_info(RavineBuf *out_json) {
    if (out_json && g_mock_status_code == RAVINE_OK) *out_json = mock_buf(g_mock_out_text);
    return mock_status();
}

RavineStatus ravine_extension_files_check(RavineStr manifest_path, RavineStr manifest_json) {
    mock_see(0, manifest_path);
    mock_see(1, manifest_json);
    return mock_status();
}

RavineStatus ravine_extension_refusal_about(
    RavineStr manifest_path, RavineStr manifest_json, RavineStr reason, RavineStr field, RavineBuf *out_text) {
    mock_see(0, manifest_path);
    mock_see(1, manifest_json);
    mock_see(2, reason);
    mock_see(3, field);
    if (out_text && g_mock_status_code == RAVINE_OK) *out_text = mock_buf(g_mock_out_text);
    return mock_status();
}
#endif

/* --------------------------------------------------------------------------
 * Test 1: ABI constants, WGSL parity, material registration, math spot-checks
 * -------------------------------------------------------------------------- */

typedef struct {
    uint32_t slots[3];
    char     names[3][32];
    size_t   src_lens[3];
    int      count;
} MatRecord;

static uint32_t mock_mat_register(
    uint64_t host, uint32_t slot,
    const char *wgsl_src, uint64_t wgsl_len,
    const char *fn_name, uint64_t fn_len,
    void *ctx) {
    MatRecord *rec = (MatRecord *)ctx;
    if (host == 0 || slot < 1 || slot > 3 || !wgsl_src || wgsl_len == 0 || !fn_name || fn_len == 0) {
        return 0;
    }
    int idx = rec->count;
    if (idx < 3) {
        rec->slots[idx] = slot;
        rec->src_lens[idx] = (size_t)wgsl_len;
        size_t copy = fn_len < sizeof rec->names[idx] - 1 ? (size_t)fn_len : sizeof rec->names[idx] - 1;
        memcpy(rec->names[idx], fn_name, copy);
        rec->names[idx][copy] = '\0';
    }
    rec->count++;
    return 1;
}

static float srgb_to_lin_cpu(float c) {
    return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f);
}

static float lin_to_srgb_cpu(float l) {
    if (l < 0.0f) l = 0.0f;
    if (l > 1.0f) l = 1.0f;
    return l <= 0.0031308f ? l * 12.92f : 1.055f * powf(l, 1.0f / 2.4f) - 0.055f;
}

static void test_abi_and_wgsl_parity(void) {
    /* Exact event discriminant parity with ravine_mac.h */
    CHECK(RAVINE_HOST_NONE == 0 && RAVINE_LINUX_NONE == 0 && RAVINE_MAC_NONE == 0);
    CHECK(RAVINE_HOST_APPEARANCE == 1 && RAVINE_LINUX_APPEARANCE == 1 && RAVINE_MAC_APPEARANCE == 1);
    CHECK(RAVINE_HOST_REOPEN == 2 && RAVINE_HOST_QUIT == 3 && RAVINE_HOST_STATUS_ITEM == 4);
    CHECK(RAVINE_HOST_SECRET_KEY == 5 && RAVINE_HOST_SECRET_FOCUS == 6 && RAVINE_HOST_SECRET_LINES == 7);
    CHECK(RAVINE_HOST_PANE_KEY == 8 && RAVINE_HOST_PREVIEW_CLOSED == 9 && RAVINE_HOST_RECIPE_DONE == 10);
    CHECK(RAVINE_HOST_NEW_COMPUTER == 32 && RAVINE_HOST_QUIT_OTHER == 41);
    CHECK(RAVINE_HOST_DARK == 1 && RAVINE_HOST_MORE_CONTRAST == 2 && RAVINE_HOST_LESS_MOTION == 4);
    CHECK(RAVINE_HOST_LOOK_SYSTEM == 0 && RAVINE_HOST_LOOK_DARK == 1 && RAVINE_HOST_LOOK_LIGHT == 2);
    CHECK(RAVINE_HOST_CAN_INSPECT == 1 && RAVINE_HOST_CAN_RECONNECT == 2 && RAVINE_HOST_QUIT_STOPS == 4);

    /* Embedded WGSL must match ui-blood/linux/materials.wgsl on disk byte-for-byte. */
    size_t emb_len = 0;
    const char *emb = ravine_linux_materials_wgsl(&emb_len);
    CHECK(emb != NULL && emb_len > 2000);

    char wgsl_path[PATH_MAX];
    const char *this_file = __FILE__;
    const char *slash = strrchr(this_file, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - this_file);
        snprintf(wgsl_path, sizeof wgsl_path, "%.*s/materials.wgsl", (int)dlen, this_file);
    } else {
        snprintf(wgsl_path, sizeof wgsl_path, "materials.wgsl");
    }
    size_t disk_len = 0;
    char *disk = read_entire_file(wgsl_path, &disk_len);
    CHECK(disk != NULL && disk_len == emb_len && memcmp(disk, emb, emb_len) == 0);
    if (disk) {
        /* Verify exact wgpu_linux.c / shaders.wgsl.inc bindings & entry points. */
        CHECK(strstr(disk, "@group(0) @binding(0) var<uniform> u: FrameUniforms;") != NULL);
        CHECK(strstr(disk, "@group(0) @binding(1) var<storage, read> quads: array<QuadInst>;") != NULL);
        CHECK(strstr(disk, "@group(0) @binding(3) var<storage, read> clips: array<ClipRect>;") != NULL);
        CHECK(strstr(disk, "fn quad_vs(") != NULL);
        CHECK(strstr(disk, "fn rv_raised(") != NULL);
        CHECK(strstr(disk, "fn rv_recess(") != NULL);
        CHECK(strstr(disk, "fn rv_ridge(") != NULL);
        CHECK(strstr(disk, "unpack2x16float") != NULL);
        CHECK(strstr(disk, "arrayLength(&clips)") != NULL);
        /* Verify balanced braces, brackets, and parentheses across non-comment WGSL code. */
        int braces = 0, parens = 0, brackets = 0;
        bool balanced = true;
        bool in_line_comment = false;
        for (size_t i = 0; i < disk_len; i++) {
            if (in_line_comment) {
                if (disk[i] == '\n') in_line_comment = false;
                continue;
            }
            if (disk[i] == '/' && i + 1 < disk_len && disk[i + 1] == '/') {
                in_line_comment = true;
                i++;
                continue;
            }
            if (disk[i] == '{') braces++;
            else if (disk[i] == '}') braces--;
            else if (disk[i] == '(') parens++;
            else if (disk[i] == ')') parens--;
            else if (disk[i] == '[') brackets++;
            else if (disk[i] == ']') brackets--;
            if (braces < 0 || parens < 0 || brackets < 0) balanced = false;
        }
        CHECK(balanced && braces == 0 && parens == 0 && brackets == 0);
        /* Verify no accidental MSL/GLSL-only keywords leaked into WGSL. */
        CHECK(strstr(disk, "discard_fragment") == NULL);
        CHECK(strstr(disk, "float2") == NULL && strstr(disk, "float3") == NULL && strstr(disk, "float4") == NULL);
        CHECK(strstr(disk, "[[stage_in]]") == NULL && strstr(disk, "device const") == NULL);
        free(disk);
    }

    /* Material hook registration: 0 without hook, 0 on host==0, 1 with hook registering slots 1..3. */
    ravine_linux_set_material_register_hook(NULL, NULL);
    CHECK(ravine_linux_register_materials(1) == 0);
    MatRecord rec;
    memset(&rec, 0, sizeof rec);
    ravine_linux_set_material_register_hook(mock_mat_register, &rec);
    CHECK(ravine_linux_register_materials(0) == 0 && rec.count == 0);
    CHECK(ravine_host_register_materials(42) == 1 && rec.count == 3);
    CHECK(rec.slots[0] == 1 && strcmp(rec.names[0], "rv_raised") == 0 && rec.src_lens[0] == emb_len);
    CHECK(rec.slots[1] == 2 && strcmp(rec.names[1], "rv_recess") == 0);
    CHECK(rec.slots[2] == 3 && strcmp(rec.names[2], "rv_ridge") == 0);
    ravine_linux_set_material_register_hook(NULL, NULL);

    /* Verify rv_ridge contour opacity & sRGB round-trip math matching shim_tests.m. */
    float bg_srgb = (float)0x12 / 255.0f;
    float fg_srgb = ((float)0x12 + 0.94f * ((float)0xa1 - (float)0x12)) / 255.0f;
    float blended_09 = lin_to_srgb_cpu(srgb_to_lin_cpu(bg_srgb + 0.09f * (fg_srgb - bg_srgb)));
    int level_09 = (int)lroundf(blended_09 * 255.0f);
    CHECK(abs(level_09 - 0x1e) <= 1);
}

/* --------------------------------------------------------------------------
 * Test 2: Event ring buffer, coalescing, eviction, wake pipe
 * -------------------------------------------------------------------------- */

static void test_event_ring_and_wake(int wake_r, int wake_w) {
    (void)wake_w;
    drain_events();
    char b[16];
    while (read(wake_r, b, sizeof b) > 0) {}

    /* Pushing 3 events writes exactly 1 wake byte on 0 -> 1 transition. */
    for (uint32_t i = 0; i < 3; i++) {
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, i));
    }
    struct pollfd pfd = { .fd = wake_r, .events = POLLIN, .revents = 0 };
    CHECK(poll(&pfd, 1, 0) == 1);
    CHECK(read(wake_r, b, sizeof b) == 1);
    for (uint32_t i = 0; i < 3; i++) {
        CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, i));
    }
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* Queue overflow > 256: oldest normal events kept, excess dropped. */
    for (uint32_t i = 0; i < 400; i++) {
        bool ok = ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, i);
        CHECK(ok == (i < 256));
    }
    CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 0));
    drain_events();

    /* Must-arrive eviction: evicts oldest non-must-arrive while preserving earlier must-arrive. */
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t k = (i == 0) ? RAVINE_LINUX_PREVIEW_CLOSED : RAVINE_LINUX_PANE_KEY;
        CHECK(ravine_linux_push_event(k, i));
    }
    CHECK(ravine_linux_push_event(RAVINE_LINUX_QUIT, 1));
    CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 0));
    bool order_ok = true;
    for (uint32_t i = 2; i < 256; i++) {
        uint64_t got = 0;
        if (ravine_linux_poll_event(&got) != RAVINE_LINUX_PANE_KEY || got != i) order_ok = false;
    }
    CHECK(order_ok);
    CHECK(next_event_is(RAVINE_LINUX_QUIT, 1));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_answer_quit(true) == 1 && ravine_linux_answer_quit(true) == 0);

    /* Full of must-arrive events: refuses rather than dropping any must-arrive. */
    for (uint32_t i = 0; i < 256; i++) {
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PREVIEW_CLOSED, i));
    }
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_QUIT, 1));
    CHECK(ravine_linux_answer_quit(true) == 0);
    drain_events();

    /* Invalid wake_fd leaves existing wake pipe intact. */
    int closed = dup(wake_r);
    CHECK(closed >= 0);
    close(closed);
    CHECK(ravine_linux_install_menus(closed) == 0);
    while (read(wake_r, b, sizeof b) > 0) {}
    CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 7));
    CHECK(read(wake_r, b, sizeof b) == 1);
    drain_events();

    /* Appearance coalescing: consecutive updates collapse to the latest look. */
    ravine_linux_set_appearance(RAVINE_LINUX_LOOK_DARK);
    ravine_linux_set_appearance(RAVINE_LINUX_LOOK_LIGHT);
    ravine_linux_set_appearance(RAVINE_LINUX_LOOK_DARK);
    uint64_t look = 0;
    CHECK(ravine_host_poll_event(&look) == RAVINE_HOST_APPEARANCE);
    CHECK((look & RAVINE_HOST_DARK) != 0 && (look >> 8) == RAVINE_HOST_LOOK_DARK);
    CHECK(next_event_is(RAVINE_HOST_NONE, 0));
}

/* --------------------------------------------------------------------------
 * Test 3: Locked secret buffer, UTF-8 editing, zero-residue scan, multi-line
 * -------------------------------------------------------------------------- */

static void fill_random_masked(uint8_t *masked, size_t len, uint32_t seed) {
    static const char alpha[] = "abcdefghijklmnopqrstuvwxyz234567";
    uint32_t s = seed ^ (uint32_t)getpid();
    for (size_t i = 0; i < len; i++) {
        s = s * 1664525u + 1013904223u;
        masked[i] = (uint8_t)~((uint8_t)alpha[(s >> 24) & 31u]);
    }
}

static void insert_masked(uint64_t host, const uint8_t *masked, size_t len) {
    uint8_t tmp[64];
    for (size_t i = 0; i < len; i++) tmp[i] = (uint8_t)~masked[i];
    CHECK(ravine_linux_secret_insert(host, tmp, len));
    rv_linux_secure_zero(tmp, sizeof tmp);
}

static void test_secret_buffer(void) {
    const uint64_t host = 101;
    drain_events();

    ravine_host_secret_show(host, 500, 60, 200, 28, true);
    CHECK(ravine_linux_secret_is_visible(host) && !ravine_linux_secret_is_focused(host));

    ravine_host_secret_focus(host);
    CHECK(ravine_linux_secret_is_focused(host) && next_event_is(RAVINE_LINUX_SECRET_FOCUS, 1));
    /* Focusing again emits no duplicate focus event. */
    ravine_linux_secret_focus(host);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* UTF-8 typing, cursor movement, mid-insert, backspace, forward-delete. */
    const char *u1 = "a\xC3\xA9" "z"; /* "aéz" (4 bytes, 3 codepoints) */
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)u1, strlen(u1)));
    CHECK(ravine_linux_secret_glyph_count(host) == 3 && ravine_linux_secret_cursor_glyph(host) == 3);
    /* Move left 1 codepoint (before 'z'), insert "£" (C2 A3). */
    CHECK(ravine_linux_secret_move_cursor(host, -1));
    CHECK(ravine_linux_secret_cursor_glyph(host) == 2);
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"\xC2\xA3", 2));
    CHECK(ravine_linux_secret_glyph_count(host) == 4 && ravine_linux_secret_cursor_glyph(host) == 3);
    /* Backspace removes whole 2-byte '£'. */
    CHECK(ravine_linux_secret_backspace(host));
    CHECK(ravine_linux_secret_glyph_count(host) == 3 && ravine_linux_secret_cursor_glyph(host) == 2);
    /* Delete forward removes 'z'. */
    CHECK(ravine_linux_secret_delete_forward(host));
    CHECK(ravine_linux_secret_glyph_count(host) == 2 && ravine_linux_secret_cursor_glyph(host) == 2);
    /* Home + insert '!' -> "!aé" */
    CHECK(ravine_linux_secret_cursor_home(host));
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"!", 1));
    CHECK(ravine_linux_secret_cursor_end(host));
    CHECK(ravine_linux_secret_cursor_glyph(host) == 3);

    /* Repositioning via secret_show preserves buffer contents. */
    ravine_linux_secret_show(host, 520, 80, 210, 28, false);

    uint8_t out[64];
    uint64_t out_len = 0;
    CHECK(ravine_host_secret_take(host, out, sizeof out, &out_len) == 1);
    CHECK(out_len == 4 && memcmp(out, "!a\xC3\xA9", 4) == 0);
    rv_linux_secure_zero(out, sizeof out);
    /* Second take returns 0 (emptied!). */
    CHECK(ravine_linux_secret_take(host, out, sizeof out, &out_len) == 0 && out_len == 0);

    /* Zero-residue memory scan: present while held, 0 copies after take! */
    uint8_t masked[32];
    fill_random_masked(masked, sizeof masked, 0x12345678u);
    insert_masked(host, masked, sizeof masked);
#if defined(__linux__) && !RV_SANITIZED
    /* Like thread guards, a page past EOF looks rw-p in maps but faults on access. */
    FILE *empty = tmpfile();
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    void *hole = empty ? mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE, fileno(empty), 0) : MAP_FAILED;
    CHECK(hole != MAP_FAILED);
#endif
    CHECK(RV_SANITIZED || copies_in_memory(masked, sizeof masked) > 0);
#if defined(__linux__) && !RV_SANITIZED
    if (hole != MAP_FAILED) munmap(hole, page_size);
    if (empty) fclose(empty);
#endif
    CHECK(ravine_linux_secret_take(host, out, sizeof out, &out_len) == 1 && out_len == sizeof masked);
    bool match = true;
    for (size_t i = 0; i < sizeof masked; i++) {
        if (out[i] != (uint8_t)~masked[i]) match = false;
    }
    CHECK(match);
    rv_linux_secure_zero(out, sizeof out);
    CHECK(RV_SANITIZED || copies_in_memory(masked, sizeof masked) == 0);

    /* Backspace zeroes vacated bytes in memory immediately (zero residue!). */
    fill_random_masked(masked, 24, 0x22334455u);
    insert_masked(host, masked, 24);
    CHECK(RV_SANITIZED || copies_in_memory(masked, 24) > 0);
    CHECK(ravine_linux_secret_backspace(host));
    CHECK(RV_SANITIZED || copies_in_memory(masked, 24) == 0);
    CHECK(ravine_linux_secret_clear(host));
    CHECK(RV_SANITIZED || copies_in_memory(masked, 23) == 0);

    /* Too-small cap: returns 0, zeroes out, AND wipes the secret field. */
    fill_random_masked(masked, 32, 0x87654321u);
    insert_masked(host, masked, 32);
    memset(out, 0xAA, 16);
    CHECK(ravine_linux_secret_take(host, out, 10, &out_len) == 0 && out_len == 0);
    for (int i = 0; i < 10; i++) CHECK(out[i] == 0);
    CHECK(ravine_linux_secret_glyph_count(host) == 0);
    CHECK(RV_SANITIZED || copies_in_memory(masked, 32) == 0);

    /* Single trailing line endings stripped cleanly; multi-line rejected with RAVINE_MAC_SECRET_LINES. */
    drain_events();
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"line\n", 5));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"_two\r\n", 6));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"\n", 1));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    static const char *const MULTI[] = {
        "two\nlines", "two\r\nlines", "two\rlines", "\n\n", "a\vb", "a\fb",
        "a\xC2\x85" "b", "a\xE2\x80\xA8" "b", "a\xE2\x80\xA9" "b"
    };
    for (size_t i = 0; i < sizeof MULTI / sizeof *MULTI; i++) {
        CHECK(!ravine_linux_secret_insert(host, (const uint8_t *)MULTI[i], strlen(MULTI[i])));
        CHECK(next_event_is(RAVINE_MAC_SECRET_LINES, 0));
    }
    CHECK(ravine_linux_secret_take(host, out, sizeof out, &out_len) == 1);
    CHECK(out_len == 8 && memcmp(out, "line_two", 8) == 0);
    rv_linux_secure_zero(out, sizeof out);

    /* Keys: Return/Escape keep focus; Tab/Shift-Tab resign focus BEFORE key event; copy keys refused. */
    CHECK(ravine_linux_secret_key(host, RAVINE_HOST_KEY_RETURN, false));
    CHECK(ravine_linux_secret_key(host, RAVINE_HOST_KEY_ESCAPE, false));
    CHECK(ravine_linux_secret_is_focused(host));
    CHECK(next_event_is(RAVINE_LINUX_SECRET_KEY, 13) && next_event_is(RAVINE_LINUX_SECRET_KEY, 27));
    CHECK(!ravine_linux_secret_key(host, 'c', false)); /* copy disabled */
    CHECK(ravine_linux_secret_key(host, RAVINE_HOST_KEY_TAB, false));
    CHECK(!ravine_linux_secret_is_focused(host));
    CHECK(next_event_is(RAVINE_LINUX_SECRET_FOCUS, 0) && next_event_is(RAVINE_LINUX_SECRET_KEY, 9));

    ravine_linux_secret_focus(host);
    CHECK(next_event_is(RAVINE_LINUX_SECRET_FOCUS, 1));
    CHECK(ravine_linux_secret_key(host, RAVINE_HOST_KEY_TAB, true));
    CHECK(next_event_is(RAVINE_LINUX_SECRET_FOCUS, 0) && next_event_is(RAVINE_LINUX_SECRET_KEY, 25));

    /* App hide & window close zeroize immediately. */
    fill_random_masked(masked, 24, 0xCAFEBABEu);
    insert_masked(host, masked, 24);
    CHECK(RV_SANITIZED || copies_in_memory(masked, 24) > 0);
    ravine_linux_secret_on_app_hide();
    CHECK(ravine_linux_secret_glyph_count(host) == 0);
    CHECK(RV_SANITIZED || copies_in_memory(masked, 24) == 0);

    fill_random_masked(masked, 24, 0xDEADBEEFu);
    insert_masked(host, masked, 24);
    ravine_linux_note_window_closed(host);
    CHECK(!ravine_linux_secret_is_visible(host));
    CHECK(RV_SANITIZED || copies_in_memory(masked, 24) == 0);

    /* Safe no-op calls on hidden/null host. */
    ravine_host_secret_hide(host);
    CHECK(ravine_linux_secret_take(host, NULL, 0, NULL) == 0);
}

/* --------------------------------------------------------------------------
 * A secret field whose page cannot be kept out of swap, core dumps and forks takes no input
 * -------------------------------------------------------------------------- */

/* Declared here and in secret_linux.c: ravine_linux.h holds only what ravine_mac.h also has. */
const char *ravine_linux_secret_refusal(uint64_t host);

/* How many bytes of address space this process maps. It allocates nothing, so that two answers differ
 * only by what was mapped in between. */
static uint64_t mapped_bytes(void) {
    uint64_t total = 0;
#if defined(__APPLE__)
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    for (;; at += size) {
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &count, &object) != KERN_SUCCESS) {
            return total;
        }
        total += size;
    }
#elif defined(__linux__)
    static char maps[1u << 20];
    int fd = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t len = 0;
    ssize_t n;
    while (len < sizeof maps - 1 && (n = read(fd, maps + len, sizeof maps - 1 - len)) > 0) len += (size_t)n;
    close(fd);
    maps[len] = '\0';
    for (char *line = maps; line && *line; line = strchr(line, '\n')) {
        if (*line == '\n') line++;
        char *end = NULL;
        unsigned long long lo = strtoull(line, &end, 16);
        if (end == line || *end != '-') break;
        total += strtoull(end + 1, NULL, 16) - lo;
    }
    return total;
#else
    return total;
#endif
}

static void check_secret_refused(uint64_t host) {
    const uint8_t typed[] = "a value that must not be kept";
    uint8_t out[64];
    uint64_t out_len = 99;
    uint64_t before = mapped_bytes();
    ravine_linux_secret_show(host, 10, 10, 200, 28, true);
    CHECK(before > 0 && mapped_bytes() == before);
    const char *why = ravine_linux_secret_refusal(host);
    CHECK(why != NULL && strcmp(why, "memory_not_locked") == 0);
    ravine_linux_secret_focus(host);
    CHECK(!ravine_linux_secret_is_visible(host) && !ravine_linux_secret_is_focused(host));
    CHECK(!ravine_linux_secret_insert(host, typed, sizeof typed - 1));
    CHECK(ravine_linux_secret_glyph_count(host) == 0);
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_secret_take(host, out, sizeof out, &out_len) == 0 && out_len == 0);
    CHECK(out[0] == 0 && memcmp(out, out + 1, sizeof out - 1) == 0);
}

/* The field works once its page can be kept, and hiding it unmaps the page and forgets the refusal. */
static void check_secret_taken(uint64_t host) {
    uint64_t before = mapped_bytes();
    ravine_linux_secret_show(host, 10, 10, 200, 28, true);
    CHECK(ravine_linux_secret_is_visible(host) && ravine_linux_secret_refusal(host) == NULL);
    CHECK(mapped_bytes() > before);
    CHECK(ravine_linux_secret_insert(host, (const uint8_t *)"abc", 3) && ravine_linux_secret_glyph_count(host) == 3);
    ravine_linux_secret_hide(host);
    CHECK(mapped_bytes() == before && ravine_linux_secret_refusal(host) == NULL);
}

static bool set_memlock(rlim_t bytes) {
    struct rlimit limit;
    if (getrlimit(RLIMIT_MEMLOCK, &limit) != 0) return false;
    limit.rlim_cur = bytes == RLIM_INFINITY || bytes > limit.rlim_max ? limit.rlim_max : bytes;
    return setrlimit(RLIMIT_MEMLOCK, &limit) == 0;
}

/* CAP_IPC_LOCK, which root has, locks memory whatever the limit says. */
static bool drop_ipc_lock(void) {
#if defined(__linux__)
    struct __user_cap_header_struct head = { _LINUX_CAPABILITY_VERSION_3, 0 };
    struct __user_cap_data_struct caps[2];
    memset(caps, 0, sizeof caps);
    if (syscall(SYS_capget, &head, caps) != 0) return false;
    caps[CAP_TO_INDEX(CAP_IPC_LOCK)].effective &= ~CAP_TO_MASK(CAP_IPC_LOCK);
    return syscall(SYS_capset, &head, caps) == 0;
#else
    return true;
#endif
}

/* AddressSanitizer puts an mlock in place of the system's that does nothing and answers that it worked:
 * no limit makes it fail there. */
#if defined(__SANITIZE_ADDRESS__)
#  define MLOCK_CAN_FAIL 0
#elif defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define MLOCK_CAN_FAIL 0
#  endif
#endif
#ifndef MLOCK_CAN_FAIL
#  define MLOCK_CAN_FAIL 1
#endif

static void secret_without_locked_memory(void) {
    CHECK(drop_ipc_lock() && set_memlock(0));
    check_secret_refused(901);
    /* The same field, asked for again with the limit back, and one that was hidden while refused. */
    CHECK(set_memlock(RLIM_INFINITY));
    check_secret_taken(901);
    CHECK(set_memlock(0));
    check_secret_refused(902);
    ravine_linux_secret_hide(902);
    CHECK(ravine_linux_secret_refusal(902) == NULL);
}

#if defined(__linux__)
/* From now on the system call `nr` of this process fails with `err`, when its third argument is `third`
 * or `third` is negative. */
static bool fail_syscall(long nr, int third, int err) {
    struct sock_filter any[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)nr, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ((uint32_t)err & SECCOMP_RET_DATA)),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_filter one[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)nr, 0, 3),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[2])),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)third, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ((uint32_t)err & SECCOMP_RET_DATA)),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog program = third < 0
        ? (struct sock_fprog){ sizeof any / sizeof any[0], any }
        : (struct sock_fprog){ sizeof one / sizeof one[0], one };
    return prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0
        && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) == 0;
}

static void secret_kept_in_core_dumps(void) {
    CHECK(fail_syscall(SYS_madvise, 16 /* MADV_DONTDUMP */, EINVAL));
    check_secret_refused(903);
}

static void secret_kept_in_forks(void) {
    CHECK(fail_syscall(SYS_madvise, 18 /* MADV_WIPEONFORK */, EINVAL));
    check_secret_refused(904);
}

static void secret_without_a_page(void) {
    CHECK(fail_syscall(SYS_mmap, -1, ENOMEM));
    check_secret_refused(905);
}
#endif

/* Runs `body` in a child process, so that the limits it sets end with it, and answers whether every check
 * in it held. */
static bool holds_in_child(void (*body)(void)) {
    fflush(NULL);
    pid_t pid = fork();
    if (pid == 0) {
        int was_failed = g_failed, was_checks = g_checks;
        body();
        _exit(g_failed == was_failed && g_checks > was_checks ? 0 : 1);
    }
    int status = -1;
    while (pid > 0 && waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return pid > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void test_secret_memory_not_locked(void) {
    check_secret_taken(900);
    if (MLOCK_CAN_FAIL) CHECK(holds_in_child(secret_without_locked_memory));
#if defined(__linux__)
    CHECK(holds_in_child(secret_kept_in_core_dumps));
    CHECK(holds_in_child(secret_kept_in_forks));
    CHECK(holds_in_child(secret_without_a_page));
#endif
}

/* --------------------------------------------------------------------------
 * Test 4: Read-only UTF-8 text pane & clipboard hook
 * -------------------------------------------------------------------------- */

typedef struct {
    uint64_t host;
    char     text[256];
    size_t   len;
    int      calls;
} ClipCapture;

static void clip_hook(uint64_t host, const uint8_t *utf8, size_t len, void *ctx) {
    ClipCapture *cap = (ClipCapture *)ctx;
    cap->host = host;
    cap->calls++;
    size_t n = len < sizeof cap->text - 1 ? len : sizeof cap->text - 1;
    if (n > 0) memcpy(cap->text, utf8, n);
    cap->text[n] = '\0';
    cap->len = n;
}

static void test_text_pane(void) {
    const uint64_t host = 202;
    drain_events();
    ClipCapture cap;
    memset(&cap, 0, sizeof cap);
    ravine_linux_text_pane_set_clipboard_hook(clip_hook, &cap);

    const char *sample = "Line 0: Hello \xC3\xA9 world\nLine 1: hello AGAIN\n";
    ravine_host_text_pane_show(host, 440, 100, 340, 400, (const uint8_t *)sample, strlen(sample), true, true);
    CHECK(ravine_linux_text_pane_is_visible(host) && ravine_linux_text_pane_is_mono(host));

    /* Mid-UTF-8 byte index clamps to codepoint start. */
    CHECK(ravine_linux_text_pane_set_selection(host, 8, 16)); /* 15 is inside 'é' (14..15) */
    size_t s = 0, e = 0;
    CHECK(ravine_linux_text_pane_get_selection(host, &s, &e) && s == 8 && e == 16);

    /* Unchanged text preserves selection even when resized / mono toggled. */
    ravine_linux_text_pane_show(host, 440, 120, 340, 380, (const uint8_t *)sample, strlen(sample), false, true);
    CHECK(!ravine_linux_text_pane_is_mono(host));
    CHECK(ravine_linux_text_pane_get_selection(host, &s, &e) && s == 8 && e == 16);

    CHECK(ravine_linux_text_pane_copy_to_clipboard(host));
    CHECK(cap.calls == 1 && cap.host == host && cap.len == 8 && strcmp(cap.text, "Hello \xC3\xA9") == 0);

    /* Incremental case-insensitive Find Next / Find Previous. */
    CHECK(ravine_linux_text_pane_find_next(host, (const uint8_t *)"HELLO", 5, false, &s, &e));
    CHECK(s == 31 && e == 36);
    CHECK(ravine_linux_text_pane_find_next(host, (const uint8_t *)"HELLO", 5, true, &s, &e));
    CHECK(s == 8 && e == 13);

    /* Truncated UTF-8 log bytes replaced cleanly with U+FFFD. */
    ravine_linux_text_pane_show(host, 440, 100, 340, 400, (const uint8_t *)"cut \xE2\x82", 6, false, false);
    uint8_t out[64];
    size_t len = ravine_linux_text_pane_text(host, out, sizeof out);
    CHECK(len == 10 && is_valid_utf8_bytes(out, len) && memcmp(out, "cut \xEF\xBF\xBD\xEF\xBF\xBD", 10) == 0);

    /* Escape / Tab / Shift-Tab emit PANE_KEY; Return ignored. */
    CHECK(!ravine_linux_text_pane_key(host, RAVINE_HOST_KEY_RETURN));
    CHECK(ravine_linux_text_pane_key(host, RAVINE_HOST_KEY_ESCAPE));
    CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 27));
    CHECK(ravine_linux_text_pane_key(host, RAVINE_HOST_KEY_BACKTAB));
    CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 25));

    ravine_host_text_pane_hide(host);
    CHECK(!ravine_linux_text_pane_is_visible(host));
    ravine_linux_text_pane_set_clipboard_hook(NULL, NULL);
}

/* --------------------------------------------------------------------------
 * Test 5: SIGUSR1 0600 O_NOFOLLOW fstat-verified 1s rate-limited JSONL dump
 * -------------------------------------------------------------------------- */

static size_t count_lines(const char *path) {
    size_t len = 0;
    char *s = read_entire_file(path, &len);
    if (!s) return 0;
    size_t lines = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] == '\n') lines++;
    }
    free(s);
    return lines;
}

static void trigger_sigusr1(void) {
    CHECK(kill(getpid(), SIGUSR1) == 0);
    /* Give signal delivery a tiny slice, then service on main thread via poll_event. */
    rv_linux_sleep_ms(10);
    (void)ravine_linux_service_sigusr1();
}

static void test_sigusr1_dump(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "sigusr1"));

    char trace_file[PATH_MAX], errors_file[PATH_MAX];
    snprintf(trace_file, sizeof trace_file, "%s/trace.jsonl", dir);
    snprintf(errors_file, sizeof errors_file, "%s/errors.txt", dir);

    /* Off / disabled / invalid modes never create RAVINE_TRACE_FILE or write to stderr. */
    static const char *const OFF_MODES[] = { "", "0", "off", "false", "no", "disabled", "bogus" };
    for (size_t i = 0; i < sizeof OFF_MODES / sizeof *OFF_MODES; i++) {
        char untouched[PATH_MAX];
        snprintf(untouched, sizeof untouched, "%s/off-%zu.jsonl", dir, i);
        if (OFF_MODES[i][0]) setenv("RAVINE_TRACE", OFF_MODES[i], 1);
        else unsetenv("RAVINE_TRACE");
        setenv("RAVINE_TRACE_FILE", untouched, 1);
        rv_trace_reset_for_test();

        int kept = dup(STDERR_FILENO);
        int efd = open(errors_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        dup2(efd, STDERR_FILENO);
        close(efd);
        trigger_sigusr1();
        dup2(kept, STDERR_FILENO);
        close(kept);

        struct stat st;
        CHECK(access(untouched, F_OK) != 0);
        CHECK(stat(errors_file, &st) == 0 && st.st_size == 0);
    }

    /* Enabled dump writes 0600 JSONL with no secret bytes! */
    setenv("RAVINE_TRACE", "full", 1);
    setenv("RAVINE_TRACE_FILE", trace_file, 1);
    rv_trace_reset_for_test();
    ravine_linux_configure_main_window(1);
    ravine_linux_set_window_geometry(1, true, 10, 20, 800, 600);
    ravine_linux_set_appearance(RAVINE_LINUX_LOOK_DARK);
    drain_events();
    for (uint32_t i = 0; i < 3; i++) ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, i);

    uint8_t secret_masked[20];
    fill_random_masked(secret_masked, sizeof secret_masked, 0xABCDEF01u);
    ravine_linux_secret_show(1, 0, 0, 200, 28, true);
    insert_masked(1, secret_masked, sizeof secret_masked);

    trigger_sigusr1();
    CHECK(count_lines(trace_file) == 1);

    struct stat st;
    CHECK(stat(trace_file, &st) == 0 && (st.st_mode & 0777) == 0600);
    size_t content_len = 0;
    char *content = read_entire_file(trace_file, &content_len);
    CHECK(content != NULL);
    if (content) {
        CHECK(strstr(content, "\"event\":\"ravine_linux.sigusr1\"") != NULL);
        CHECK(strstr(content, "\"events\":3") != NULL);
        CHECK(strstr(content, "\"look\":\"dark\"") != NULL);
        CHECK(strstr(content, "\"dark\":true") != NULL);
        CHECK(strstr(content, "\"main\":{\"frame\":[10.0,20.0,800.0,600.0],\"visible\":true}") != NULL);
        /* Verify zero secret bytes appear in dump. */
        uint8_t clear[20];
        for (size_t i = 0; i < sizeof clear; i++) clear[i] = (uint8_t)~secret_masked[i];
        bool leaked = false;
        for (size_t i = 0; i + sizeof clear <= content_len; i++) {
            if (memcmp(content + i, clear, sizeof clear) == 0) leaked = true;
        }
        rv_linux_secure_zero(clear, sizeof clear);
        CHECK(!leaked);
        free(content);
    }
    ravine_linux_secret_hide(1);
    drain_events();

    /* Immediate back-to-back SIGUSR1 within 1s cooldown is rate-limited. */
    trigger_sigusr1();
    CHECK(count_lines(trace_file) == 1);

    /* After 1.05s cooldown, next dump succeeds. */
    rv_linux_sleep_ms(1050);
    trigger_sigusr1();
    CHECK(count_lines(trace_file) == 2);

    /* Unsafe targets refused without writing target OR falling back to stderr! */
    char sym_path[PATH_MAX], hard_target[PATH_MAX], hard_link[PATH_MAX];
    char mode644[PATH_MAX], mode666[PATH_MAX], fifo_path[PATH_MAX], missing_dir[PATH_MAX];
    snprintf(sym_path, sizeof sym_path, "%s/sym.jsonl", dir);
    snprintf(hard_target, sizeof hard_target, "%s/hard_target", dir);
    snprintf(hard_link, sizeof hard_link, "%s/hard_link", dir);
    snprintf(mode644, sizeof mode644, "%s/mode644", dir);
    snprintf(mode666, sizeof mode666, "%s/mode666", dir);
    snprintf(fifo_path, sizeof fifo_path, "%s/fifo", dir);
    snprintf(missing_dir, sizeof missing_dir, "%s/nope/trace.jsonl", dir);

    CHECK(symlink(trace_file, sym_path) == 0);
    CHECK(write_file_mode(hard_target, "", 0600) && link(hard_target, hard_link) == 0);
    CHECK(write_file_mode(mode644, "", 0644));
    CHECK(write_file_mode(mode666, "", 0666));
    CHECK(mkfifo(fifo_path, 0600) == 0);
    int fifo_r = open(fifo_path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    CHECK(fifo_r >= 0);

    const char *bad_paths[] = { sym_path, hard_link, mode644, mode666, fifo_path, missing_dir };
    for (size_t i = 0; i < sizeof bad_paths / sizeof *bad_paths; i++) {
        rv_linux_sleep_ms(1050);
        setenv("RAVINE_TRACE", "full", 1);
        setenv("RAVINE_TRACE_FILE", bad_paths[i], 1);
        rv_trace_reset_for_test();
        int kept = dup(STDERR_FILENO);
        int efd = open(errors_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        dup2(efd, STDERR_FILENO);
        close(efd);
        trigger_sigusr1();
        dup2(kept, STDERR_FILENO);
        close(kept);
        CHECK(stat(errors_file, &st) == 0 && st.st_size == 0);
    }
    CHECK(count_lines(trace_file) == 2); /* symlink did not append! */
    CHECK(stat(hard_target, &st) == 0 && st.st_size == 0);
    CHECK(stat(mode644, &st) == 0 && st.st_size == 0);
    CHECK(stat(mode666, &st) == 0 && st.st_size == 0);
    char fbuf[32];
    CHECK(read(fifo_r, fbuf, sizeof fbuf) <= 0);
    close(fifo_r);

    /* Valid category list + unset RAVINE_TRACE_FILE writes to stderr. */
    rv_linux_sleep_ms(1050);
    unsetenv("RAVINE_TRACE_FILE");
    setenv("RAVINE_TRACE", "input, focus", 1);
    rv_trace_reset_for_test();
    int kept = dup(STDERR_FILENO);
    int efd = open(errors_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    dup2(efd, STDERR_FILENO);
    close(efd);
    trigger_sigusr1();
    dup2(kept, STDERR_FILENO);
    close(kept);
    CHECK(count_lines(errors_file) == 1);

    /* Broken stderr pipe with SIGPIPE == SIG_DFL must not terminate the process! */
    rv_linux_sleep_ms(1050);
    setenv("RAVINE_TRACE", "debug", 1);
    rv_trace_reset_for_test();
    int p[2] = { -1, -1 };
    CHECK(rv_linux_pipe_cloexec(p) == 0);
    close(p[0]);
    kept = dup(STDERR_FILENO);
    dup2(p[1], STDERR_FILENO);
    close(p[1]);
    void (*prev_sigpipe)(int) = signal(SIGPIPE, SIG_DFL);
    trigger_sigusr1();
    signal(SIGPIPE, prev_sigpipe);
    dup2(kept, STDERR_FILENO);
    close(kept);

    unsetenv("RAVINE_TRACE");
    unsetenv("RAVINE_TRACE_FILE");
    rv_trace_reset_for_test();
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * The flight recorder
 * -------------------------------------------------------------------------- */

/* Past the value of strict JSON that `p` begins with, or NULL when there is none. */
static const char *json_end(const char *p) {
    if (*p == '"') {
        for (p++; *p && *p != '"'; p++) {
            if ((unsigned char)*p < 0x20) return NULL;
            if (*p != '\\') continue;
            p++;
            if (*p == 'u') {
                for (int i = 0; i < 4; i++) {
                    if (!isxdigit((unsigned char)*++p)) return NULL;
                }
            } else if (!*p || !strchr("\"\\/bfnrt", *p)) {
                return NULL;
            }
        }
        return *p ? p + 1 : NULL;
    }
    if (*p == '{' || *p == '[') {
        char close = *p == '{' ? '}' : ']';
        p += 1 + strspn(p + 1, " \t\r\n");
        if (*p == close) return p + 1;
        for (;;) {
            if (close == '}') {
                p = *p == '"' ? json_end(p) : NULL;
                if (!p) return NULL;
                p += strspn(p, " \t\r\n");
                if (*p++ != ':') return NULL;
                p += strspn(p, " \t\r\n");
            }
            p = json_end(p);
            if (!p) return NULL;
            p += strspn(p, " \t\r\n");
            if (*p == close) return p + 1;
            if (*p++ != ',') return NULL;
            p += strspn(p, " \t\r\n");
        }
    }
    static const char *const words[] = { "true", "false", "null" };
    for (size_t i = 0; i < 3; i++) {
        if (strncmp(p, words[i], strlen(words[i])) == 0) return p + strlen(words[i]);
    }
    if (*p == '-') p++;
    if (!isdigit((unsigned char)*p)) return NULL;
    p += *p == '0' ? 1 : strspn(p, "0123456789");
    if (*p == '.') {
        if (!isdigit((unsigned char)*++p)) return NULL;
        p += strspn(p, "0123456789");
    }
    if (*p == 'e' || *p == 'E') {
        p++;
        if (*p == '+' || *p == '-') p++;
        if (!isdigit((unsigned char)*p)) return NULL;
        p += strspn(p, "0123456789");
    }
    return p;
}

/* Whether `line` is one object of JSON and nothing after it. */
static bool is_object(const char *line) {
    const char *end = line && *line == '{' ? json_end(line) : NULL;
    return end && !*end;
}

/* The text of what is at `path` in a line, for free(): "trace.seq" is a member of a member, "ring.0" the first of a
 * list, "ring.#" how many it has. NULL when there is none. */
static char *json_at(const char *json, const char *path) {
    const char *at = json;
    while (at && *path) {
        size_t size = strcspn(path, ".");
        bool list = *at == '[';
        if (*at != '{' && !list) return NULL;
        const char *p = at + 1 + strspn(at + 1, " \t\r\n"), *found = NULL;
        size_t count = 0, wanted = (size_t)strtoul(path, NULL, 10);
        while (*p != '}' && *p != ']') {
            bool named = false;
            if (!list) {
                const char *key = p + 1;
                p = json_end(p);
                if (!p) return NULL;
                named = (size_t)(p - 1 - key) == size && strncmp(key, path, size) == 0;
                p += strspn(p, " \t\r\n");
                p += 1 + strspn(p + 1, " \t\r\n");
            }
            if (named || (list && path[0] != '#' && count == wanted)) found = p;
            count++;
            p = json_end(p);
            if (!p) return NULL;
            p += strspn(p, " \t\r\n,");
        }
        if (list && path[0] == '#') {
            char number[24];
            snprintf(number, sizeof number, "%zu", count);
            return strdup(number);
        }
        at = found;
        path += size + (path[size] == '.');
    }
    const char *end = at ? json_end(at) : NULL;
    return end ? strndup(at, (size_t)(end - at)) : NULL;
}

static bool says(const char *json, const char *path, const char *want) {
    char *got = json ? json_at(json, path) : NULL;
    bool same = got ? strcmp(got, want) == 0 : false;
    if (!same) fprintf(stderr, "  %s is %.200s\n", path, got ? got : "(none)");
    free(got);
    return same;
}

static bool says_nothing_of(const char *json, const char *path) {
    char *got = json_at(json, path);
    free(got);
    return got == NULL;
}

/* The line numbered `which` of a file, the last when that is negative, for free(). NULL when it has none. */
static char *line_of(const char *file, int which) {
    char *text = read_entire_file(file, NULL);
    if (!text) return NULL;
    int count = (int)count_lines(file);
    if (which < 0) which = count - 1;
    char *line = text;
    for (int i = 0; i < which && line; i++) line = strchr(line, '\n') ? strchr(line, '\n') + 1 : NULL;
    char *end = line && which >= 0 ? strchr(line, '\n') : NULL;
    char *copy = end ? strndup(line, (size_t)(end - line)) : NULL;
    free(text);
    return copy;
}

/* The numbers of the events in a file, each a line of its own. Answers how many there are. */
static size_t seqs_in(const char *file, uint64_t *seqs, size_t cap) {
    char *text = read_entire_file(file, NULL);
    if (!text) return 0;
    size_t count = 0;
    for (char *line = text, *end; (end = strchr(line, '\n')) != NULL; line = end + 1) {
        *end = 0;
        CHECK(is_object(line));
        char *seq = is_object(line) ? json_at(line, "seq") : NULL;
        if (count < cap) seqs[count] = seq ? strtoull(seq, NULL, 10) : 0;
        free(seq);
        count++;
    }
    free(text);
    return count;
}

/* Whether a file holds the events `first` to `last` and no other, in their order. */
static bool runs(const char *file, uint64_t first, uint64_t last) {
    static uint64_t seqs[1024];
    size_t count = seqs_in(file, seqs, 1024);
    bool all = count == last - first + 1 && count <= 1024;
    for (size_t i = 0; all && i < count; i++) all = seqs[i] == first + i;
    if (!all) fprintf(stderr, "  %zu events, from %llu\n", count, count ? (unsigned long long)seqs[0] : 0ull);
    return all;
}

static void set_or_unset(const char *name, const char *value) {
    if (value) setenv(name, value, 1);
    else unsetenv(name);
}

/* Has the recorder read its variables again, unset where NULL. */
static void trace_with(const char *mode, const char *file) {
    set_or_unset("RAVINE_TRACE", mode);
    set_or_unset("RAVINE_TRACE_FILE", file);
    rv_trace_reset_for_test();
}

static void trace_off(void) {
    unsetenv("RAVINE_TRACE_RING");
    unsetenv("RAVINE_TRACE_MAX_EVENTS");
    unsetenv("RAVINE_TRACE_MAX_BYTES");
    trace_with(NULL, NULL);
}

static void say(uint32_t kind, const char *json) {
    ravine_linux_trace_event(kind, (const uint8_t *)json, strlen(json));
}

static void hold(const char *json, uint32_t natives) {
    ravine_linux_trace_state((const uint8_t *)json, strlen(json), natives);
}

/* A dump of now, for free(). */
static char *dumped_to(const char *file) {
    size_t before = count_lines(file);
    CHECK(rv_trace_dump_req("r-1", "test") && count_lines(file) == before + 1);
    char *line = line_of(file, -1);
    CHECK(is_object(line));
    return line;
}

static bool dump_says(const char *file, const char *path, const char *want) {
    char *line = dumped_to(file);
    bool same = says(line, path, want);
    free(line);
    return same;
}

/* From here on standard error goes to `file`, until heard() has it back. */
static int listen_to(const char *file) {
    fflush(stderr);
    int kept = dup(STDERR_FILENO), here = open(file, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0600);
    dup2(here, STDERR_FILENO);
    close(here);
    return kept;
}

static void heard(int kept) {
    dup2(kept, STDERR_FILENO);
    close(kept);
}

/* `text` with `len` times `fill` between its two halves. */
static char *stuffed(const char *before, char fill, size_t len, const char *after) {
    size_t head = strlen(before), tail = strlen(after);
    char *all = malloc(head + len + tail + 1);
    memcpy(all, before, head);
    memset(all + head, fill, len);
    memcpy(all + head + len, after, tail + 1);
    return all;
}

static void test_trace_mask(void) {
    CHECK(RAVINE_LINUX_TRACE_INPUT == 1 && RAVINE_LINUX_TRACE_FOCUS == 2 && RAVINE_LINUX_TRACE_PANEL == 4 && RAVINE_LINUX_TRACE_STORE == 8);
    CHECK(RAVINE_LINUX_TRACE_HOT == 16 && RAVINE_LINUX_TRACE_INVARIANTS == 32 && RAVINE_LINUX_TRACE_DUMP == 64);
    char *longer = stuffed("", 'i', 400, "");
    const struct { const char *mode; uint32_t kinds; } modes[] = {
        { NULL, 0 }, { "", 0 }, { " ", 0 }, { "0", 0 }, { "off", 0 }, { "false", 0 }, { "no", 0 }, { "disabled", 0 }, { ",", 0 }, { "verbose", 0 },
        { "inputs", 0 }, { "input,verbose", 0 }, { "full,input", 0 }, { "off,input", 0 }, { "input focus", 0 }, { longer, 0 },
        { "debug", 63 }, { "1", 63 }, { "on", 63 }, { "true", 63 }, { "yes", 63 }, { "full", 63 }, { "all", 63 }, { " DEBUG\n", 63 },
        { "input", 1 }, { "hittest", 1 }, { "focus", 2 }, { "panel", 4 }, { "store", 8 }, { "hot", 16 }, { "invariants", 32 },
        { "input,focus", 3 }, { " Store , hot ,", 24 }, { "input,all", 63 }, { "hittest,input", 1 },
    };
    for (size_t i = 0; i < sizeof modes / sizeof *modes; i++) {
        trace_with(modes[i].mode, NULL);
        uint32_t got = ravine_linux_trace_mask();
        if (got != modes[i].kinds) fprintf(stderr, "  RAVINE_TRACE=%s is %u\n", modes[i].mode ? modes[i].mode : "(unset)", got);
        CHECK(got == modes[i].kinds && ravine_host_trace_mask() == got);
    }
    free(longer);
    /* It is read once: the app has one answer from its start to its end. */
    trace_with(NULL, NULL);
    CHECK(ravine_linux_trace_mask() == 0);
    setenv("RAVINE_TRACE", "full", 1);
    CHECK(ravine_linux_trace_mask() == 0);

    char dir[PATH_MAX], file[PATH_MAX], stream[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-mask"));
    snprintf(file, sizeof file, "%s/t.jsonl", dir);
    snprintf(stream, sizeof stream, "%s/t.events.jsonl", dir);
    trace_with("off", file);
    say(63 | RAVINE_LINUX_TRACE_DUMP, "{\"event\":\"x\"}");
    hold("{}", 3);
    CHECK(!rv_trace_dump_req("a", "b") && access(file, F_OK) != 0 && access(stream, F_OK) != 0);

    /* How many events a dump has, and what is no number. */
    static const struct { const char *ring, *kept; } rings[] = {
        { "3", "3" }, { "0", "1" }, { "none", "1" }, { " 7 ", "7" }, { "9999999", "70" }, { "-5", "64" }, { "1e3", "64" }, { "3,4", "64" }, { "", "64" },
    };
    for (size_t i = 0; i < sizeof rings / sizeof *rings; i++) {
        setenv("RAVINE_TRACE_RING", rings[i].ring, 1);
        trace_with("full", file);
        for (int k = 0; k < 70; k++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
        char *dump = dumped_to(file), last[32];
        snprintf(last, sizeof last, "ring.%d.seq", atoi(rings[i].kept) - 1);
        CHECK(says(dump, "ring.#", rings[i].kept) && says(dump, last, "70"));
        free(dump);
    }

    /* A dump is never longer than 128 KiB: it has the newest events that fit. */
    setenv("RAVINE_TRACE_RING", "99999", 1);
    trace_with("full", file);
    char *event = stuffed("{\"event\":\"", 'e', 950, "\"}");
    for (int i = 0; i < 4200; i++) say(RAVINE_LINUX_TRACE_HOT, event);
    char *state = stuffed("{\"s\":\"", 's', 16384 - 8, "\"}");
    hold(state, 0);
    char *dump = dumped_to(file);
    size_t size = dump ? strlen(dump) + 1 : 0;
    char *count = dump ? json_at(dump, "ring.#") : NULL, last[32];
    CHECK(size <= 128 << 10 && size > (128 << 10) - 1200 && count && atoi(count) > 100);
    snprintf(last, sizeof last, "ring.%d.seq", count ? atoi(count) - 1 : 0);
    CHECK(says(dump, last, "4200"));
    char *app = dump ? json_at(dump, "app.s") : NULL;
    CHECK(app && strlen(app) == 16384 - 8 + 2 && !says_nothing_of(dump, "native.first_responder"));
    free(app);
    free(count);
    free(dump);
    free(state);
    free(event);
    trace_off();
    rm_rf(dir);
}

static void *say_many(void *arg) {
    char json[64];
    snprintf(json, sizeof json, "{\"event\":\"x\",\"thread\":%d}", *(int *)arg);
    for (int i = 0; i < 125; i++) say(RAVINE_LINUX_TRACE_HOT, json);
    return NULL;
}

static void test_trace_stream(void) {
    char dir[PATH_MAX], file[PATH_MAX], stream[PATH_MAX], old[PATH_MAX], errors[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    snprintf(stream, sizeof stream, "%s/trace.events.jsonl", dir);
    snprintf(old, sizeof old, "%s/trace.events.jsonl.1", dir);
    snprintf(errors, sizeof errors, "%s/errors", dir);
    trace_with("input,store,invariants", file);
    time_t began = time(NULL);
    ravine_host_trace_event(RAVINE_HOST_TRACE_INPUT, (const uint8_t *)"{\"event\":\"input.click\",\"ok\":true,\"x\":1.5e2}", 43);
    say(RAVINE_LINUX_TRACE_FOCUS, "{\"event\":\"focus.lost\"}");
    /* What the event calls its own number, time and kind is not believed, and a line stays one line. */
    say(RAVINE_LINUX_TRACE_STORE, " { \"seq\" : 99 ,\n \"event\":\"store.set\",\r\n\t\"cat\":\"input\", \"ts_ms\":0, \"list\":[ {\"seq\":1}, null ] } ");
    say(RAVINE_LINUX_TRACE_STORE, "{}");
    CHECK(runs(stream, 1, 3) && access(file, F_OK) != 0);
    char *first = line_of(stream, 0), *second = line_of(stream, 1), *third = line_of(stream, 2);
    CHECK(says(first, "cat", "\"input\"") && says(first, "event", "\"input.click\"") && says(first, "ok", "true") && says(first, "x", "1.5e2"));
    CHECK(first && strncmp(first, "{\"seq\":1,\"ts_ms\":", 17) == 0);
    long long at = first && strlen(first) > 17 ? strtoll(first + 17, NULL, 10) : 0;
    CHECK(at >= (long long)began * 1000 && at < ((long long)time(NULL) + 1) * 1000);
    CHECK(says(second, "seq", "2") && says(second, "cat", "\"store\"") && says(second, "event", "\"store.set\"") && says(second, "list.0.seq", "1") && says(second, "list.1", "null"));
    CHECK(second && strstr(second, "\"seq\":99") == NULL && strstr(second, "\"cat\":\"input\"") == NULL && strstr(second, "\"ts_ms\":0") == NULL);
    CHECK(third && strstr(third, "\"cat\":\"store\"}") != NULL);
    free(first);
    free(second);
    free(third);
    struct stat is, was;
    CHECK(stat(stream, &is) == 0 && (is.st_mode & 0777) == 0600);

    /* Nor is it when it spells one of the three with escapes. A name that only looks like one of them stays. */
    (void)unlink(stream);
    trace_with("store,invariants", file);
    static const char *const taken[] = { "\"s\\u0065q\":999999", "\"c\\u0061t\":\"x\"", "\"ts_\\u006ds\":1", "\"ts_\\u006Ds\":1", "\"\\u0073\\u0065\\u0071\":999999",
        "\"\\u0063\\u0061\\u0074\":\"x\"", "\"\\u0074\\u0073\\u005f\\u006d\\u0073\":1", "\"ts\\u005F\\u006ds\" : 1", "\"seq\":999999" };
    size_t takens = sizeof taken / sizeof *taken;
    for (size_t i = 0; i < takens; i++) {
        char json[256];
        snprintf(json, sizeof json, "{%s,\"event\":\"e\",%s}", taken[i], taken[i]);
        say(RAVINE_LINUX_TRACE_STORE, json);
        char *line = line_of(stream, -1);
        CHECK(line && strstr(line, ",\"cat\":\"store\",\"event\":\"e\"}") != NULL && strstr(line, "\\u") == NULL && strstr(line, ":999999") == NULL);
        free(line);
    }
    CHECK(runs(stream, 1, takens));
    static const char near[] = "\"se\\u0171\":1,\"seq\\u0000\":2,\"\\u0053eq\":3,\"c\\\\u0061t\":4,\"ca\\t\":5,\"se\":6,\"seqs\":7,\"in\":{\"s\\u0065q\":8}}";
    char near_all[sizeof near + 1];
    snprintf(near_all, sizeof near_all, "{%s", near);
    say(RAVINE_LINUX_TRACE_STORE, near_all);
    char *kept_all = line_of(stream, -1);
    CHECK(kept_all && strstr(kept_all, near) != NULL);
    free(kept_all);
    /* What says that an invariant broke is read the same way. */
    say(RAVINE_LINUX_TRACE_INVARIANTS, "{\"\\u006fk\":false}");
    CHECK(dump_says(file, "trace.failed", "1"));
    (void)unlink(file);
    (void)unlink(stream);
    trace_with("input,store,invariants", file);
    for (int i = 0; i < 3; i++) say(RAVINE_LINUX_TRACE_STORE, "{}");

    /* What is no object of JSON, or a longer one than is taken, is counted and leaves the next line whole. */
    char *most = stuffed("{\"event\":\"", 'y', 4096 - 12, "\"}"), *more = stuffed("{\"event\":\"", 'y', 4096 - 11, "\"}");
    char *deep = stuffed("{\"a\":", '[', 40, "]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}");
    CHECK(strlen(most) == 4096 && is_object(deep));
    const char *bad[] = { "", " ", "[]", "\"x\"", "1", "{", "}", "{\"a\"}", "{\"a\":}", "{\"a\":1,}", "{a:1}", "{\"a\":01}", "{\"a\":1.}", "{\"a\":.5}",
        "{\"a\":+1}", "{\"a\":1e}", "{\"a\":tru}", "{\"a\":\"\n\"}", "{\"a\":\"\\x\"}", "{\"a\":\"\\u12g4\"}", "{\"a\":\"\xC0\xAF\"}", "{\"a\":\"\xED\xA0\x80\"}",
        "{\"a\":\"\xF4\x90\x80\x80\"}", "{\"a\":\"\xE2\x82\"}", "{} {}", "{}\n{\"seq\":1}", "{\"a\":[1 2]}", "{\"a\":\"b", "{\"a\":'b'}", "\xEF\xBB\xBF{}", more, deep };
    const char *good[] = { "{\"a\":\"\\u00e9\\\\\\\"\\/\\b\\f\\n\\r\\t\",\"b\":[],\"c\":{ },\"d\":-0.5E-3,\"e\":0}", "{\"a\":\"\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80\"}", most };
    size_t bads = sizeof bad / sizeof *bad, goods = sizeof good / sizeof *good;
    for (size_t i = 0; i < bads; i++) say(RAVINE_LINUX_TRACE_STORE, bad[i]);
    ravine_linux_trace_event(RAVINE_LINUX_TRACE_STORE, NULL, 0);
    ravine_linux_trace_event(RAVINE_LINUX_TRACE_STORE, NULL, 9);
    ravine_linux_trace_event(RAVINE_LINUX_TRACE_STORE, (const uint8_t *)"{}\0", 3);
    CHECK(count_lines(stream) == 3);
    for (size_t i = 0; i < goods; i++) say(RAVINE_LINUX_TRACE_STORE, good[i]);
    CHECK(runs(stream, 1, 3 + goods));
    char *dump = dumped_to(file), number[24];
    snprintf(number, sizeof number, "%zu", bads + 3);
    CHECK(says(dump, "trace.dropped_events", number) && says(dump, "trace.seq", "6") && says(dump, "trace.failed", "0") && says(dump, "trace.refusals", "0"));
    free(dump);

    /* An invariant that broke, a store that refused. */
    static const char *const broke[] = { "{\"ok\":false}", "{\"failed\":true}", "{\"broken\" : true}", "{\"event\":\"invariant.broken\"}", "{\"event\":\"invariant.fail\"}" };
    for (size_t i = 0; i < 5; i++) {
        say(RAVINE_LINUX_TRACE_INVARIANTS, broke[i]);
        say(RAVINE_LINUX_TRACE_STORE, broke[i]);
    }
    say(RAVINE_LINUX_TRACE_INVARIANTS, "{\"ok\":true,\"failed\":false,\"event\":\"checked\"}");
    say(RAVINE_LINUX_TRACE_INVARIANTS, "{\"deep\":{\"ok\":false}}");
    say(RAVINE_LINUX_TRACE_STORE, "{\"refusal\":\"invalid\"}");
    say(RAVINE_LINUX_TRACE_STORE, "{\"event\":\"store.refusal\"}");
    say(RAVINE_LINUX_TRACE_INPUT, "{\"refusal\":\"invalid\"}");
    dump = dumped_to(file);
    CHECK(says(dump, "trace.failed", "5") && says(dump, "trace.refusals", "2") && says(dump, "trace.dumps", "2"));
    free(dump);

    /* A full file makes way for an empty one, and only the last full one stays beside it. */
    setenv("RAVINE_TRACE_MAX_EVENTS", "3", 1);
    (void)unlink(stream);
    trace_with("full", file);
    for (int i = 0; i < 10; i++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK(runs(stream, 10, 10) && runs(old, 7, 9) && stat(stream, &is) == 0 && (is.st_mode & 0777) == 0600);
    /* Taken away by someone, it is made again, and counted from there. */
    (void)unlink(stream);
    for (int i = 0; i < 3; i++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK(runs(stream, 11, 13) && runs(old, 7, 9));

    setenv("RAVINE_TRACE_MAX_EVENTS", "none", 1);
    setenv("RAVINE_TRACE_MAX_BYTES", "1000", 1);
    (void)unlink(stream);
    (void)unlink(old);
    trace_with("full", file);
    for (int i = 0; i < 50; i++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"0123456789\"}");
    CHECK(stat(stream, &is) == 0 && is.st_size > 0 && is.st_size <= 1000 && stat(old, &was) == 0 && was.st_size > 900 && was.st_size <= 1000);
    uint64_t kept_seqs[64] = { 0 };
    size_t in_old = seqs_in(old, kept_seqs, 64), in_new = seqs_in(stream, kept_seqs + in_old, 64 - in_old);
    CHECK(in_old > 0 && in_new > 0 && runs(old, 51 - in_new - in_old, 50 - in_new) && runs(stream, 51 - in_new, 50));
    /* A line longer than the most a file may have is written all the same, alone. */
    say(RAVINE_LINUX_TRACE_HOT, most);
    say(RAVINE_LINUX_TRACE_HOT, "{}");
    CHECK(runs(old, 51, 51) && runs(stream, 52, 52));
    /* With no other name to give it, the file is emptied: recording does not stop, and does not grow. */
    char inside[PATH_MAX + 8];
    snprintf(inside, sizeof inside, "%s/in", old);
    CHECK(unlink(old) == 0 && mkdir(old, 0700) == 0 && mkdir(inside, 0700) == 0);
    for (int i = 0; i < 50; i++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"0123456789\"}");
    char *line = line_of(stream, -1);
    CHECK(says(line, "seq", "102") && stat(stream, &is) == 0 && is.st_size <= 1000);
    free(line);
    rm_rf(old);
    unsetenv("RAVINE_TRACE_MAX_BYTES");

    /* No limit at all, and a file with another ending. */
    char plain[PATH_MAX], beside[PATH_MAX + 16];
    snprintf(plain, sizeof plain, "%s/plain.log", dir);
    snprintf(beside, sizeof beside, "%s.events.jsonl", plain);
    setenv("RAVINE_TRACE_MAX_EVENTS", "0", 1);
    trace_with("full", plain);
    for (int i = 0; i < 20; i++) say(RAVINE_LINUX_TRACE_HOT, "{}");
    CHECK(runs(beside, 1, 20));

    /* From many threads at once, each event is a whole line with a number of its own. */
    setenv("RAVINE_TRACE_MAX_EVENTS", "700", 1);
    (void)unlink(stream);
    trace_with("full", file);
    pthread_t threads[8];
    int names[8];
    for (int i = 0; i < 8; i++) {
        names[i] = i;
        CHECK(pthread_create(&threads[i], NULL, say_many, &names[i]) == 0);
    }
    for (int i = 0; i < 8; i++) pthread_join(threads[i], NULL);
    CHECK(runs(old, 1, 700) && runs(stream, 701, 1000));
    trace_off();

    /* A stream that is not this user's own file, closed to others and with one name, is left alone, and nothing is said
     * on standard error in its place. What was recorded is still in a dump. */
    char victim[PATH_MAX];
    snprintf(victim, sizeof victim, "%s/victim", dir);
    enum { SYMLINK, HARD_LINK, OPEN_TO_OTHERS, FIFO, FOLDER, WAYS };
    for (int how = 0; how < WAYS; how++) {
        rm_rf(stream);
        (void)unlink(victim);
        CHECK(write_file_mode(victim, "", 0600));
        if (how == SYMLINK) CHECK(symlink(victim, stream) == 0);
        if (how == HARD_LINK) CHECK(link(victim, stream) == 0);
        if (how == OPEN_TO_OTHERS) CHECK(write_file_mode(stream, "", 0640));
        if (how == FIFO) CHECK(mkfifo(stream, 0600) == 0);
        if (how == FOLDER) CHECK(mkdir(stream, 0700) == 0);
        int reading = how == FIFO ? open(stream, O_RDONLY | O_NONBLOCK | O_CLOEXEC) : -1;
        trace_with("full", file);
        int kept = listen_to(errors);
        say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
        heard(kept);
        CHECK(stat(errors, &is) == 0 && is.st_size == 0 && stat(victim, &is) == 0 && is.st_size == 0);
        char byte;
        CHECK(reading < 0 || read(reading, &byte, 1) <= 0);
        if (reading >= 0) close(reading);
        if (how == OPEN_TO_OTHERS) CHECK(stat(stream, &is) == 0 && is.st_size == 0);
        CHECK(dump_says(file, "ring.#", "1"));
    }
    /* The other way round: a refused dump says so, and the stream goes on. */
    rm_rf(stream);
    CHECK(chmod(file, 0644) == 0 && stat(file, &was) == 0);
    trace_with("full", file);
    say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK(!rv_trace_dump_req("a", "b") && stat(file, &is) == 0 && is.st_size == was.st_size && runs(stream, 1, 1));

    /* With no file, events go to standard error up to the same limit, and dumps after it. */
    setenv("RAVINE_TRACE_MAX_EVENTS", "2", 1);
    trace_with("hot", NULL);
    int kept = listen_to(errors);
    for (int i = 0; i < 5; i++) say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"x\"}");
    bool dumped = rv_trace_dump_req("a", "b");
    heard(kept);
    CHECK(dumped && count_lines(errors) == 3);
    first = line_of(errors, 0);
    second = line_of(errors, 1);
    third = line_of(errors, 2);
    CHECK(says(first, "seq", "1") && says(second, "seq", "2") && says(third, "req", "\"a\"") && says(third, "ring.#", "5"));
    free(first);
    free(second);
    free(third);

    /* A pipe that is full takes a part of a line, or none: nobody waits, and the next line begins on its own. */
    int full[2] = { -1, -1 };
    CHECK(rv_linux_pipe_cloexec(full) == 0 && fcntl(full[1], F_SETFL, O_NONBLOCK) == 0 && fcntl(full[0], F_SETFL, O_NONBLOCK) == 0);
    static char filler[4096];
    memset(filler, '\n', sizeof filler);
    while (write(full[1], filler, sizeof filler) > 0 || write(full[1], filler, 1) > 0) {}
    CHECK(fcntl(full[1], F_SETFL, 0) == 0);
    setenv("RAVINE_TRACE_MAX_EVENTS", "none", 1);
    trace_with("hot", NULL);
    fflush(stderr);
    kept = dup(STDERR_FILENO);
    dup2(full[1], STDERR_FILENO);
    uint64_t asked = rv_linux_mono_ns();
    for (int i = 0; i < 40; i++) {
        if (i == 5) (void)!read(full[0], filler, sizeof filler);
        say(RAVINE_LINUX_TRACE_HOT, most);
    }
    bool quick = rv_linux_mono_ns() - asked < 2000000000ull, blocking = (fcntl(STDERR_FILENO, F_GETFL) & O_NONBLOCK) == 0;
    while (read(full[0], filler, sizeof filler) > 0) {}
    say(RAVINE_LINUX_TRACE_HOT, "{\"event\":\"last\"}");
    ssize_t got = read(full[0], filler, sizeof filler - 1);
    heard(kept);
    close(full[0]);
    close(full[1]);
    CHECK(quick && blocking && got > 0);
    filler[got > 0 ? got : 0] = 0;
    char *last = filler + (filler[0] == '\n');
    last[strcspn(last, "\n")] = 0;
    CHECK(is_object(last) && says(last, "event", "\"last\""));
    free(most);
    free(more);
    free(deep);
    trace_off();
    rm_rf(dir);
}

typedef struct { const char *json; bool focused; } Elsewhere;

static void *say_elsewhere(void *arg) {
    Elsewhere *it = arg;
    it->focused = rv_secret_field_is_focused();
    say(RAVINE_LINUX_TRACE_INPUT, it->json);
    return NULL;
}

/* Typed in the secret field, a key leaves nothing in the recorder: neither what it was, nor that there was one. */
static void test_trace_secret(void) {
    char dir[PATH_MAX], file[PATH_MAX], stream[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-secret"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    snprintf(stream, sizeof stream, "%s/trace.events.jsonl", dir);
    const uint64_t host = 301, deck = 302, other = 303;
    CHECK(ravine_linux_configure_main_window(host) == 1 && ravine_linux_configure_deck(deck) == 1);
    trace_with("full", file);
    static const char *const typed[] = { "{\"event\":\"input.edit\",\"key\":\"s\"}", "{\"event\":\"input.key\",\"char\":\"s\"}", "{\"event\":\"input.key\",\"text\":\"hunter2\"}",
        "{\"event\":\"input.key\",\"key\":\"s\"}", "{\"event\":\"input.key\",\"key\":\"tab\",\"text\":\"hunter2\"}", "{\"event\":\"Edit\",\"key\":\"escape\"}",
        "{\"event\":\"input.key\",\"key\":\"tab\",\"\\u0074ext\":\"hunter2\"}", "{\"event\":\"input.key\",\"tab\":\"hunter2\"}", "hunter2" };
    static const char *const keys[] = { "{\"event\":\"input.key\",\"key\":\"Escape\"}", "{\"key\":\"return\"}", "{\"key\":\"enter\"}", "{\"key\":\"tab\"}", "{\"key\":\"backtab\"}", "{\"key\":\"shift-tab\"}" };
    const size_t types = sizeof typed / sizeof *typed, controls = sizeof keys / sizeof *keys;

    CHECK(!rv_secret_field_is_mounted() && !rv_secret_field_is_focused());
    for (size_t i = 0; i < types - 1; i++) say(RAVINE_LINUX_TRACE_INPUT, typed[i]);
    CHECK(count_lines(stream) == types - 1); /* with the keyboard elsewhere, each of them is recorded */
    ravine_linux_secret_show(host, 500, 60, 200, 28, true);
    CHECK(rv_secret_field_is_mounted() && !rv_secret_field_is_focused());
    say(RAVINE_LINUX_TRACE_INPUT, typed[0]);
    CHECK(count_lines(stream) == types);

    ravine_linux_secret_focus(host);
    CHECK(rv_secret_field_is_focused());
    char *before = dumped_to(file);
    CHECK(says(before, "native.first_responder", "\"secret\"") && says(before, "native.secret_mounted", "true"));
    uint8_t masked[20];
    fill_random_masked(masked, sizeof masked, 0x5EC2E7u);
    for (size_t i = 0; i < sizeof masked; i++) {
        insert_masked(host, masked + i, 1);
        char json[64];
        snprintf(json, sizeof json, "{\"event\":\"input.edit\",\"key\":\"%c\"}", (char)(uint8_t)~masked[i]);
        say(RAVINE_LINUX_TRACE_INPUT, json);
        say(RAVINE_LINUX_TRACE_INPUT | RAVINE_LINUX_TRACE_FOCUS | RAVINE_LINUX_TRACE_DUMP, json);
        rv_linux_secure_zero(json, sizeof json);
    }
    for (size_t i = 0; i < types; i++) {
        say(RAVINE_LINUX_TRACE_INPUT, typed[i]);
        Elsewhere it = { typed[i], false };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, say_elsewhere, &it) == 0 && pthread_join(thread, NULL) == 0 && it.focused);
    }
    char *after = dumped_to(file), *seq = before ? json_at(before, "trace.seq") : NULL, *dropped = before ? json_at(before, "trace.dropped_events") : NULL;
    CHECK(count_lines(stream) == types && count_lines(file) == 2);
    CHECK(seq && says(after, "trace.seq", seq) && dropped && says(after, "trace.dropped_events", dropped));
    free(before);
    free(after);
    free(seq);
    free(dropped);
    /* No other kind is held back, and the keys that type nothing are told. */
    say(RAVINE_LINUX_TRACE_FOCUS, "{\"event\":\"focus.kept\"}");
    for (size_t i = 0; i < controls; i++) say(RAVINE_LINUX_TRACE_INPUT, keys[i]);
    CHECK(count_lines(stream) == types + 1 + controls);
    uint8_t clear[sizeof masked];
    for (size_t i = 0; i < sizeof masked; i++) clear[i] = (uint8_t)~masked[i];
    const char *const files[] = { stream, file };
    for (size_t f = 0; f < 2; f++) {
        size_t len = 0;
        char *all = read_entire_file(files[f], &len);
        bool leaked = false;
        for (size_t i = 0; all && i + sizeof clear <= len; i++) leaked |= memcmp(all + i, clear, sizeof clear) == 0;
        CHECK(all && len > 0 && !leaked);
        free(all);
    }
    rv_linux_secure_zero(clear, sizeof clear);

    /* Each way a field lets the keyboard go: given back, hidden, and gone with its window, whichever window that is. */
    ravine_linux_secret_resign(host);
    CHECK(!rv_secret_field_is_focused());
    ravine_linux_secret_focus(host);
    CHECK(rv_secret_field_is_focused());
    ravine_linux_secret_hide(host);
    CHECK(!rv_secret_field_is_focused() && !rv_secret_field_is_mounted());
    ravine_linux_secret_show(deck, 0, 0, 200, 28, true);
    ravine_linux_secret_show(other, 0, 0, 200, 28, true);
    ravine_linux_secret_focus(deck);
    ravine_linux_secret_focus(other);
    CHECK(rv_secret_field_is_focused() && rv_secret_field_is_mounted());
    ravine_linux_note_window_closed(deck);
    CHECK(rv_secret_field_is_focused() && !rv_secret_field_is_mounted());
    ravine_linux_note_window_closed(other);
    CHECK(!rv_secret_field_is_focused());
    ravine_linux_note_window_closed(other);
    ravine_linux_secret_show(host, 0, 0, 200, 28, true);
    ravine_linux_secret_focus(host);
    CHECK(rv_secret_field_is_focused());
    ravine_linux_note_window_closed(host);
    CHECK(!rv_secret_field_is_focused());
    drain_events();
    trace_off();
    rm_rf(dir);
}

static void test_trace_dump(void) {
    char dir[PATH_MAX], file[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-dump"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    const uint64_t host = 311, deck = 312;
    CHECK(ravine_linux_configure_main_window(host) == 1);
    drain_events();
    trace_with("full", file);
    char *said = dumped_to(file);
    CHECK(says(said, "event", "\"ravine_linux.dump\"") && says(said, "req", "\"r-1\"") && says(said, "reason", "\"test\""));
    static const char *const members[] = { "pid", "main", "deck", "previews", "events", "look", "dark", "more_contrast", "less_motion", "connected",
        "waiting", "computers", "materials", "native.first_responder", "native.key_window", "native.secret_mounted", "native.pane_mounted" };
    for (size_t i = 0; said && i < sizeof members / sizeof *members; i++) CHECK(!says_nothing_of(said, members[i]));
    CHECK(says(said, "app", "null") && says(said, "ring", "[]"));
    CHECK(says(said, "trace", "{\"seq\":0,\"failed\":0,\"refusals\":0,\"dumps\":1,\"dropped_events\":0,\"native_orphan\":false}"));
    free(said);

    /* The app's own state, as it was last told, one after the other and none too long. */
    ravine_host_trace_state((const uint8_t *)"{ \"panel\":\"secrets\",\n\"n\":[1,2] }", 32, 0);
    CHECK(dump_says(file, "app.panel", "\"secrets\"") && dump_says(file, "app.n", "[1,2]"));
    hold("{\"n\":", 0);
    hold("", 0);
    hold("[]", 0);
    char *longest = stuffed("{\"a\":\"", 'z', 16384 - 8, "\"}"), *longer = stuffed("{\"a\":\"", 'z', 16384 - 7, "\"}");
    CHECK(strlen(longest) == 16384);
    hold(longer, 0);
    said = dumped_to(file);
    CHECK(says(said, "app.panel", "\"secrets\"") && says(said, "trace.dropped_events", "3"));
    free(said);
    hold(longest, 0);
    said = dumped_to(file);
    char *app = said ? json_at(said, "app") : NULL;
    CHECK(app && strcmp(app, longest) == 0);
    free(app);
    free(said);
    free(longest);
    free(longer);
    hold("{\"n\":3}", 0);
    CHECK(dump_says(file, "app", "{\"n\":3}"));
    /* An id is text in the line, whatever it holds. */
    CHECK(rv_trace_dump_req("a\"},\n{", "b\\"));
    said = line_of(file, -1);
    CHECK(is_object(said) && says(said, "req", "\"a\\\"},\\n{\"") && says(said, "reason", "\"b\\\\\""));
    free(said);
    CHECK(!rv_trace_dump_req(NULL, "b") && !rv_trace_dump_req("a", NULL));

    /* The signal is answered once a second, and what is asked by name each time. */
    trace_with("full", file);
    size_t before = count_lines(file);
    trigger_sigusr1();
    trigger_sigusr1();
    CHECK(count_lines(file) == before + 1);
    said = line_of(file, -1);
    CHECK(is_object(said) && says(said, "event", "\"ravine_linux.sigusr1\"") && says_nothing_of(said, "req") && says_nothing_of(said, "reason"));
    CHECK(says(said, "ring", "[]") && says(said, "app", "null") && says(said, "trace.dumps", "1"));
    free(said);
    for (int i = 0; i < 5; i++) CHECK(rv_trace_dump_req("again", "test"));
    CHECK(count_lines(file) == before + 6);

    /* Who has the keyboard, and in which window. */
    ravine_linux_note_app_active(false);
    CHECK(dump_says(file, "native", "{\"first_responder\":\"none\",\"key_window\":\"none\",\"pane_mounted\":false,\"secret_mounted\":false}"));
    ravine_linux_note_app_active(true);
    CHECK(dump_says(file, "native", "{\"first_responder\":\"blood\",\"key_window\":\"main\",\"pane_mounted\":false,\"secret_mounted\":false}"));
    ravine_linux_text_pane_show(host, 440, 100, 340, 400, (const uint8_t *)"text", 4, false, true);
    CHECK(rv_text_pane_is_mounted());
    CHECK(dump_says(file, "native", "{\"first_responder\":\"other\",\"key_window\":\"main\",\"pane_mounted\":true,\"secret_mounted\":false}"));
    ravine_linux_secret_show(host, 500, 60, 200, 28, true);
    ravine_linux_secret_focus(host);
    CHECK(dump_says(file, "native", "{\"first_responder\":\"secret\",\"key_window\":\"main\",\"pane_mounted\":true,\"secret_mounted\":true}"));
    ravine_linux_secret_hide(host);
    ravine_linux_text_pane_hide(host);
    CHECK(!rv_text_pane_is_mounted() && ravine_linux_configure_deck(deck) == 1);
    ravine_linux_set_window_geometry(deck, true, 0, 0, 300, 400);
    CHECK(dump_says(file, "native.key_window", "\"deck\""));
    ravine_linux_set_window_geometry(deck, false, 0, 0, 300, 400);
    CHECK(dump_says(file, "native.key_window", "\"main\""));
    ravine_linux_note_window_closed(deck);
    ravine_linux_note_app_active(false);
    drain_events();

    /* By itself, a dump comes at most every ten seconds for a kind, sixty-four times in all, and from any thread. */
    trace_with("invariants,store", file);
    before = count_lines(file);
    say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, "{\"event\":\"invariant.broken\",\"ok\":false}");
    CHECK(count_lines(file) == before + 1);
    said = line_of(file, -1);
    CHECK(says(said, "event", "\"ravine_linux.dump\"") && says(said, "reason", "\"invariants\"") && said && says_nothing_of(said, "req"));
    CHECK(says(said, "ring.#", "1") && says(said, "trace.failed", "1"));
    free(said);
    say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, "{\"event\":\"invariant.broken\",\"ok\":false}");
    CHECK(count_lines(file) == before + 1);
    /* A kind that is off records nothing, and may still ask; so may no kind at all, with or without an event. */
    say(RAVINE_LINUX_TRACE_HOT | RAVINE_LINUX_TRACE_DUMP, "{\"event\":\"x\"}");
    ravine_linux_trace_event(RAVINE_LINUX_TRACE_DUMP, NULL, 0);
    said = line_of(file, -1);
    CHECK(count_lines(file) == before + 3 && says(said, "reason", "\"dump\"") && says(said, "trace.seq", "2") && says(said, "trace.dropped_events", "0"));
    free(said);
    rv_trace_advance_for_test(10001);
    say(RAVINE_LINUX_TRACE_DUMP, "{\"event\":\"asked\"}");
    said = line_of(file, -1);
    CHECK(count_lines(file) == before + 4 && says(said, "ring.2.cat", "\"dump\"") && says(said, "ring.2.event", "\"asked\""));
    free(said);
    for (int i = 0; i < 70; i++) {
        rv_trace_advance_for_test(10001);
        say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, "{\"ok\":true}");
    }
    CHECK(count_lines(file) == before + 64);
    CHECK(rv_trace_dump_req("still", "asked") && count_lines(file) == before + 65);
    ravine_linux_note_window_closed(host);
    drain_events();
    trace_off();
    rm_rf(dir);
}

/* How many dumps `json`, of an invariant, adds to `file`. */
static size_t adds(const char *file, const char *json) {
    size_t before = count_lines(file);
    say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, json);
    return count_lines(file) - before;
}

static size_t adds_numbered(const char *file, const char *name, int number) {
    char json[64];
    snprintf(json, sizeof json, "{\"name\":\"%s%d\"}", name, number);
    return adds(file, json);
}

static void *break_elsewhere(void *arg) {
    (void)arg;
    for (int i = 0; i < 2; i++) {
        say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, "{\"name\":\"away.a\"}");
        say(RAVINE_LINUX_TRACE_INVARIANTS | RAVINE_LINUX_TRACE_DUMP, "{\"name\":\"away.b\"}");
    }
    return NULL;
}

/* Each invariant has ten seconds of its own between two dumps, so that one which breaks hides no other. */
static void test_trace_dump_each_invariant(void) {
    char dir[PATH_MAX], file[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-each"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    drain_events();
    trace_with("full", file);
    uint64_t began = rv_linux_mono_ns();
    CHECK(adds(file, "{\"event\":\"invariant.broken\",\"name\":\"SlowTurn\",\"ok\":false,\"detail_a\":1}") == 1);
    CHECK(adds(file, "{\"event\":\"invariant.broken\",\"name\":\"FocusOrphan\",\"ok\":false}") == 1);
    CHECK(rv_linux_mono_ns() - began < 1000000000u);
    char *said = line_of(file, -1);
    CHECK(says(said, "reason", "\"invariants\"") && says(said, "ring.1.name", "\"FocusOrphan\"") && says(said, "trace.failed", "2"));
    free(said);
    /* The same one again, whatever else it says and however its name is spelled. */
    CHECK(adds(file, "{\"event\":\"invariant.broken\",\"name\":\"SlowTurn\",\"ok\":false,\"detail_a\":2}") == 0);
    CHECK(adds(file, " { \"detail_a\" : 3, \"n\\u0061me\" : \"Slow\\u0054urn\" } ") == 0);
    CHECK(adds(file, "{\"name\":\"FocusOrphan\"}") == 0);
    /* One with no name is known by its kind, or by its event. What is inside a member names nothing. */
    CHECK(adds(file, "{\"event\":\"invariant.broken\",\"kind\":\"a\"}") == 1 && adds(file, "{\"kind\":\"b\"}") == 1);
    CHECK(adds(file, "{\"kind\":\"a\",\"of\":{\"name\":\"c\"}}") == 0);
    CHECK(adds(file, "{\"event\":\"one.fail\"}") == 1 && adds(file, "{\"event\":\"two.fail\"}") == 1 && adds(file, "{\"event\":\"one.fail\"}") == 0);
    CHECK(adds(file, "{\"ok\":false}") == 1 && adds(file, "{\"name\":3}") == 0 && adds(file, "not json") == 0 && adds(file, "") == 0);
    /* Time passes for all of them alike. */
    rv_trace_advance_for_test(9000);
    CHECK(adds(file, "{\"name\":\"SlowTurn\"}") == 0 && adds(file, "{\"name\":\"FocusOrphan\"}") == 0 && adds(file, "{\"name\":\"PendingLost\"}") == 1);
    rv_trace_advance_for_test(1001);
    CHECK(adds(file, "{\"name\":\"SlowTurn\"}") == 1 && adds(file, "{\"name\":\"FocusOrphan\"}") == 1 && adds(file, "{\"name\":\"PendingLost\"}") == 0);
    CHECK(adds(file, "{\"name\":\"SlowTurn\"}") == 0 && adds(file, "{\"name\":\"FocusOrphan\"}") == 0);
    /* Of more of them than are remembered, the ones dumped for last are. */
    rv_trace_advance_for_test(10001);
    for (int i = 0; i < 20; i++) CHECK(adds_numbered(file, "n", i) == 1);
    for (int i = 4; i < 20; i++) CHECK(adds_numbered(file, "n", i) == 0);
    /* From another thread too, and the other kinds still have ten seconds each. */
    size_t before = count_lines(file);
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, break_elsewhere, NULL) == 0 && pthread_join(thread, NULL) == 0 && count_lines(file) == before);
    CHECK(ravine_linux_poll_event(NULL) == RAVINE_LINUX_NONE && count_lines(file) == before + 2);
    CHECK(ravine_linux_poll_event(NULL) == RAVINE_LINUX_NONE && count_lines(file) == before + 2);
    say(RAVINE_LINUX_TRACE_STORE | RAVINE_LINUX_TRACE_DUMP, "{\"name\":\"a\"}");
    say(RAVINE_LINUX_TRACE_STORE | RAVINE_LINUX_TRACE_DUMP, "{\"name\":\"b\"}");
    CHECK(count_lines(file) == before + 3);
    /* All of them together still have sixty-four. */
    for (int i = 0; i < 70; i++) (void)adds_numbered(file, "last", i);
    CHECK(count_lines(file) == 64);
    trace_off();
    rm_rf(dir);
}

static void *ask_elsewhere(void *arg) {
    say(RAVINE_LINUX_TRACE_STORE | RAVINE_LINUX_TRACE_DUMP, "{\"refusal\":\"x\"}");
    *(bool *)arg = rv_trace_dump_req("not", "here");
    return NULL;
}

/* A dump asked for on another thread wakes the main one, which writes it. */
static void test_trace_dump_elsewhere(int wake_read_fd) {
    char dir[PATH_MAX], file[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-else"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    drain_events();
    char byte[64];
    while (read(wake_read_fd, byte, sizeof byte) > 0) {}
    trace_with("full", file);
    pthread_t thread;
    bool answered = true;
    CHECK(pthread_create(&thread, NULL, ask_elsewhere, &answered) == 0 && pthread_join(thread, NULL) == 0);
    CHECK(!answered && access(file, F_OK) != 0);
    struct pollfd waited = { .fd = wake_read_fd, .events = POLLIN };
    CHECK(poll(&waited, 1, 1000) == 1);
    CHECK(ravine_linux_poll_event(NULL) == RAVINE_LINUX_NONE && count_lines(file) == 1);
    char *said = line_of(file, 0);
    CHECK(is_object(said) && says(said, "reason", "\"store\"") && says(said, "trace.refusals", "1"));
    free(said);
    CHECK(ravine_linux_poll_event(NULL) == RAVINE_LINUX_NONE && count_lines(file) == 1);
    while (read(wake_read_fd, byte, sizeof byte) > 0) {}
    trace_off();
    rm_rf(dir);
}

/* A native view that is there when the app does not mean it to be, or the other way round, breaks an invariant once,
 * with a dump, and says when it holds again. */
static void test_trace_orphan(void) {
    char dir[PATH_MAX], file[PATH_MAX], stream[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-orphan"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    snprintf(stream, sizeof stream, "%s/trace.events.jsonl", dir);
    const uint64_t host = 321;
    CHECK(ravine_linux_configure_main_window(host) == 1);
    trace_with("full", file);
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK(dump_says(file, "trace.native_orphan", "false"));
    /* The view comes one call after it is asked for, and goes one call late. */
    hold("{}", 1);
    ravine_linux_secret_show(host, 500, 60, 200, 28, true);
    for (int i = 0; i < 3; i++) hold("{}", 1);
    hold("{}", 0);
    ravine_linux_secret_hide(host);
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK(dump_says(file, "trace.native_orphan", "false") && dump_says(file, "trace.failed", "0") && count_lines(stream) == 0);

    ravine_linux_secret_show(host, 500, 60, 200, 28, true);
    hold("{}", 0);
    CHECK(dump_says(file, "trace.native_orphan", "false"));
    size_t before = count_lines(file);
    for (int i = 0; i < 4; i++) hold("{}", 0);
    char *dump = line_of(file, -1);
    CHECK(count_lines(file) == before + 1 && says(dump, "reason", "\"invariants\"") && says(dump, "trace.native_orphan", "true"));
    CHECK(says(dump, "ring.0.name", "\"native_orphan\"") && says(dump, "native.secret_mounted", "true"));
    free(dump);
    CHECK(dump_says(file, "trace.native_orphan", "true") && dump_says(file, "trace.failed", "1") && count_lines(stream) == 1);
    char *broken = line_of(stream, 0);
    CHECK(is_object(broken) && says(broken, "cat", "\"invariants\"") && says(broken, "name", "\"native_orphan\"") && says(broken, "ok", "false"));
    CHECK(says(broken, "event", "\"invariant.broken\"") && says(broken, "broken", "true"));
    CHECK(says(broken, "secret_mounted", "true") && says(broken, "secret_expected", "false") && says(broken, "pane_mounted", "false"));
    free(broken);
    ravine_linux_secret_hide(host);
    before = count_lines(file);
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK(count_lines(file) == before && dump_says(file, "trace.native_orphan", "false") && dump_says(file, "trace.failed", "1"));
    char *clear = line_of(stream, -1);
    CHECK(count_lines(stream) == 2 && says(clear, "cat", "\"invariants\"") && says(clear, "event", "\"invariant.clear\"") && says(clear, "name", "\"native_orphan\""));
    CHECK(says(clear, "broken", "false") && says(clear, "ok", "true") && says(clear, "secret_mounted", "false"));
    free(clear);

    /* The text pane is watched too, here meant to be shown and missing. */
    hold("{}", 2);
    hold("{}", 2);
    CHECK(dump_says(file, "trace.native_orphan", "true") && dump_says(file, "trace.failed", "2"));
    broken = line_of(stream, -1);
    CHECK(is_object(broken) && says(broken, "pane_expected", "true") && says(broken, "pane_mounted", "false"));
    free(broken);
    ravine_linux_text_pane_show(host, 440, 100, 340, 400, (const uint8_t *)"text", 4, false, true);
    hold("{}", 2);
    CHECK(dump_says(file, "trace.native_orphan", "false"));
    ravine_linux_text_pane_hide(host);
    hold("{}", 0);
    /* Back and forth, it never breaks twice without holding in between. */
    for (int i = 0; i < 40; i++) hold("{}", i % 7 < 4 ? 1 : 0);
    hold("{}", 0);
    CHECK(count_lines(stream) == 16);
    for (int i = 0; i < 16; i++) {
        char *turn = line_of(stream, i);
        CHECK(says(turn, "broken", i % 2 == 0 ? "true" : "false"));
        free(turn);
    }
    /* With invariants off, it is neither said nor dumped. */
    (void)unlink(file);
    trace_with("input", file);
    for (int i = 0; i < 3; i++) hold("{}", 1);
    hold("{}", 0);
    CHECK(access(file, F_OK) != 0 && count_lines(stream) == 16);
    ravine_linux_note_window_closed(host);
    drain_events();
    trace_off();
    rm_rf(dir);
}

/* The app is told of what its queue lost: the first time in the stream, and every time in the count. */
static void test_trace_queue(void) {
    char dir[PATH_MAX], file[PATH_MAX], stream[PATH_MAX];
    CHECK(make_temp_dir(dir, "trace-queue"));
    snprintf(file, sizeof file, "%s/trace.jsonl", dir);
    snprintf(stream, sizeof stream, "%s/trace.events.jsonl", dir);
    drain_events();
    trace_with("full", file);
    for (int i = 0; i < 256; i++) CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 27));
    CHECK(dump_says(file, "trace.dropped_events", "0"));
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 27) && !ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 27));
    CHECK(count_lines(stream) == 1);
    CHECK(ravine_linux_push_event(RAVINE_LINUX_QUIT, 0)); /* it arrives, in the place of the oldest key */
    char *said = dumped_to(file), *told = line_of(stream, 0);
    CHECK(says(said, "trace.dropped_events", "3") && says(said, "trace.failed", "1") && says(said, "events", "256"));
    CHECK(count_lines(stream) == 1 && says(told, "cat", "\"invariants\"") && says(told, "name", "\"event_queue_full\""));
    free(said);
    free(told);
    /* What is pushed with the queue's lock held is counted the next time the app looks for events. */
    rv_linux_lock();
    bool pushed = rv_linux_push_locked(RAVINE_LINUX_PANE_KEY, 27);
    rv_linux_unlock();
    CHECK(!pushed && ravine_linux_poll_event(NULL) != RAVINE_LINUX_NONE && dump_says(file, "trace.dropped_events", "4"));
    (void)ravine_linux_answer_quit(false);
    drain_events();
    trace_off();
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 6-10: Recipe runner (args, UTF-8 tail, 200m policy, deadline exit,
 *            fork-race SIGKILL cleanup, EMFILE starvation, 0-FD leak)
 * -------------------------------------------------------------------------- */

static uint32_t start_recipe_c(
    const char *path, const char *data, const char *recipe,
    const char *server, const char *name, const char *mode) {
    return ravine_host_run_recipe(
        (const uint8_t *)path, path ? strlen(path) : 0,
        (const uint8_t *)data, data ? strlen(data) : 0,
        (const uint8_t *)recipe, recipe ? strlen(recipe) : 0,
        (const uint8_t *)server, server ? strlen(server) : 0,
        (const uint8_t *)name, name ? strlen(name) : 0,
        (const uint8_t *)mode, mode ? strlen(mode) : 0);
}

static size_t get_recipe_error_str(char out[4097]) {
    uint64_t len = ravine_host_recipe_error((uint8_t *)out, 4096);
    out[len] = '\0';
    return (size_t)len;
}

static bool run_script_recipe(const char *dir, const char *body, bool *out_ok) {
    char script[PATH_MAX];
    snprintf(script, sizeof script, "%s/ravine.sh", dir);
    char full[4096];
    snprintf(full, sizeof full, "#!/bin/sh\n%s", body);
    if (!write_file_mode(script, full, 0700)) return false;
    setenv("RAVINE_CLI_BIN", script, 1);
    drain_events();
    if (start_recipe_c("/ignored", "/tmp/d", "dev", "", "box", "isolated") != 1) return false;
    uint64_t arg = 99;
    bool got = wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000);
    if (out_ok) *out_ok = (arg == 1);
    return got;
}

static int count_open_fds(void) {
    int count = 0;
    for (int fd = 0; fd < 256; fd++) {
        if (fcntl(fd, F_GETFD) != -1) count++;
    }
    return count;
}

static void test_recipe_basic_and_tail(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "recipe"));
    char script[PATH_MAX], args_log[PATH_MAX];
    snprintf(script, sizeof script, "%s/fake-ravine.sh", dir);
    snprintf(args_log, sizeof args_log, "%s/args.txt", dir);

    char body[1024];
    snprintf(body, sizeof body,
        "#!/bin/sh\n"
        "printf '%%s\\n' \"$@\" > '%s'\n"
        "case \"$*\" in\n"
        "  *slow-recipe*) sleep 0.25; exit 0 ;;\n"
        "  *fail-recipe*) echo 'recipe failed: disk full' >&2; exit 1 ;;\n"
        "  *) exit 0 ;;\n"
        "esac\n", args_log);
    CHECK(write_file_mode(script, body, 0700));

    /* Empty required args rejected. */
    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    CHECK(start_recipe_c("", "/tmp/d", "dev", "", "box", "isolated") == 0);
    CHECK(start_recipe_c(script, "", "dev", "", "box", "isolated") == 0);
    CHECK(start_recipe_c(script, "/tmp/d", "", "", "box", "isolated") == 0);
    CHECK(start_recipe_c(script, "/tmp/d", "dev", "", "", "isolated") == 0);
    CHECK(start_recipe_c(script, "/tmp/d", "dev", "", "box", "") == 0);

    /* Exit 0 with --host. */
    setenv("RAVINE_CLI_BIN", script, 1);
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "srv1", "box1", "isolated") == 1);
    uint64_t arg = 99;
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) && arg == 1);
    char err[4097];
    CHECK(get_recipe_error_str(err) == 0);
    char *recorded = read_entire_file(args_log, NULL);
    CHECK(recorded && strcmp(recorded, "computers\nsetup\n--recipe\ndev\n--data\n/tmp/d\n--host\nsrv1\n--\nbox1\nisolated\n") == 0);
    free(recorded);

    /* Exit 1 without --host + stderr capture. */
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "fail-recipe", "", "box2", "allowlist") == 1);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) && arg == 0);
    CHECK(ravine_linux_recipe_error((uint8_t *)err, 5) == 0);
    CHECK(ravine_linux_recipe_error(NULL, 512) == 0);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "recipe failed: disk full") == 0);

    /* Concurrent run rejected while in flight. */
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "slow-recipe", "", "box3", "isolated") == 1);
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box4", "isolated") == 0);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) && arg == 1);

    /* Repeated failed launches (missing binary) must leak 0 file descriptors! */
    char missing[PATH_MAX];
    snprintf(missing, sizeof missing, "%s/does-not-exist", dir);
    setenv("RAVINE_CLI_BIN", missing, 1);
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box5", "isolated") == 1);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 2000) && arg == 0);
    CHECK(get_recipe_error_str(err) > 0);
    int fds_before = count_open_fds();
    for (int i = 0; i < 20; i++) {
        CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box5", "isolated") == 1);
        CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 2000) && arg == 0);
    }
    int fds_after = count_open_fds();
    CHECK(fds_after == fds_before);

    /* Rolling 4096-byte UTF-8 tail with even/odd cut inside 2-byte 'é'. */
    bool ok = false;
    const char *pads[2] = { "", "x" };
    for (int p = 0; p < 2; p++) {
        char utf_body[1024];
        snprintf(utf_body, sizeof utf_body,
            "i=0\n"
            "while [ $i -lt 256 ]; do printf '\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251'; i=$((i + 1)); done\n"
            "printf '\\n%srecipe failed: \\302\\253 ripgrep \\302\\273 missing\\n' >&2\n"
            "exit 1\n", pads[p]);
        CHECK(run_script_recipe(dir, utf_body, &ok) && !ok);
        size_t elen = get_recipe_error_str(err);
        CHECK(elen > 4090 && elen <= 4096);
        CHECK(is_valid_utf8_bytes((const uint8_t *)err, elen));
        CHECK(memcmp(err, "\xC3\xA9", 2) == 0);
        CHECK(strstr(err, "recipe failed: \xC2\xAB ripgrep \xC2\xBB missing") != NULL);
    }

    /* Invalid interior UTF-8 bytes replaced with '?', truncated tail dropped. */
    CHECK(run_script_recipe(dir, "printf 'disk \\377\\355\\240\\200 full \\342\\202'\nexit 1\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "disk ???? full") == 0);

    /* Silent exit code reported cleanly. */
    CHECK(run_script_recipe(dir, "exit 3\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine exited with 3") == 0);

    /* Grandchild keeping stdout open does not hang completion! */
    CHECK(run_script_recipe(dir, "sleep 8 &\necho 'recipe failed: no disk'\nexit 1\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "recipe failed: no disk") == 0);
    CHECK(run_script_recipe(dir, "(i=0; while [ $i -lt 80 ]; do echo still; sleep 0.1; i=$((i + 1)); done) &\nexit 0\n", &ok) && ok);

    unsetenv("RAVINE_CLI_BIN");
    rm_rf(dir);
}

static bool begin_recipe_script(const char *dir, const char *limit_ms, const char *body) {
    char script[PATH_MAX], begun[PATH_MAX], go[PATH_MAX];
    snprintf(script, sizeof script, "%s/ravine.sh", dir);
    snprintf(begun, sizeof begun, "%s/begun", dir);
    snprintf(go, sizeof go, "%s/go", dir);
    (void)unlink(begun);
    (void)unlink(go);

    char full[2048];
    snprintf(full, sizeof full, "#!/bin/sh\ncd '%s'\n%s", dir, body);
    if (!write_file_mode(script, full, 0700)) return false;
    setenv("RAVINE_CLI_BIN", script, 1);
    if (limit_ms) setenv("RAVINE_RECIPE_TIMEOUT_MS", limit_ms, 1);
    else unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    drain_events();
    if (start_recipe_c("/ignored", "/tmp/d", "dev", "srv1", "box", "isolated") != 1) return false;
    if (!wait_for_file(begun, 5000)) return false;
    rv_linux_sleep_ms(120);
    return true;
}

static void test_recipe_timeouts_and_deadline(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "timeout"));
    char err[4097];
    bool ok = false;

    /* Real short timeout (0.2s) + SIGTERM-ignoring process killed cleanly. */
    setenv("RAVINE_RECIPE_TIMEOUT_MS", "200", 1);
    CHECK(run_script_recipe(dir, "exec sleep 8\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 0.2 seconds, and was stopped.") == 0);

    CHECK(run_script_recipe(dir, "trap '' TERM\ni=0\nwhile [ $i -lt 80 ]; do sleep 0.1; i=$((i + 1)); done\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strstr(err, "was stopped.") != NULL);

    /* Invalid timeout overrides are ignored (falls back to 200m). */
    static const char *const BAD_LIMITS[] = { "0", "-5", "soon", "200ms", "", "2147483648" };
    for (size_t i = 0; i < sizeof BAD_LIMITS / sizeof *BAD_LIMITS; i++) {
        setenv("RAVINE_RECIPE_TIMEOUT_MS", BAD_LIMITS[i], 1);
        CHECK(run_script_recipe(dir, "sleep 0.1\n", &ok) && ok);
    }
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");

    /* Deterministic 200-minute policy + singular/non-scientific formatting via clock hook. */
    atomic_store(&g_clock_ahead_ms, 0);
    atomic_store(&g_clock_held_ms, 0);
    ravine_linux_recipe_set_test_clock(fake_awake_ms);

    enum { MINUTE_MS = 60 * 1000 };
    CHECK(begin_recipe_script(dir, NULL,
        "touch begun\ni=0\nwhile [ $i -lt 200 ]; do echo 'Building the disk'; sleep 0.05; i=$((i + 1)); done\n"));
    uint64_t arg = 99;
    for (int m = 11; m < 200; m += 53) {
        atomic_store(&g_clock_ahead_ms, (uint64_t)m * MINUTE_MS);
        CHECK(!wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 120));
    }
    atomic_store(&g_clock_ahead_ms, 190ULL * MINUTE_MS + 1000ULL);
    CHECK(!wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 120));
    atomic_store(&g_clock_ahead_ms, 200ULL * MINUTE_MS + 100ULL);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == 0);
    CHECK(get_recipe_error_str(err) > 0);
    CHECK(strncmp(err, "ravine had not finished after 200 minutes, and was stopped. It last said:\nBuilding the disk", 91) == 0);
    atomic_store(&g_clock_ahead_ms, 0);

    /* Singular "1 minute". */
    atomic_store(&g_clock_held_ms, rv_linux_awake_ms());
    CHECK(begin_recipe_script(dir, "60000", "touch begun\nwhile :; do sleep 0.05; done\n"));
    atomic_store(&g_clock_held_ms, 0);
    atomic_store(&g_clock_ahead_ms, 60000ULL + 50ULL);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == 0);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 1 minute, and was stopped.") == 0);
    atomic_store(&g_clock_ahead_ms, 0);

    /* Singular "1 second". */
    atomic_store(&g_clock_held_ms, rv_linux_awake_ms());
    CHECK(begin_recipe_script(dir, "1000", "touch begun\nwhile :; do sleep 0.05; done\n"));
    atomic_store(&g_clock_held_ms, 0);
    atomic_store(&g_clock_ahead_ms, 1000ULL + 50ULL);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == 0);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 1 second, and was stopped.") == 0);
    atomic_store(&g_clock_ahead_ms, 0);

    /* INT_MAX ms formatted without scientific notation. */
    CHECK(begin_recipe_script(dir, "2147483647", "touch begun\nwhile :; do sleep 0.05; done\n"));
    atomic_store(&g_clock_ahead_ms, 2147483647ULL + 50ULL);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == 0);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 2147483.647 seconds, and was stopped.") == 0);
    atomic_store(&g_clock_ahead_ms, 0);

    /* Rolling 4096-byte UTF-8 tail combined with 200-minute timeout header. */
    CHECK(begin_recipe_script(dir, NULL,
        "i=0\nwhile [ $i -lt 300 ]; do printf '\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251\\303\\251'; i=$((i + 1)); done\n"
        "printf ' the last of it'\ntouch begun\nwhile [ ! -e go ]; do sleep 0.05; done\n"));
    atomic_store(&g_clock_ahead_ms, 201ULL * MINUTE_MS);
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == 0);
    atomic_store(&g_clock_ahead_ms, 0);
    size_t elen = get_recipe_error_str(err);
    CHECK(elen > 4000 && elen <= 4096 && is_valid_utf8_bytes((const uint8_t *)err, elen));
    CHECK(strncmp(err, "ravine had not finished after 200 minutes, and was stopped. It last said:\n\xC3\xA9", 76) == 0);
    CHECK(elen >= 16 && memcmp(err + elen - 16, "\xA9 the last of it", 16) == 0);

    /* Deadline-landing exit check:
     * Case A (turns 0..1): child closes stdout/stderr right as deadline hits and exits 40ms later ->
     *   hits the `out_pipe < 0` grace path and completes as RECIPE_ENDED (not timed out).
     * Case B (turns 2..3): child exits while a grandchild briefly holds stdout open as deadline hits ->
     *   hits the `has_exited(pid)` (`waitid WNOWAIT`) path and completes as RECIPE_ENDED. */
    for (int turn = 0; turn < 4; turn++) {
        int fails = turn % 2;
        char gate[PATH_MAX], closed_flag[PATH_MAX];
        snprintf(gate, sizeof gate, "%s/gate-%d", dir, turn);
        snprintf(closed_flag, sizeof closed_flag, "%s/closed-%d", dir, turn);
        (void)unlink(gate);
        (void)unlink(closed_flag);
        CHECK(mkfifo(gate, 0600) == 0);

        char dbody[512];
        if (turn < 2) {
            snprintf(dbody, sizeof dbody,
                "echo 'recipe failed: no disk'\n"
                "touch begun\n"
                "read _ < '%s'\n"
                "exec >&- 2>&-\n"
                "touch '%s'\n"
                "sleep 0.04\n"
                "exit %d\n", gate, closed_flag, fails);
        } else {
            snprintf(dbody, sizeof dbody,
                "echo 'recipe failed: no disk'\n"
                "touch begun\n"
                "read _ < '%s'\n"
                "(sleep 0.12) &\n"
                "touch '%s'\n"
                "exit %d\n", gate, closed_flag, fails);
        }
        CHECK(begin_recipe_script(dir, NULL, dbody));
        int gfd = open(gate, O_WRONLY | O_CLOEXEC);
        CHECK(gfd >= 0);
        if (gfd >= 0) {
            ssize_t wr = write(gfd, "g\n", 2);
            (void)wr;
            close(gfd);
        }
        CHECK(wait_for_file(closed_flag, 3000));
        atomic_store(&g_clock_ahead_ms, 201ULL * MINUTE_MS);
        CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 3000) && arg == (uint64_t)(!fails));
        atomic_store(&g_clock_ahead_ms, 0);
        size_t len = get_recipe_error_str(err);
        if (fails) {
            CHECK(len > 0 && strcmp(err, "recipe failed: no disk") == 0);
        } else {
            CHECK(len == 0);
        }
    }

    ravine_linux_recipe_set_test_clock(NULL);
    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    rm_rf(dir);
}

static void test_recipe_fork_race(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "forkrace"));
    char pids_file[PATH_MAX];
    snprintf(pids_file, sizeof pids_file, "%s/pids", dir);

    ravine_linux_recipe_set_test_clock(fake_awake_ms);
    for (int keep_leader = 0; keep_leader <= 1; keep_leader++) {
        (void)unlink(pids_file);
        atomic_store(&g_clock_ahead_ms, 0);
        atomic_store(&g_clock_held_ms, rv_linux_awake_ms());

        char body[PATH_MAX + 128];
        snprintf(body, sizeof body, "exec '%s' --fork-race '%s' %d\n", g_self_exe, dir, keep_leader);
        CHECK(begin_recipe_script(dir, "300", body));

        uint64_t t0 = rv_linux_awake_ms();
        atomic_store(&g_clock_held_ms, 0);
        uint64_t arg = 99;
        CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 4000) && arg == 0);
        uint64_t elapsed_ms = rv_linux_awake_ms() - t0;
        CHECK(elapsed_ms >= 280 && elapsed_ms < (RV_SANITIZED ? 3000u : 2000u));

        char err[4097];
        CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 0.3 seconds, and was stopped.") == 0);

        char *raw = read_entire_file(pids_file, NULL);
        CHECK(raw != NULL);
        pid_t pids[64];
        size_t npids = 0;
        if (raw) {
            char *line = raw;
            while (line && *line && npids < 64) {
                char *nl = strchr(line, '\n');
                if (nl) *nl = '\0';
                int p = atoi(line);
                if (p > 1) {
                    bool dup_pid = false;
                    for (size_t i = 0; i < npids; i++) if (pids[i] == (pid_t)p) dup_pid = true;
                    if (!dup_pid) pids[npids++] = (pid_t)p;
                }
                line = nl ? nl + 1 : NULL;
            }
            free(raw);
        }
        CHECK(npids >= 4);
        pid_t pgid = npids > 0 ? pids[0] : -1;
        CHECK(pgid > 1 && pgid != getpgrp());

        bool group_gone = false;
        for (int tries = 0; tries < 25; tries++) {
            if (kill(-pgid, 0) != 0 && errno == ESRCH) {
                group_gone = true;
                break;
            }
            rv_linux_sleep_ms(10);
        }
        CHECK(group_gone);

        int survivors = 0;
        for (size_t i = 0; i < npids; i++) {
            if (kill(pids[i], 0) == 0) survivors++;
        }
        CHECK(survivors == 0);
        if (pgid > 1 && (!group_gone || survivors > 0)) (void)kill(-pgid, SIGKILL);
    }

    ravine_linux_recipe_set_test_clock(NULL);
    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    rm_rf(dir);
}

static void test_recipe_emfile_starvation(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "starve"));
    char script[PATH_MAX];
    snprintf(script, sizeof script, "%s/sleep.sh", dir);
    CHECK(write_file_mode(script, "#!/bin/sh\nsleep 0.3\n", 0700));

    enum { ROOMS = 10, PIPES = 4 };
    pid_t kids[ROOMS];
    for (int room = 0; room < ROOMS; room++) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            char rbuf[16];
            snprintf(rbuf, sizeof rbuf, "%d", room);
            char *argv[] = { g_self_exe, (char *)"--starve", rbuf, script, NULL };
            execv(g_self_exe, argv);
            _exit(2);
        }
        kids[room] = pid;
    }

    for (int room = 0; room < ROOMS; room++) {
        int st = 0;
        while (waitpid(kids[room], &st, 0) < 0 && errno == EINTR) {}
        bool exited = WIFEXITED(st);
        int code = exited ? WEXITSTATUS(st) : -1;
        bool ok = exited && (code == 0 || (room >= PIPES && code == 1));
        if (!ok) fprintf(stderr, "  starve room=%d: exited=%d code=%d\n", room, (int)exited, code);
        CHECK(ok);
    }
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 11: Preview store UUID, content rules, out-of-process proxy-lock helper
 * -------------------------------------------------------------------------- */

static void test_preview_protocol_and_lifecycle(void) {
    /* Exact RFC 9562 v8 SHA-256 UUID parity with engine/src/appcore/validate.zig! */
    const char *hist = "0000000000000000000000000000abcd";
    uint8_t store[37];
    memset(store, 0, sizeof store);
    CHECK(ravine_host_preview_store((const uint8_t *)hist, strlen(hist), 7, store, 36) == 36);
    CHECK(strcmp((const char *)store, "08566743-0445-81ef-bc95-87b75daf5680") == 0);
    CHECK(ravine_linux_preview_store((const uint8_t *)hist, strlen(hist), 7, store, 35) == 0);

    /* Content filter rules: loopback blocks first, open forwards allow, userinfo block LAST! */
    uint32_t ports[] = { (3000u << 16) | 49152u, (5173u << 16) | 80u, (8443u << 16) | 443u };
    char rules[8192];
    size_t rlen = ravine_linux_preview_content_rules(7, ports, 3, rules, sizeof rules);
    CHECK(rlen > 0);
    CHECK(strstr(rules, "localhost") != NULL);
    CHECK(strstr(rules, "127\\\\.") != NULL);
    CHECK(strstr(rules, "0\\\\.0\\\\.0\\\\.0") != NULL);
    CHECK(strstr(rules, "3000\\\\.c7\\\\.localhost\\\\.?:49152[/?#]") != NULL);
    CHECK(strstr(rules, "^http://5173\\\\.c7\\\\.localhost\\\\.?[/?#]") != NULL);
    CHECK(strstr(rules, "^ws://5173\\\\.c7\\\\.localhost\\\\.?[/?#]") != NULL);
    CHECK(strstr(rules, "^https://8443\\\\.c7\\\\.localhost\\\\.?[/?#]") != NULL);
    CHECK(strstr(rules, "^wss://8443\\\\.c7\\\\.localhost\\\\.?[/?#]") != NULL);
    const char *at_block = strstr(rules, "^[^:]+://[^/?#]*@");
    const char *last_allow = strstr(rules, "wss://8443");
    CHECK(at_block != NULL && last_allow != NULL && at_block > last_allow);

    size_t js_len = 0;
    const char *js = ravine_linux_preview_without_webrtc_js(&js_len);
    CHECK(js != NULL && js_len > 200 && strstr(js, "RTCPeerConnection") != NULL);

    /* Out-of-process helper launch + proxy-lock protocol + group kill + sweep! */
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "preview"));
    setenv("RAVINE_DATA", dir, 1);

    char helper_sh[PATH_MAX], log_file[PATH_MAX], pid_file[PATH_MAX];
    snprintf(helper_sh, sizeof helper_sh, "%s/preview-helper.sh", dir);
    snprintf(log_file, sizeof log_file, "%s/helper.log", dir);
    snprintf(pid_file, sizeof pid_file, "%s/helper.pid", dir);

    char hbody[PATH_MAX * 3];
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 0\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));
    setenv("RAVINE_PREVIEW_BIN", helper_sh, 1);

    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const char *url = "http://3000.c7.localhost:49152/";

    /* Invalid inputs rejected. */
    CHECK(ravine_linux_preview_open(1, 7, (const uint8_t *)"bad-uuid", 8, 9999,
            (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 0,
            (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 9999,
            (const uint8_t *)"not-a-key", 9, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
    /* Without the whole key any program could use the proxy: no key, a digit short, or a digit too many. */
    const char *key_and_one = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0";
    const size_t not_whole[] = { 0, 63, 65 };
    for (size_t i = 0; i < sizeof not_whole / sizeof not_whole[0]; i++) {
        CHECK(ravine_linux_preview_open(1, 7, store, 36, 9999,
                (const uint8_t *)key_and_one, not_whole[i], ports, 2, (const uint8_t *)"api", 3,
                (const uint8_t *)url, strlen(url)) == 0);
        CHECK(ravine_linux_preview_count() == 0);
        ravine_linux_preview_close_all();
    }
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 9999,
            NULL, 0, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 9999,
            (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)"file:///etc/passwd", 18) == 0);
    CHECK(ravine_linux_preview_count() == 0);

    /* Open valid preview -> spawns isolated helper and sends proxy-lock JSON via stdin pipe. */
    CHECK(ravine_host_preview_open(1, 7, store, 36, 49999,
            (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
    CHECK(ravine_linux_preview_count() == 1);
    CHECK(wait_for_file(pid_file, 3000));
    rv_linux_sleep_ms(80);

    /* Reuse with mismatched proxy_port or rotated key must be rejected (parity with macOS H6). */
    const char *other_key = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 50000,
            (const uint8_t *)key, 64, ports, 3, (const uint8_t *)"api", 3,
            (const uint8_t *)"http://5173.c7.localhost/", 25) == 0);
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 49999,
            (const uint8_t *)other_key, 64, ports, 3, (const uint8_t *)"api", 3,
            (const uint8_t *)"http://5173.c7.localhost/", 25) == 0);

    /* Update allowed ports + navigate same preview id, then wait for helper log to flush. */
    ravine_host_preview_allow(1, ports, 3);
    CHECK(ravine_linux_preview_open(1, 7, store, 36, 49999,
            (const uint8_t *)key, 64, ports, 3, (const uint8_t *)"api", 3,
            (const uint8_t *)"http://5173.c7.localhost/", 25) == 1);

    char *hlog = NULL;
    for (int tries = 0; tries < 200; tries++) {
        free(hlog);
        hlog = read_entire_file(log_file, NULL);
        if (hlog && strstr(hlog, "\"op\":\"navigate\"") != NULL) break;
        rv_linux_sleep_ms(10);
    }
    CHECK(hlog != NULL);
    if (hlog) {
        CHECK(strstr(hlog, "\"op\":\"open\"") != NULL);
        CHECK(strstr(hlog, "\"mode\":\"http_connect_only\"") != NULL);
        CHECK(strstr(hlog, "\"failover_allowed\":false") != NULL);
        CHECK(strstr(hlog, "\"disable_link_preview\":true") != NULL);
        CHECK(strstr(hlog, "\"disable_webrtc\":true") != NULL);
        CHECK(strstr(hlog, "\"network_session_proxy\":\"WEBKIT_NETWORK_PROXY_MODE_CUSTOM\"") != NULL);
        /* The helper runs the page: it is told which proxy, and never what the proxy asks for. */
        CHECK(strstr(hlog, "\"host\":\"127.0.0.1\",\"port\":49999") != NULL);
        CHECK(strstr(hlog, key) == NULL && strstr(hlog, "password") == NULL);
        CHECK(strstr(hlog, "\"op\":\"allow\"") != NULL);
        CHECK(strstr(hlog, "\"op\":\"navigate\"") != NULL);
        free(hlog);
    }

    char *pid_txt = read_entire_file(pid_file, NULL);
    pid_t hpid = pid_txt ? (pid_t)atoi(pid_txt) : -1;
    free(pid_txt);
    CHECK(hpid > 1 && kill(hpid, 0) == 0);

    /* Opening a new preview id on the same store replaces the old one cleanly without PREVIEW_CLOSED. */
    drain_events();
    CHECK(ravine_linux_preview_open(2, 7, store, 36, 50000,
            (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
    CHECK(ravine_linux_preview_count() == 1);
    CHECK(kill(hpid, 0) != 0);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    ravine_host_preview_close_all();
    CHECK(ravine_linux_preview_count() == 0);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* User-closed preview (helper exits on its own) pushes RAVINE_LINUX_PREVIEW_CLOSED. */
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 1\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));
    CHECK(ravine_linux_preview_open(9, 7, store, 36, 50001,
            (const uint8_t *)key, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
    uint64_t closed_id = 0;
    CHECK(wait_for_event(RAVINE_LINUX_PREVIEW_CLOSED, &closed_id, 3000) && closed_id == 9);
    CHECK(ravine_linux_preview_count() == 0);

    /* Preview sweep: removes unkept UUID dir, preserves kept UUID dir, leaves non-UUID & symlink untouched. */
    char other_dir[PATH_MAX], keep_dir[PATH_MAX], sym_dir[PATH_MAX], target_dir[PATH_MAX];
    const char *other_uuid = "00000000-0000-8000-8000-000000000001";
    const char *sym_uuid   = "00000000-0000-8000-8000-000000000002";
    snprintf(keep_dir, sizeof keep_dir, "%s/preview-stores/%s", dir, (const char *)store);
    snprintf(other_dir, sizeof other_dir, "%s/preview-stores/%s", dir, other_uuid);
    snprintf(sym_dir, sizeof sym_dir, "%s/preview-stores/%s", dir, sym_uuid);
    snprintf(target_dir, sizeof target_dir, "%s/outside", dir);
    CHECK(mkdir(other_dir, 0700) == 0);
    CHECK(mkdir(target_dir, 0700) == 0);
    char marker[PATH_MAX];
    snprintf(marker, sizeof marker, "%s/keep.txt", target_dir);
    CHECK(write_file_mode(marker, "safe", 0600));
    CHECK(symlink(target_dir, sym_dir) == 0);

    ravine_host_preview_sweep(store, 36);
    CHECK(access(keep_dir, F_OK) == 0);
    CHECK(access(other_dir, F_OK) != 0);
    CHECK(access(marker, F_OK) == 0); /* symlink target never touched! */

    ravine_linux_preview_sweep(NULL, 0);
    CHECK(access(keep_dir, F_OK) != 0);

    unsetenv("RAVINE_PREVIEW_BIN");
    unsetenv("RAVINE_DATA");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 12: Clock, keys, XDG folders, prefs, portal, tray, fonts, engine launch
 * -------------------------------------------------------------------------- */

static uint32_t azerty_key_hook(uint32_t code, void *ctx) {
    (void)ctx;
    switch (code) {
        case 18: return (uint32_t)'&';
        case 19: return 0xE9u; /* é */
        case 20: return (uint32_t)'"';
        case 21: return (uint32_t)'\'';
        default: return 0u;
    }
}

static void test_desktop_host_misc(void) {
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "misc"));
    setenv("XDG_CONFIG_HOME", dir, 1);
    setenv("XDG_STATE_HOME", dir, 1);

    /* Clock */
    int64_t off = -999999;
    int64_t now = ravine_host_clock(&off);
    CHECK(now > 1700000000000000000LL);
    CHECK(off >= -14 * 3600 && off <= 14 * 3600);

    /* Lens key chars + XKB layout hook (MEDIUM 9) */
    ravine_linux_set_key_char_hook(NULL, NULL);
    CHECK(ravine_host_key_char(18) == '1' && ravine_linux_key_char(19) == '2');
    CHECK(ravine_linux_key_char(20) == '3' && ravine_linux_key_char(21) == '4');
    CHECK(ravine_linux_key_char(2) == '1' && ravine_linux_key_char(5) == '4' && ravine_linux_key_char(999) == 0);
    ravine_linux_set_key_char_hook(azerty_key_hook, NULL);
    CHECK(ravine_linux_key_char(18) == '&' && ravine_linux_key_char(19) == 0xE9u);
    CHECK(ravine_linux_key_char(20) == '"' && ravine_linux_key_char(21) == '\'');
    ravine_linux_set_key_char_hook(NULL, NULL);

    /* Folders (DATA, PROGRAMS, RESOURCES with & without RAVINE_RESOURCES) */
    uint8_t fbuf[PATH_MAX];
    setenv("RAVINE_DATA", "/tmp/ravine-custom-data", 1);
    uint64_t flen = ravine_host_folder(RAVINE_HOST_FOLDER_DATA, fbuf, sizeof fbuf);
    CHECK(flen == 23 && memcmp(fbuf, "/tmp/ravine-custom-data", 23) == 0);
    CHECK(ravine_linux_folder(RAVINE_LINUX_FOLDER_DATA, fbuf, 5) == 0);
    unsetenv("RAVINE_DATA");
    flen = ravine_linux_folder(RAVINE_LINUX_FOLDER_PROGRAMS, fbuf, sizeof fbuf);
    CHECK(flen > 0 && ravine_linux_folder(99, fbuf, sizeof fbuf) == 0);
    setenv("RAVINE_RESOURCES", "/tmp/ravine-res", 1);
    flen = ravine_linux_folder(RAVINE_LINUX_FOLDER_RESOURCES, fbuf, sizeof fbuf);
    CHECK(flen == 15 && memcmp(fbuf, "/tmp/ravine-res", 15) == 0);
    unsetenv("RAVINE_RESOURCES");
    flen = ravine_linux_folder(RAVINE_LINUX_FOLDER_RESOURCES, fbuf, sizeof fbuf);
    CHECK(flen > 10 && memcmp(fbuf + flen - 10, "/resources", 10) == 0);

    /* Quit policy persistence */
    ravine_host_keep_quit_choice(2);
    ravine_linux_keep_quit_choice(9); /* invalid ignored */
    CHECK(ravine_host_quit_choice() == 2);
    ravine_linux_keep_quit_choice(0);
    CHECK(ravine_linux_quit_choice() == 0);

    /* Portal appearance apply & tray state bridge (HIGH 7: isolate D-Bus for headless assertion) */
    const char *saved_dbus = getenv("DBUS_SESSION_BUS_ADDRESS");
    char saved_dbus_copy[512] = { 0 };
    if (saved_dbus) snprintf(saved_dbus_copy, sizeof saved_dbus_copy, "%s", saved_dbus);
    unsetenv("DBUS_SESSION_BUS_ADDRESS");

    drain_events();
    ravine_linux_set_appearance(RAVINE_LINUX_LOOK_SYSTEM);
    drain_events();
    ravine_linux_portal_apply(true, true, true);
    uint64_t app_arg = 0;
    CHECK(ravine_linux_poll_event(&app_arg) == RAVINE_LINUX_APPEARANCE);
    CHECK((app_arg & RAVINE_LINUX_DARK) != 0);
    CHECK((app_arg & RAVINE_LINUX_MORE_CONTRAST) != 0);
    CHECK((app_arg & RAVINE_LINUX_LESS_MOTION) != 0);
    CHECK((app_arg >> 8) == RAVINE_LINUX_LOOK_SYSTEM);

    RavineLinuxPortalState ps;
    (void)ravine_linux_portal_refresh(&ps);
    if (!ps.portal_connected) {
        CHECK(ps.dark && ps.more_contrast && ps.less_motion && ps.look == RAVINE_LINUX_LOOK_SYSTEM);
    } else {
        CHECK(ps.look == RAVINE_LINUX_LOOK_SYSTEM);
    }
    if (saved_dbus_copy[0] != '\0') setenv("DBUS_SESSION_BUS_ADDRESS", saved_dbus_copy, 1);

    ravine_host_set_status_item(3, true);
    RavineLinuxTrayState ts;
    ravine_linux_tray_state(&ts);
    CHECK(!ts.registered && ts.connected && ts.waiting_count == 3);
    CHECK(strcmp(ts.status, "NeedsAttention") == 0 && strcmp(ts.tooltip, "Ravine, 3 waiting") == 0);
    ravine_linux_tray_activate();
    CHECK(next_event_is(RAVINE_LINUX_STATUS_ITEM, 0));
    ravine_linux_set_status_item(0, false);
    ravine_linux_tray_state(&ts);
    CHECK(!ts.registered && !ts.connected && strcmp(ts.status, "Passive") == 0 && strcmp(ts.tooltip, "Ravine") == 0);

    /* Fonts directory scan */
    char fonts_dir[PATH_MAX];
    snprintf(fonts_dir, sizeof fonts_dir, "%s/fonts", dir);
    CHECK(mkdir(fonts_dir, 0700) == 0);
    char f1[PATH_MAX], f2[PATH_MAX], f3[PATH_MAX];
    snprintf(f1, sizeof f1, "%s/a.ttf", fonts_dir);
    snprintf(f2, sizeof f2, "%s/b.woff2", fonts_dir);
    snprintf(f3, sizeof f3, "%s/ignore.txt", fonts_dir);
    CHECK(write_file_mode(f1, "x", 0600) && write_file_mode(f2, "x", 0600) && write_file_mode(f3, "x", 0600));
#if !defined(__linux__)
    CHECK(ravine_host_register_fonts((const uint8_t *)fonts_dir, strlen(fonts_dir)) == 2);
#else
    (void)ravine_host_register_fonts((const uint8_t *)fonts_dir, strlen(fonts_dir));
#endif
    CHECK(ravine_linux_register_fonts(NULL, 0) == 0);

    /* Menus: combining mark on line 2 + UTF-8-safe truncation + non-vacuous inspection (LOW 18). */
    uint64_t ids[3] = { 70, 71, 72 };
    char long_menu[320];
    size_t lpos = 0;
    memcpy(long_menu + lpos, "atlas\n\xCC\x81" "foo\n", 12);
    lpos += 12;
    for (int i = 0; i < 80; i++) { /* 160 bytes of 2-byte 'é' -> must truncate cleanly on UTF-8 boundary */
        long_menu[lpos++] = (char)0xC3;
        long_menu[lpos++] = (char)0xA9;
    }
    ravine_host_set_menus(ids, 3, (const uint8_t *)long_menu, lpos, RAVINE_HOST_CAN_INSPECT | RAVINE_HOST_QUIT_STOPS);
    RavineLinuxMenuItem got_menus[4];
    uint32_t got_state = 0;
    CHECK(ravine_linux_get_menus(got_menus, 4, &got_state) == 3);
    CHECK(got_state == (RAVINE_HOST_CAN_INSPECT | RAVINE_HOST_QUIT_STOPS));
    CHECK(got_menus[0].id == 70 && strcmp(got_menus[0].name, "atlas") == 0);
    CHECK(got_menus[1].id == 71 && strcmp(got_menus[1].name, "\xCC\x81" "foo") == 0);
    CHECK(got_menus[2].id == 72 && strlen(got_menus[2].name) == 126);
    CHECK(is_valid_utf8_bytes((const uint8_t *)got_menus[2].name, strlen(got_menus[2].name)));
    ravine_linux_set_menus(NULL, 0, NULL, 0, 0);
    CHECK(ravine_linux_get_menus(got_menus, 4, &got_state) == 0 && got_state == 0);

    /* Configure deck + geometry + NaN/Inf sanitization in SIGUSR1 JSON dump (MEDIUM 14 & LOW 18). */
    CHECK(ravine_host_configure_deck(0) == 0);
    CHECK(ravine_host_configure_deck(77) == 1);
    ravine_linux_set_window_geometry(77, true, NAN, INFINITY, -12.5f, 460.0f);
    char deck_trace[PATH_MAX];
    snprintf(deck_trace, sizeof deck_trace, "%s/deck.jsonl", dir);
    rv_linux_sleep_ms(1050);
    setenv("RAVINE_TRACE", "full", 1);
    setenv("RAVINE_TRACE_FILE", deck_trace, 1);
    rv_trace_reset_for_test();
    trigger_sigusr1();
    char *djson = read_entire_file(deck_trace, NULL);
    CHECK(djson != NULL && strstr(djson, "\"deck\":{\"frame\":[0.0,0.0,-12.5,460.0],\"visible\":true}") != NULL);
    free(djson);
    ravine_linux_note_window_closed(77);
    unsetenv("RAVINE_TRACE");
    unsetenv("RAVINE_TRACE_FILE");
    rv_trace_reset_for_test();

    /* Engine launcher resolve request JSON & invalid UTF-8 replacement (MEDIUM 14). */
    char req_json[4096];
    size_t rlen = ravine_linux_launcher_resolve_request(
        "/tmp/data\"dir", "/usr/bin", "/tmp/engine.log", false, req_json, sizeof req_json);
    CHECK(rlen > 0 && strstr(req_json, "\"data_dir\":\"/tmp/data\\\"dir\"") != NULL);
    CHECK(strstr(req_json, "\"keychain_in_memory\":false") != NULL);
    char jbuf[64];
    size_t jpos = 0;
    const char bad_utf8[5] = { 'a', (char)0xFF, (char)0xC3, (char)0xA9, 'b' };
    CHECK(rv_linux_json_append_str(jbuf, sizeof jbuf, &jpos, bad_utf8, sizeof bad_utf8));
    CHECK(is_valid_utf8_bytes((const uint8_t *)jbuf, jpos));
    CHECK(strcmp(jbuf, "\"a\xEF\xBF\xBD\xC3\xA9" "b\"") == 0);

    setenv("RAVINE_NO_AUTOSTART_ENGINE", "1", 1);
    CHECK(ravine_host_start_engine((const uint8_t *)dir, strlen(dir)) == 0);
    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");

#ifdef RAVINE_LINUX_WITH_CLIENT
    /* [HIGH 6 & LOW 18] Verify RAVINE_LINUX_WITH_CLIENT balanced JSON plan + log_path extraction. */
    g_mock_lock_free = true;
    g_mock_spawn_calls = 0;
    g_mock_plan_json =
        "{\"v\":10,\"meta\":{\"brace\":\"}\"},\"plan\":{\"executable\":\"/opt/ravine-engine\","
        "\"arguments\":[\"--data\",\"/tmp/d\"],\"uses_helper\":false,\"log_path\":\"/var/log/ravine.log\"}}";
    CHECK(ravine_linux_start_engine((const uint8_t *)dir, strlen(dir)) == 1);
    CHECK(g_mock_spawn_calls == 1 && !g_mock_spawn_log_null && strcmp(g_mock_spawn_log, "/var/log/ravine.log") == 0);
    CHECK(strstr(g_mock_spawn_plan, "\"executable\":\"/opt/ravine-engine\"") != NULL);
    CHECK(strstr(g_mock_spawn_plan, "\"meta\"") == NULL);

    g_mock_plan_json =
        "{\"v\":10,\"plan\":{\"executable\":\"/opt/ravine-engine\",\"arguments\":[],\"log_path\":null}}";
    CHECK(ravine_linux_start_engine((const uint8_t *)dir, strlen(dir)) == 1);
    CHECK(g_mock_spawn_calls == 2 && g_mock_spawn_log_null);

    g_mock_plan_json = "{\"v\":10,\"plan\":null}";
    CHECK(ravine_linux_start_engine((const uint8_t *)dir, strlen(dir)) == 0 && g_mock_spawn_calls == 2);
#else
    char eng_data[PATH_MAX], fake_eng[PATH_MAX], eng_marker[PATH_MAX];
    snprintf(eng_data, sizeof eng_data, "%s/engine-data", dir);
    snprintf(fake_eng, sizeof fake_eng, "%s/fake-engine.sh", dir);
    snprintf(eng_marker, sizeof eng_marker, "%s/started", dir);
    CHECK(mkdir(eng_data, 0700) == 0);
    char ebody[PATH_MAX * 2];
    snprintf(ebody, sizeof ebody,
        "#!/bin/sh\necho \"$*\" > '%s.tmp' && mv -f '%s.tmp' '%s'\necho 'err-line' >&2\nexit 0\n",
        eng_marker, eng_marker, eng_marker);
    CHECK(write_file_mode(fake_eng, ebody, 0700));
    setenv("RAVINE_ENGINE_BIN", fake_eng, 1);

    /* While data_dir is locked exclusively, start_engine returns 0. */
    int lfd = open(eng_data, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(lfd >= 0 && flock(lfd, LOCK_EX | LOCK_NB) == 0);
    CHECK(ravine_linux_start_engine((const uint8_t *)eng_data, strlen(eng_data)) == 0);
    close(lfd);

    /* Sibling prefix log dir (<data>-state/ravine/engine.log) is NOT inside <data> and IS written! */
    char sibling_state[PATH_MAX], sibling_log[PATH_MAX];
    snprintf(sibling_state, sizeof sibling_state, "%s-state", eng_data);
    snprintf(sibling_log, sizeof sibling_log, "%s/ravine/engine.log", sibling_state);
    setenv("XDG_STATE_HOME", sibling_state, 1);

    /* Helper + base disk present -> helper flags included in argv (HIGH 6). */
    char fake_helper[PATH_MAX], base_dir[PATH_MAX], base_disk[PATH_MAX];
    snprintf(fake_helper, sizeof fake_helper, "%s/ravine-helper", dir);
    snprintf(base_dir, sizeof base_dir, "%s/base", eng_data);
    snprintf(base_disk, sizeof base_disk, "%s/disk.raw", base_dir);
    CHECK(write_file_mode(fake_helper, "#!/bin/sh\nexit 0\n", 0700));
    CHECK(mkdir(base_dir, 0700) == 0 && write_file_mode(base_disk, "img", 0600));

    CHECK(ravine_linux_start_engine((const uint8_t *)eng_data, strlen(eng_data)) == 1);
    CHECK(wait_for_file(eng_marker, 3000));
    char *mtxt = read_entire_file(eng_marker, NULL);
    CHECK(mtxt != NULL && strstr(mtxt, "--managed-by-app") != NULL);
    CHECK(mtxt != NULL && strstr(mtxt, "--driver helper --helper") != NULL);
    CHECK(mtxt != NULL && strstr(mtxt, "--base-disk") != NULL);
    free(mtxt);
    CHECK(wait_for_file(sibling_log, 3000));
    rm_rf(sibling_state);
    unsetenv("RAVINE_ENGINE_BIN");
#endif

    unsetenv("XDG_CONFIG_HOME");
    unsetenv("XDG_STATE_HOME");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 13: open_events() (run last so it owns the wake descriptor from then on)
 * -------------------------------------------------------------------------- */

static void test_audit_regressions(void) {
    /* [HIGH 3 & LOW 16] Signed overflow on INT32_MIN cursor movement & control-char rejection. */
    const uint64_t shost = 909;
    ravine_linux_secret_show(shost, 0, 0, 200, 28, true);
    CHECK(ravine_linux_secret_insert(shost, (const uint8_t *)"abc", 3));
    CHECK(ravine_linux_secret_move_cursor(shost, INT32_MIN));
    CHECK(ravine_linux_secret_cursor_glyph(shost) == 0);
    CHECK(ravine_linux_secret_move_cursor(shost, INT32_MAX));
    CHECK(ravine_linux_secret_cursor_glyph(shost) == 3);
    CHECK(!ravine_linux_secret_insert(shost, (const uint8_t *)"\x01", 1));
    CHECK(!ravine_linux_secret_insert(shost, (const uint8_t *)"\x1B", 1));
    CHECK(!ravine_linux_secret_insert(shost, (const uint8_t *)"\x7F", 1));
    CHECK(ravine_linux_secret_insert(shost, (const uint8_t *)"\t", 1));
    ravine_linux_secret_hide(shost);

    /* [LOW 17] text_pane find_next UTF-8 codepoint boundary check. */
    ravine_linux_text_pane_show(shost, 0, 0, 200, 200, (const uint8_t *)"a\xC3\xA9" "b", 4, false, false);
    size_t fs = 0, fe = 0;
    CHECK(!ravine_linux_text_pane_find_next(shost, (const uint8_t *)"\xA9", 1, false, &fs, &fe));
    CHECK(ravine_linux_text_pane_find_next(shost, (const uint8_t *)"\xC3\xA9", 2, false, &fs, &fe) && fs == 1 && fe == 3);
    ravine_linux_text_pane_hide(shost);

    /* [HIGH 8] Pending quits incremented on RAVINE_LINUX_QUIT enqueue and cleared by answer_quit. */
    drain_events();
    CHECK(ravine_linux_answer_quit(true) == 0);
    CHECK(ravine_linux_push_event(RAVINE_LINUX_QUIT, 1));
    CHECK(ravine_linux_answer_quit(true) == 1);
    CHECK(ravine_linux_answer_quit(true) == 0);
    drain_events();
    for (uint32_t i = 0; i < 256; i++) {
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PREVIEW_CLOSED, i));
    }
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_QUIT, 1));
    CHECK(ravine_linux_answer_quit(true) == 0);
    drain_events();

    /* [CRITICAL 1 & 2] Preview URL/port allowlist, mismatched computer/store reuse, and active-store sweep protection. */
    char dir[PATH_MAX];
    CHECK(make_temp_dir(dir, "audit"));
    setenv("RAVINE_DATA", dir, 1);

    char helper_sh[PATH_MAX], log_file[PATH_MAX], pid_file[PATH_MAX];
    snprintf(helper_sh, sizeof helper_sh, "%s/preview-helper.sh", dir);
    snprintf(log_file, sizeof log_file, "%s/helper.log", dir);
    snprintf(pid_file, sizeof pid_file, "%s/helper.pid", dir);
    char hbody[PATH_MAX * 3];
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 0\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));
    setenv("RAVINE_PREVIEW_BIN", helper_sh, 1);

    const uint8_t store[] = "08566743-0445-81ef-bc95-87b75daf5680";
    const uint8_t other_store[] = "00000000-0000-8000-8000-000000000007";
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    uint32_t ports[] = { (3000u << 16) | 49152u, (5173u << 16) | 80u };

    static const char *const BAD_PREVIEW_URLS[] = {
        "http://3000.c2.localhost:49152/",
        "http://3000.c7.localhost:631/",
        "http://5173.c7.localhost:49152/",
        "https://3000.c7.localhost/",
        "http://u:p@3000.c7.localhost:49152/",
        "http://@3000.c7.localhost:49152/",
        "http://evil.example\\.3000.c7.localhost:49152/",
        "http://03000.c7.localhost:49152/",
        "http://localhost:3000/",
        "http://3000.c7.localhost:49152/a b",
        "http://3000.c7.localhost:0/"
    };
    for (size_t i = 0; i < sizeof BAD_PREVIEW_URLS / sizeof *BAD_PREVIEW_URLS; i++) {
        CHECK(ravine_linux_preview_open(50, 7, store, 36, 49999,
              (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3,
              (const uint8_t *)BAD_PREVIEW_URLS[i], strlen(BAD_PREVIEW_URLS[i])) == 0);
    }
    /* Zero guest/host port entries rejected from rules. */
    uint32_t zero_ports[] = { (0u << 16) | 49152u, (3000u << 16) | 0u };
    char rules[2048];
    CHECK(ravine_linux_preview_content_rules(7, zero_ports, 2, rules, sizeof rules) > 0);
    CHECK(strstr(rules, "ignore-previous-rules") == NULL);

    /* Open valid preview on computer 7, verify mismatched computer/store reuse is rejected. */
    const char *good_url = "http://3000.c7.localhost:49152/";
    CHECK(ravine_linux_preview_open(51, 7, store, 36, 49999,
          (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3,
          (const uint8_t *)good_url, strlen(good_url)) == 1);
    CHECK(ravine_linux_preview_open(51, 8, store, 36, 49999,
          (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3,
          (const uint8_t *)"http://3000.c8.localhost:49152/", 31) == 0);
    CHECK(ravine_linux_preview_open(51, 7, other_store, 36, 49999,
          (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3,
          (const uint8_t *)good_url, strlen(good_url)) == 0);

    /* [CRITICAL 2] Sweep while preview 51 is active must NOT delete its store directory. */
    char active_store_dir[PATH_MAX];
    snprintf(active_store_dir, sizeof active_store_dir, "%s/preview-stores/%s", dir, (const char *)store);
    ravine_linux_preview_sweep(NULL, 0);
    CHECK(access(active_store_dir, F_OK) == 0);

    /* Verify "ports" and "subframe_schemes" in open payload. */
    char *hlog = NULL;
    for (int tries = 0; tries < 100; tries++) {
        free(hlog);
        hlog = read_entire_file(log_file, NULL);
        if (hlog && strstr(hlog, "\"op\":\"open\"") != NULL) break;
        rv_linux_sleep_ms(10);
    }
    CHECK(hlog != NULL && strstr(hlog, "\"ports\":[[3000,49152],[5173,80]]") != NULL);
    CHECK(hlog != NULL && strstr(hlog, "\"subframe_schemes\":[\"http\",\"https\",\"about\",\"data\",\"blob\"]") != NULL);
    free(hlog);
    ravine_linux_preview_close(51);

    /* [HIGH 5] Stalled/full-pipe preview helper must NEVER block allow/close teardown! */
    char stall_sh[PATH_MAX], stall_pid[PATH_MAX];
    snprintf(stall_sh, sizeof stall_sh, "%s/preview-stall.sh", dir);
    snprintf(stall_pid, sizeof stall_pid, "%s/stall.pid", dir);
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 2\n", g_self_exe, log_file, stall_pid);
    CHECK(write_file_mode(stall_sh, hbody, 0700));
    setenv("RAVINE_PREVIEW_BIN", stall_sh, 1);
    CHECK(ravine_linux_preview_open(52, 7, store, 36, 49999,
          (const uint8_t *)key, 64, ports, 2, (const uint8_t *)"api", 3,
          (const uint8_t *)good_url, strlen(good_url)) == 1);
    CHECK(wait_for_file(stall_pid, 3000));
    /* Flood control pipe with large allow updates until kernel pipe buffer fills. */
    uint32_t many_ports[32];
    for (uint32_t i = 0; i < 32; i++) many_ports[i] = ((3000u + i) << 16) | (49152u + i);
    for (int i = 0; i < 8; i++) ravine_linux_preview_allow(52, many_ports, 32);
    uint64_t t_close = rv_linux_awake_ms();
    ravine_linux_preview_close(52);
    CHECK(rv_linux_awake_ms() - t_close < 1500);
    CHECK(ravine_linux_preview_count() == 0);

    /* [HIGH 4] FD_CLOEXEC cleared on stdio even when parent closed stdin/stdout before fork. */
    char stdio_sh[PATH_MAX];
    snprintf(stdio_sh, sizeof stdio_sh, "%s/stdio-test.sh", dir);
    CHECK(write_file_mode(stdio_sh, "#!/bin/sh\nprintf 'stdio-ok-check'\nexit 1\n", 0700));
    pid_t cpid = fork();
    CHECK(cpid >= 0);
    if (cpid == 0) {
        char *cargv[] = { g_self_exe, (char *)"--cloexec-stdio", stdio_sh, NULL };
        execv(g_self_exe, cargv);
        _exit(2);
    }
    int cst = 0;
    while (waitpid(cpid, &cst, 0) < 0 && errno == EINTR) {}
    CHECK(WIFEXITED(cst) && WEXITSTATUS(cst) == 0);

    /* [MEDIUM 12] Final output written right on SIGTERM is drained into timed_out_text.
     * Use begin_recipe_script + test clock so trap is guaranteed installed before SIGTERM fires. */
    atomic_store(&g_clock_ahead_ms, 0);
    atomic_store(&g_clock_held_ms, 0);
    ravine_linux_recipe_set_test_clock(fake_awake_ms);
    CHECK(begin_recipe_script(dir, "10000",
        "trap 'echo term-final-line; exit 0' TERM\ntouch begun\nwhile :; do sleep 8 & wait; done\n"));
    atomic_store(&g_clock_ahead_ms, 10500ULL);
    uint64_t term_arg = 99;
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &term_arg, 5000) && term_arg == 0);
    char term_err[4097];
    CHECK(get_recipe_error_str(term_err) > 0 && strstr(term_err, "term-final-line") != NULL);
    atomic_store(&g_clock_ahead_ms, 0);
    ravine_linux_recipe_set_test_clock(NULL);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");

#ifndef RAVINE_LINUX_WITH_CLIENT
    /* [HIGH 6] Standalone start_engine must NOT leak unrelated parent env vars or accept .. log inside data_dir. */
    char eng_data[PATH_MAX], fake_eng[PATH_MAX], env_dump[PATH_MAX];
    snprintf(eng_data, sizeof eng_data, "%s/eng-data", dir);
    snprintf(fake_eng, sizeof fake_eng, "%s/fake-eng-env.sh", dir);
    snprintf(env_dump, sizeof env_dump, "%s/env.txt", dir);
    CHECK(mkdir(eng_data, 0700) == 0);
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nenv > '%s.tmp' && mv -f '%s.tmp' '%s'\necho 'err-inside' >&2\nexit 0\n",
        env_dump, env_dump, env_dump);
    CHECK(write_file_mode(fake_eng, hbody, 0700));
    setenv("RAVINE_ENGINE_BIN", fake_eng, 1);
    setenv("RAVINE_SECRET_CANARY", "do_not_leak_this", 1);
    /* An engine started before counts as live from here, so that this one starts while it still ends. */
    ravine_linux_engine_answered();
    /* Try .. path traversal putting XDG_STATE_HOME/ravine/engine.log inside eng_data -> must be refused! */
    char inside_state[PATH_MAX], forbidden_log[PATH_MAX];
    snprintf(inside_state, sizeof inside_state, "%s/../eng-data", eng_data);
    snprintf(forbidden_log, sizeof forbidden_log, "%s/ravine/engine.log", eng_data);
    setenv("XDG_STATE_HOME", inside_state, 1);
    CHECK(ravine_linux_start_engine((const uint8_t *)eng_data, strlen(eng_data)) == 1);
    CHECK(wait_for_file(env_dump, 3000));
    char *edump = read_entire_file(env_dump, NULL);
    CHECK(edump != NULL && strstr(edump, "RAVINE_SECRET_CANARY") == NULL);
    CHECK(edump != NULL && strstr(edump, "RAVINE_DATA=") == NULL);
    free(edump);
    CHECK(access(forbidden_log, F_OK) != 0);

    /* Uncreated nested data_dir with .. traversal in XDG_STATE_HOME must still detect containment
     * (regression test for double-slash after .. pop in resolve_canonical_path). */
    char fresh_data[PATH_MAX], fresh_state[PATH_MAX], fresh_forbidden_log[PATH_MAX];
    char fresh_env_dump[PATH_MAX], fresh_fake_eng[PATH_MAX];
    snprintf(fresh_data, sizeof fresh_data, "%s/sub/fresh-data", dir);
    snprintf(fresh_state, sizeof fresh_state, "%s/sub/missing/../fresh-data", dir);
    snprintf(fresh_forbidden_log, sizeof fresh_forbidden_log, "%s/ravine/engine.log", fresh_data);
    snprintf(fresh_env_dump, sizeof fresh_env_dump, "%s/fresh-env.txt", dir);
    snprintf(fresh_fake_eng, sizeof fresh_fake_eng, "%s/fake-eng-fresh.sh", dir);
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\necho 'fresh-ok' > '%s.tmp' && mv -f '%s.tmp' '%s'\necho 'err-fresh' >&2\nexit 0\n",
        fresh_env_dump, fresh_env_dump, fresh_env_dump);
    CHECK(write_file_mode(fresh_fake_eng, hbody, 0700));
    setenv("RAVINE_ENGINE_BIN", fresh_fake_eng, 1);
    setenv("XDG_STATE_HOME", fresh_state, 1);
    ravine_linux_engine_answered();
    CHECK(ravine_linux_start_engine((const uint8_t *)fresh_data, strlen(fresh_data)) == 1);
    CHECK(wait_for_file(fresh_env_dump, 3000));
    CHECK(access(fresh_forbidden_log, F_OK) != 0);

    unsetenv("XDG_STATE_HOME");
    unsetenv("RAVINE_SECRET_CANARY");
    unsetenv("RAVINE_ENGINE_BIN");
#endif
    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_PREVIEW_BIN");
    unsetenv("RAVINE_DATA");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 14: every entry point and constant of ravine_mac.h has its counterparts here
 * -------------------------------------------------------------------------- */

typedef void (*AnyFn)(void);

typedef struct {
    const char *name;
    AnyFn       linux_fn;
    AnyFn       host_fn;
} AbiEntry;

/* The entry points of ui-blood/mac/ravine_mac.h, in that file's order. Naming both functions here is
 * what makes the link fail when one of them is declared and not defined. */
#define ABI(name) { #name, (AnyFn)ravine_linux_##name, (AnyFn)ravine_host_##name }
static const AbiEntry ABI_TABLE[] = {
    ABI(poll_event), ABI(open_events), ABI(register_fonts), ABI(register_materials),
    ABI(configure_main_window), ABI(install_menus), ABI(set_menus), ABI(set_appearance),
    ABI(answer_quit), ABI(set_status_item), ABI(configure_deck),
    ABI(secret_show), ABI(secret_focus), ABI(secret_resign), ABI(secret_hide), ABI(secret_take),
    ABI(text_pane_show), ABI(text_pane_show_styled), ABI(text_pane_hide),
    ABI(preview_open), ABI(preview_allow), ABI(preview_close), ABI(preview_close_all),
    ABI(preview_sweep), ABI(preview_store),
    ABI(clock), ABI(utc_offset_at), ABI(key_char), ABI(folder), ABI(quit_choice), ABI(keep_quit_choice),
    ABI(history_height), ABI(set_history_height),
    ABI(start_engine), ABI(engine_answered), ABI(stop_unconnected_engine),
    ABI(run_recipe), ABI(recipe_is_running), ABI(stop_recipe), ABI(recipe_error),
    ABI(text_check), ABI(hosts_infer_name), ABI(version_info),
    ABI(extension_files_check), ABI(extension_refusal_about),
    ABI(trace_mask), ABI(trace_event), ABI(trace_state)
};
#undef ABI

enum { ABI_COUNT = sizeof ABI_TABLE / sizeof *ABI_TABLE };

typedef struct {
    char name[64];
    char text[640];
} Proto;

static bool is_ident_char(char c) {
    return isalnum((unsigned char)c) || c == '_';
}

/* The file next to this one at `relative`, with its comments blanked so that nothing in one reads
 * as code. NULL where it cannot be read. */
static char *read_header_code(const char *relative) {
    char path[PATH_MAX];
    const char *slash = strrchr(__FILE__, '/');
    if (slash) snprintf(path, sizeof path, "%.*s/%s", (int)(slash - __FILE__), __FILE__, relative);
    else snprintf(path, sizeof path, "%s", relative);
    size_t len = 0;
    char *src = read_entire_file(path, &len);
    if (!src) return NULL;
    size_t i = 0;
    while (i < len) {
        if (src[i] == '/' && i + 1 < len && src[i + 1] == '/') {
            while (i < len && src[i] != '\n') src[i++] = ' ';
        } else if (src[i] == '/' && i + 1 < len && src[i + 1] == '*') {
            size_t end = i + 2;
            while (end + 1 < len && !(src[end] == '*' && src[end + 1] == '/')) end++;
            end = end + 1 < len ? end + 2 : len;
            for (; i < end; i++) {
                if (src[i] != '\n') src[i] = ' ';
            }
        } else {
            i++;
        }
    }
    return src;
}

/* The prototypes of `code` whose names start with `prefix`, each as "<type> @<name>(<parameters>)"
 * with its white space folded, so that two headers laid out differently compare equal. Returns how
 * many there are, which is more than `cap` when `out` could not hold them. */
static size_t collect_protos(const char *code, const char *prefix, Proto *out, size_t cap) {
    size_t plen = strlen(prefix);
    size_t count = 0;
    for (const char *at = strstr(code, prefix); at != NULL; at = strstr(at + plen, prefix)) {
        if (at > code && is_ident_char(at[-1])) continue;
        const char *name_end = at + plen;
        while (is_ident_char(*name_end)) name_end++;
        const char *open = name_end;
        while (*open == ' ' || *open == '\t') open++;
        const char *end = strchr(open, ';');
        if (*open != '(' || name_end == at + plen || !end) continue;
        const char *start = at;
        while (start > code && start[-1] != '\n' && start[-1] != ';' && start[-1] != '}') start--;
        if (count++ >= cap) continue;

        Proto *p = &out[count - 1u];
        snprintf(p->name, sizeof p->name, "%.*s", (int)(name_end - (at + plen)), at + plen);
        size_t n = 0;
        bool gap = false;
        for (const char *c = start; c < end && n + 2u < sizeof p->text; c++) {
            char ch = *c;
            if (c == at) {
                ch = '@';
                c += plen - 1u;
            }
            if (isspace((unsigned char)ch)) {
                gap = n > 0;
                continue;
            }
            if (gap && p->text[n - 1u] != '(' && ch != ')') p->text[n++] = ' ';
            gap = false;
            p->text[n++] = ch;
        }
        p->text[n] = '\0';
    }
    return count;
}

static const Proto *find_proto(const Proto *list, size_t count, const char *name) {
    for (size_t i = 0; i < count; i++) {
        if (strcmp(list[i].name, name) == 0) return &list[i];
    }
    return NULL;
}

/* Where `code` names `token` as a whole word, or NULL. */
static const char *find_token(const char *code, const char *token) {
    size_t tlen = strlen(token);
    for (const char *at = strstr(code, token); at != NULL; at = strstr(at + tlen, token)) {
        if ((at == code || !is_ident_char(at[-1])) && !is_ident_char(at[tlen])) return at;
    }
    return NULL;
}

typedef struct {
    char name[64];
    long value;
} Constant;

/* The enumerators of `code` whose names start with `prefix`, each without that prefix and with the
 * number it stands for: the one written after it, or one more than the enumerator before it. One
 * that is given anything but a plain number is left out, with those that count on from it. Returns
 * how many there are, which is more than `cap` when `out` could not hold them. */
static size_t collect_constants(const char *code, const char *prefix, Constant *out, size_t cap) {
    size_t plen = strlen(prefix);
    size_t count = 0;
    for (const char *e = find_token(code, "enum"); e != NULL; e = find_token(e + 4, "enum")) {
        const char *c = strchr(e, '{');
        const char *close = c ? strchr(c, '}') : NULL;
        if (!close) break;
        long next = 0;
        bool have = true;
        for (c++; c < close;) {
            while (c < close && !is_ident_char(*c)) c++;
            const char *name = c;
            while (c < close && is_ident_char(*c)) c++;
            if (c == name) break;
            size_t nlen = (size_t)(c - name);
            while (c < close && isspace((unsigned char)*c)) c++;
            if (c < close && *c == '=') {
                c++;
                char *after = NULL;
                long given = strtol(c, &after, 0);
                while (after < close && isspace((unsigned char)*after)) after++;
                have = after > c && (after == close || *after == ',');
                if (have) next = given;
            }
            const char *comma = memchr(c, ',', (size_t)(close - c));
            c = comma ? comma + 1 : close;
            if (have && nlen > plen && strncmp(name, prefix, plen) == 0) {
                if (count < cap) {
                    snprintf(out[count].name, sizeof out[count].name, "%.*s", (int)(nlen - plen), name + plen);
                    out[count].value = next;
                }
                count++;
            }
            next++;
        }
    }
    return count;
}

/* The number of the constant `name` in `list`, or -1 where it is not there. */
static long constant_value(const Constant *list, size_t count, const char *name) {
    for (size_t i = 0; i < count; i++) {
        if (strcmp(list[i].name, name) == 0) return list[i].value;
    }
    return -1;
}

static void test_abi_full_parity(void) {
    CHECK(ABI_COUNT == 48);
    bool all_there = true;
    for (size_t i = 0; i < ABI_COUNT; i++) {
        if (!ABI_TABLE[i].linux_fn || !ABI_TABLE[i].host_fn || ABI_TABLE[i].linux_fn == ABI_TABLE[i].host_fn) {
            all_there = false;
        }
        for (size_t k = 0; k < i; k++) {
            if (strcmp(ABI_TABLE[i].name, ABI_TABLE[k].name) == 0) all_there = false;
        }
    }
    CHECK(all_there);

    CHECK(RAVINE_HOST_WILL_SLEEP == 11 && RAVINE_HOST_DID_WAKE == 12 && RAVINE_HOST_BECAME_ACTIVE == 13);
    CHECK(RAVINE_LINUX_WILL_SLEEP == 11 && RAVINE_LINUX_DID_WAKE == 12 && RAVINE_LINUX_BECAME_ACTIVE == 13);
    CHECK(RAVINE_MAC_WILL_SLEEP == 11 && RAVINE_MAC_DID_WAKE == 12 && RAVINE_MAC_BECAME_ACTIVE == 13);
    CHECK(RAVINE_HOST_PANE_WRAP == 0 && RAVINE_HOST_PANE_MONO == 1 && RAVINE_HOST_PANE_JSON == 2);
    CHECK(RAVINE_LINUX_PANE_WRAP == 0 && RAVINE_LINUX_PANE_MONO == 1 && RAVINE_LINUX_PANE_JSON == 2);

    /* The two headers themselves: the same prototypes, parameter names included, and the same numbers. */
    char *mac = read_header_code("../mac/ravine_mac.h");
    char *lin = read_header_code("ravine_linux.h");
    CHECK(mac != NULL && lin != NULL);
    enum { MOST = 192 };
    Proto *protos = calloc(3u * MOST, sizeof *protos);
    CHECK(protos != NULL);
    if (mac && lin && protos) {
        /* What follows is Objective-C's alone and is no part of what Blood binds. */
        char *objc = strstr(mac, "#ifdef __OBJC__");
        if (objc) *objc = '\0';

        Proto *mac_protos = protos, *linux_protos = protos + MOST, *host_protos = protos + 2 * MOST;
        size_t mac_count = collect_protos(mac, "ravine_mac_", mac_protos, MOST);
        size_t linux_count = collect_protos(lin, "ravine_linux_", linux_protos, MOST);
        size_t host_count = collect_protos(lin, "ravine_host_", host_protos, MOST);
        CHECK(mac_count == ABI_COUNT && host_count == ABI_COUNT);
        CHECK(linux_count >= ABI_COUNT && linux_count <= MOST);

        size_t same = 0;
        for (size_t i = 0; i < mac_count && i < MOST; i++) {
            const Proto *want = &mac_protos[i];
            const Proto *as_linux = find_proto(linux_protos, linux_count < MOST ? linux_count : MOST, want->name);
            const Proto *as_host = find_proto(host_protos, host_count < MOST ? host_count : MOST, want->name);
            bool listed = false;
            for (size_t k = 0; k < ABI_COUNT; k++) {
                if (strcmp(ABI_TABLE[k].name, want->name) == 0) listed = true;
            }
            if (listed && as_linux && as_host &&
                strcmp(as_linux->text, want->text) == 0 && strcmp(as_host->text, want->text) == 0) {
                same++;
            } else {
                fprintf(stderr, "  ravine_mac_%s has no exact counterpart:\n    mac   %s\n    linux %s\n    host  %s\n",
                        want->name, want->text, as_linux ? as_linux->text : "(none)", as_host ? as_host->text : "(none)");
            }
        }
        CHECK(same == ABI_COUNT);

        enum { MOST_CONSTANTS = 128 };
        static Constant mac_constants[MOST_CONSTANTS], host_constants[MOST_CONSTANTS];
        size_t mac_n = collect_constants(mac, "RAVINE_MAC_", mac_constants, MOST_CONSTANTS);
        size_t host_n = collect_constants(lin, "RAVINE_HOST_", host_constants, MOST_CONSTANTS);
        CHECK(mac_n >= 39 && mac_n <= MOST_CONSTANTS && host_n >= mac_n && host_n <= MOST_CONSTANTS);
        size_t matching = 0;
        for (size_t i = 0; i < mac_n && i < MOST_CONSTANTS; i++) {
            char linux_name[96];
            snprintf(linux_name, sizeof linux_name, "RAVINE_LINUX_%s", mac_constants[i].name);
            if (constant_value(host_constants, host_n < MOST_CONSTANTS ? host_n : MOST_CONSTANTS, mac_constants[i].name) ==
                    mac_constants[i].value && find_token(lin, linux_name) != NULL) {
                matching++;
            } else {
                fprintf(stderr, "  RAVINE_MAC_%s = %ld has no counterpart\n", mac_constants[i].name, mac_constants[i].value);
            }
        }
        CHECK(matching == mac_n);

        /* The event tags, by number, and the names Blood's Mac bindings know them by. */
        static const char *const EVENT_TAGS[] = {
            "NONE", "APPEARANCE", "REOPEN", "QUIT", "STATUS_ITEM", "SECRET_KEY", "SECRET_FOCUS",
            "SECRET_LINES", "PANE_KEY", "PREVIEW_CLOSED", "RECIPE_DONE", "WILL_SLEEP", "DID_WAKE",
            "BECAME_ACTIVE"
        };
        bool tags_ok = true;
        for (size_t i = 0; i < sizeof EVENT_TAGS / sizeof *EVENT_TAGS; i++) {
            char mac_name[64];
            snprintf(mac_name, sizeof mac_name, "RAVINE_MAC_%s", EVENT_TAGS[i]);
            if (constant_value(mac_constants, mac_n < MOST_CONSTANTS ? mac_n : MOST_CONSTANTS, EVENT_TAGS[i]) != (long)i ||
                constant_value(host_constants, host_n < MOST_CONSTANTS ? host_n : MOST_CONSTANTS, EVENT_TAGS[i]) != (long)i ||
                find_token(lin, mac_name) == NULL) {
                tags_ok = false;
            }
        }
        CHECK(tags_ok);
    }
    free(protos);
    free(mac);
    free(lin);
}

/* --------------------------------------------------------------------------
 * Test 15: sleep, wake and activation events
 * -------------------------------------------------------------------------- */

static _Atomic int g_race_go = 0;

static void *lifecycle_storm(void *arg) {
    uint32_t odd = (uint32_t)(uintptr_t)arg;
    while (!atomic_load(&g_race_go)) sched_yield();
    for (uint32_t i = 0; i < 3000; i++) {
        ravine_linux_note_sleep(((i + odd) & 1u) == 0);
        ravine_linux_note_app_active((i & 1u) == 0);
    }
    return NULL;
}

static void test_lifecycle_events(int wake_r) {
    char b[16];
    ravine_linux_note_app_active(false);
    drain_events();
    while (read(wake_r, b, sizeof b) > 0) {}

    /* One event for each, in the order they came, and one wake byte for the three. */
    ravine_linux_note_sleep(true);
    ravine_linux_note_sleep(false);
    ravine_linux_note_app_active(true);
    ravine_linux_note_app_active(true); /* still forward: nothing new */
    CHECK(read(wake_r, b, sizeof b) == 1);
    CHECK(next_event_is(RAVINE_LINUX_WILL_SLEEP, 0));
    CHECK(next_event_is(RAVINE_HOST_DID_WAKE, 0));
    CHECK(next_event_is(RAVINE_MAC_BECAME_ACTIVE, 0));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* Leaving says nothing; coming forward again does. */
    ravine_linux_note_app_active(false);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    ravine_linux_note_app_active(true);
    CHECK(next_event_is(RAVINE_LINUX_BECAME_ACTIVE, 0));

    /* Consecutive duplicates coalesce into one, and add no wake byte. */
    while (read(wake_r, b, sizeof b) > 0) {}
    ravine_linux_note_sleep(false);
    ravine_linux_note_sleep(false);
    ravine_linux_note_app_active(false);
    ravine_linux_note_app_active(true);
    ravine_linux_note_app_active(false);
    ravine_linux_note_app_active(true);
    CHECK(read(wake_r, b, sizeof b) == 1 && read(wake_r, b, sizeof b) < 0);
    CHECK(next_event_is(RAVINE_LINUX_DID_WAKE, 0));
    CHECK(next_event_is(RAVINE_LINUX_BECAME_ACTIVE, 0));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* Only neighbours coalesce: a sleep between two wakes keeps all three. */
    ravine_linux_note_sleep(false);
    ravine_linux_note_sleep(true);
    ravine_linux_note_sleep(false);
    CHECK(next_event_is(RAVINE_LINUX_DID_WAKE, 0));
    CHECK(next_event_is(RAVINE_LINUX_WILL_SLEEP, 0));
    CHECK(next_event_is(RAVINE_LINUX_DID_WAKE, 0));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));

    /* A queue full of ordinary events gives up its oldest so that the wake arrives. */
    for (uint32_t i = 0; i < 256; i++) (void)ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, i);
    ravine_linux_note_sleep(false);
    CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 1));
    bool keys_ok = true;
    for (uint32_t i = 2; i < 256; i++) {
        uint64_t got = 0;
        if (ravine_linux_poll_event(&got) != RAVINE_LINUX_PANE_KEY || got != i) keys_ok = false;
    }
    CHECK(keys_ok && next_event_is(RAVINE_LINUX_DID_WAKE, 0) && next_event_is(RAVINE_LINUX_NONE, 0));

    /* Full of sleeps and wakes: the oldest of them goes, and the newest transition is last. */
    bool filled = true;
    for (uint32_t i = 0; i < 256; i++) {
        filled = ravine_linux_push_event(i % 2 ? RAVINE_LINUX_WILL_SLEEP : RAVINE_LINUX_DID_WAKE, 0) && filled;
    }
    CHECK(filled);
    ravine_linux_note_app_active(false);
    ravine_linux_note_app_active(true);
    CHECK(next_event_is(RAVINE_LINUX_WILL_SLEEP, 0));
    uint32_t last_kind = RAVINE_LINUX_NONE, left = 0;
    for (uint64_t a = 0, k = 0; (k = ravine_linux_poll_event(&a)) != RAVINE_LINUX_NONE;) {
        last_kind = (uint32_t)k;
        left++;
    }
    CHECK(last_kind == RAVINE_LINUX_BECAME_ACTIVE && left == 255);

    /* A critical event gets in there too. */
    for (uint32_t i = 0; i < 256; i++) {
        (void)ravine_linux_push_event(i % 2 ? RAVINE_LINUX_WILL_SLEEP : RAVINE_LINUX_DID_WAKE, 0);
    }
    CHECK(ravine_linux_push_event(RAVINE_LINUX_RECIPE_DONE, 1));
    CHECK(next_event_is(RAVINE_LINUX_WILL_SLEEP, 0));
    drain_events();

    /* A critical event takes the place of an ordinary event before that of a sleep. */
    CHECK(ravine_linux_push_event(RAVINE_LINUX_WILL_SLEEP, 0));
    for (uint32_t i = 1; i < 256; i++) (void)ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, i);
    CHECK(ravine_linux_push_event(RAVINE_LINUX_RECIPE_DONE, 1));
    CHECK(next_event_is(RAVINE_LINUX_WILL_SLEEP, 0));
    CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 2));
    drain_events();

    /* Nothing critical is given up for a sleep, a wake or an activation: they are refused. */
    for (uint32_t i = 0; i < 256; i++) (void)ravine_linux_push_event(RAVINE_LINUX_PREVIEW_CLOSED, i);
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_WILL_SLEEP, 0));
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_DID_WAKE, 0));
    CHECK(!ravine_linux_push_event(RAVINE_LINUX_BECAME_ACTIVE, 0));
    bool kept = true;
    for (uint32_t i = 0; i < 256; i++) {
        uint64_t got = 0;
        if (ravine_linux_poll_event(&got) != RAVINE_LINUX_PREVIEW_CLOSED || got != i) kept = false;
    }
    CHECK(kept && next_event_is(RAVINE_LINUX_NONE, 0));

    /* A quit that waits is never the one that goes. */
    CHECK(ravine_linux_push_event(RAVINE_LINUX_QUIT, 1));
    for (uint32_t i = 1; i < 256; i++) {
        (void)ravine_linux_push_event(i % 2 ? RAVINE_LINUX_WILL_SLEEP : RAVINE_LINUX_DID_WAKE, 0);
    }
    ravine_linux_note_app_active(false);
    ravine_linux_note_app_active(true);
    CHECK(next_event_is(RAVINE_LINUX_QUIT, 1));
    CHECK(next_event_is(RAVINE_LINUX_DID_WAKE, 0)); /* the sleep at index 1 went */
    drain_events();
    CHECK(ravine_linux_answer_quit(true) == 1 && ravine_linux_answer_quit(true) == 0);

    /* From several threads at once, while the queue is read: nothing but these three kinds comes out,
     * and the queue is left whole. */
    enum { STORMS = 4 };
    pthread_t storm[STORMS];
    uint32_t started = 0;
    atomic_store(&g_race_go, 0);
    for (; started < STORMS; started++) {
        if (pthread_create(&storm[started], NULL, lifecycle_storm, (void *)(uintptr_t)started) != 0) break;
    }
    CHECK(started == STORMS);
    atomic_store(&g_race_go, 1);
    bool only_these = true;
    for (uint32_t i = 0; i < 20000; i++) {
        uint64_t arg = 7;
        uint32_t kind = ravine_linux_poll_event(&arg);
        if (arg != 0 || (kind != RAVINE_LINUX_NONE && (kind < RAVINE_LINUX_WILL_SLEEP || kind > RAVINE_LINUX_BECAME_ACTIVE))) {
            only_these = false;
        }
    }
    for (uint32_t i = 0; i < started; i++) pthread_join(storm[i], NULL);
    left = 0;
    for (uint64_t a = 0; ravine_linux_poll_event(&a) != RAVINE_LINUX_NONE;) left++;
    CHECK(only_these && left <= 256);
    CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 5) && next_event_is(RAVINE_LINUX_PANE_KEY, 5));
    CHECK(ravine_linux_answer_quit(true) == 0);
    ravine_linux_note_app_active(false);

    /* No watcher sits on the system bus where there is no desktop session to speak of. */
    if (g_no_sleep_watch) CHECK(!ravine_linux_sleep_watch_active());
}

/* --------------------------------------------------------------------------
 * Test 16: styled text pane and JSON colouring
 * -------------------------------------------------------------------------- */

typedef struct {
    const char *text;
    uint32_t    kind;
} WantSpan;

/* Whether the pane of `host` colours exactly `want`, in order, with the colour of each kind for `dark`. */
static bool spans_are(uint64_t host, const WantSpan *want, size_t count, bool dark) {
    enum { MOST = 64 };
    RavineLinuxTextSpan got[MOST];
    uint8_t text[4096];
    size_t len = ravine_linux_text_pane_text(host, text, sizeof text);
    size_t n = ravine_linux_text_pane_json_spans(host, got, MOST, NULL);
    if (n != count || n > MOST) {
        fprintf(stderr, "  %zu spans, wanted %zu\n", n, count);
        return false;
    }
    for (size_t i = 0; i < n; i++) {
        size_t wlen = strlen(want[i].text);
        uint32_t rgb = want[i].kind == RAVINE_LINUX_JSON_KEY ? (dark ? 0x93C5FDu : 0x1A46C4u)
                     : want[i].kind == RAVINE_LINUX_JSON_STRING ? (dark ? 0x86EFACu : 0x15603Au)
                     : want[i].kind == RAVINE_LINUX_JSON_NUMBER ? (dark ? 0xFDBA74u : 0x9A3412u)
                     : (dark ? 0xF9A8D4u : 0x9D174Du);
        bool ok = got[i].start <= got[i].end && got[i].end <= len && got[i].end - got[i].start == wlen &&
                  memcmp(text + got[i].start, want[i].text, wlen) == 0 &&
                  got[i].kind == want[i].kind && got[i].rgb == rgb &&
                  (i == 0 || got[i].start >= got[i - 1].end);
        if (!ok) {
            fprintf(stderr, "  span %zu is [%zu, %zu) kind %u rgb %06x, wanted %s kind %u\n",
                    i, got[i].start, got[i].end, got[i].kind, got[i].rgb, want[i].text, want[i].kind);
            return false;
        }
    }
    return true;
}

static void test_text_pane_styled(void) {
    const uint64_t host = 303;
    const char *json =
        "{\"name\": \"atlas\", \"n\": -12.5e3, \"ok\": true, \"none\": null, \"no\": false, \"esc\": \"a\\\"b\"}";
    static const WantSpan WANT[] = {
        { "\"name\"", RAVINE_LINUX_JSON_KEY }, { "\"atlas\"", RAVINE_LINUX_JSON_STRING },
        { "\"n\"", RAVINE_LINUX_JSON_KEY }, { "-12.5e3", RAVINE_LINUX_JSON_NUMBER },
        { "\"ok\"", RAVINE_LINUX_JSON_KEY }, { "true", RAVINE_LINUX_JSON_WORD },
        { "\"none\"", RAVINE_LINUX_JSON_KEY }, { "null", RAVINE_LINUX_JSON_WORD },
        { "\"no\"", RAVINE_LINUX_JSON_KEY }, { "false", RAVINE_LINUX_JSON_WORD },
        { "\"esc\"", RAVINE_LINUX_JSON_KEY }, { "\"a\\\"b\"", RAVINE_LINUX_JSON_STRING }
    };
    enum { WANT_COUNT = sizeof WANT / sizeof *WANT };
    uint32_t base = 0;

    /* Nothing shown: no style, no colour, and nothing is written past what was asked. */
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP && !ravine_linux_text_pane_is_highlighted(host));
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == 0 && base == 0x111318u);
    ravine_linux_text_pane_show_styled(0, 0, 0, 10, 10, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_JSON);
    CHECK(!ravine_linux_text_pane_is_visible(0));

    /* Wrapped and fixed-width text is one colour: that of the text of the app. */
    ravine_host_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 0, RAVINE_HOST_PANE_WRAP);
    CHECK(ravine_linux_text_pane_is_visible(host) && !ravine_linux_text_pane_is_mono(host));
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP && !ravine_linux_text_pane_is_highlighted(host));
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == 0 && base == 0x111318u);
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_MONO);
    CHECK(ravine_linux_text_pane_is_mono(host) && ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_MONO);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == 0 && base == 0xF3F5F8u);

    /* JSON is fixed-width and coloured, in the dark palette and in the light one. */
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_is_mono(host) && ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_is_highlighted(host));
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == WANT_COUNT && base == 0xA1A8B5u);
    CHECK(spans_are(host, WANT, WANT_COUNT, true));
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 0, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == WANT_COUNT && base == 0x525965u);
    CHECK(spans_are(host, WANT, WANT_COUNT, false));

    /* Any dark value but 0 is dark, and a style that is not known wraps. */
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 7, RAVINE_LINUX_PANE_JSON);
    CHECK(spans_are(host, WANT, WANT_COUNT, true));
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 0, 3);
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP && !ravine_linux_text_pane_is_mono(host));
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 0, UINT32_MAX);
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP && !ravine_linux_text_pane_is_highlighted(host));

    /* Fewer places than spans: the count is whole, and nothing is written past the places. */
    ravine_linux_text_pane_show_styled(host, 10, 20, 300, 200, (const uint8_t *)json, strlen(json), 0, RAVINE_LINUX_PANE_JSON);
    RavineLinuxTextSpan few[4];
    memset(few, 0xAA, sizeof few);
    CHECK(ravine_linux_text_pane_json_spans(host, few, 3, NULL) == WANT_COUNT);
    CHECK(few[2].kind == RAVINE_LINUX_JSON_KEY && few[3].kind == 0xAAAAAAAAu && few[3].rgb == 0xAAAAAAAAu);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 8, NULL) == WANT_COUNT);

    /* The same text in another style keeps what is selected; other text does not. */
    CHECK(ravine_linux_text_pane_set_selection(host, 2, 6));
    size_t s = 0, e = 0;
    ravine_linux_text_pane_show_styled(host, 12, 24, 280, 180, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_MONO);
    CHECK(ravine_linux_text_pane_get_selection(host, &s, &e) && s == 2 && e == 6);
    ravine_linux_text_pane_show_styled(host, 12, 24, 280, 180, (const uint8_t *)"[1]", 3, 1, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_get_selection(host, &s, &e) && s == 0 && e == 0);
    static const WantSpan ONE[] = { { "1", RAVINE_LINUX_JSON_NUMBER } };
    CHECK(spans_are(host, ONE, 1, true));
    /* The older entry point is the styled one with two of its styles. */
    ravine_linux_text_pane_show(host, 12, 24, 280, 180, (const uint8_t *)"[1]", 3, true, false);
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_MONO && !ravine_linux_text_pane_is_highlighted(host));
    ravine_host_text_pane_show(host, 12, 24, 280, 180, (const uint8_t *)"[1]", 3, false, true);
    CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP);

    /* What is not JSON's is left in the colour of punctuation. */
    const char *odd =
        "[nul, truex, True, null1, - , -x, 1e+5, 3.14, \"k\" \n\t: \"\xC3\xA9\", \"open";
    static const WantSpan ODD[] = {
        { "1e+5", RAVINE_LINUX_JSON_NUMBER }, { "3.14", RAVINE_LINUX_JSON_NUMBER },
        { "\"k\"", RAVINE_LINUX_JSON_KEY }, { "\"\xC3\xA9\"", RAVINE_LINUX_JSON_STRING },
        { "\"open", RAVINE_LINUX_JSON_STRING }
    };
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)odd, strlen(odd), 0, RAVINE_LINUX_PANE_JSON);
    CHECK(spans_are(host, ODD, sizeof ODD / sizeof *ODD, false));
    /* A string cut short at its escape ends with the text. */
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)"\"a\\", 3, 0, RAVINE_LINUX_PANE_JSON);
    static const WantSpan CUT[] = { { "\"a\\", RAVINE_LINUX_JSON_STRING } };
    CHECK(spans_are(host, CUT, 1, false));

    /* Colouring stops past 16384 bytes: the text is still shown, fixed-width, in one colour. */
    enum { LIMIT = 16384 };
    char *big = malloc(LIMIT + 2u);
    CHECK(big != NULL);
    if (big) {
        memset(big, '1', LIMIT + 1u);
        for (size_t i = 1; i < LIMIT + 1u; i += 2) big[i] = ',';
        ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)big, LIMIT, 1, RAVINE_LINUX_PANE_JSON);
        CHECK(ravine_linux_text_pane_is_highlighted(host));
        CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == LIMIT / 2 && base == 0xA1A8B5u);
        ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)big, LIMIT + 1u, 1, RAVINE_LINUX_PANE_JSON);
        CHECK(ravine_linux_text_pane_is_visible(host) && ravine_linux_text_pane_is_mono(host));
        CHECK(ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_JSON && !ravine_linux_text_pane_is_highlighted(host));
        CHECK(ravine_linux_text_pane_json_spans(host, few, 4, &base) == 0 && base == 0xF3F5F8u);
        free(big);
    }

    /* No text at all is an empty pane, not a crash. */
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, NULL, 0, 0, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_is_visible(host) && !ravine_linux_text_pane_is_highlighted(host));
    CHECK(ravine_linux_text_pane_json_spans(host, few, 4, &base) == 0 && base == 0x111318u);
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)json, 0, 0, RAVINE_LINUX_PANE_JSON);
    CHECK(!ravine_linux_text_pane_is_highlighted(host));

    /* Bytes that are not UTF-8 are replaced before anything is coloured, and every span stays inside. */
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)"{\"k\xFF\": 1}", 9, 0, RAVINE_LINUX_PANE_JSON);
    static const WantSpan FIXED[] = { { "\"k\xEF\xBF\xBD\"", RAVINE_LINUX_JSON_KEY }, { "1", RAVINE_LINUX_JSON_NUMBER } };
    CHECK(spans_are(host, FIXED, 2, false));

    /* More contrast darkens the punctuation of a light pane and lightens that of a dark one. */
    drain_events();
    ravine_linux_portal_apply(false, true, false);
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)json, strlen(json), 0, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == WANT_COUNT && base == 0x3F4654u);
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == WANT_COUNT && base == 0xB4BBC8u);
    CHECK(spans_are(host, WANT, WANT_COUNT, true));
    ravine_linux_portal_apply(false, false, false);
    ravine_linux_text_pane_show_styled(host, 0, 0, 300, 200, (const uint8_t *)json, strlen(json), 1, RAVINE_LINUX_PANE_JSON);
    CHECK(ravine_linux_text_pane_json_spans(host, NULL, 0, &base) == WANT_COUNT && base == 0xA1A8B5u);
    drain_events();

    ravine_host_text_pane_hide(host);
    CHECK(!ravine_linux_text_pane_is_visible(host) && ravine_linux_text_pane_style(host) == RAVINE_LINUX_PANE_WRAP);
    CHECK(ravine_linux_text_pane_json_spans(host, few, 4, &base) == 0);
}

/* --------------------------------------------------------------------------
 * Test 17: the Overview history height, kept in prefs.conf
 * -------------------------------------------------------------------------- */

/* Runs this program again with the environment as it is, so that it reads prefs.conf afresh. It keeps
 * `set` as the history height unless `set` is "-", and exits 0 when the height it then reads over a
 * fallback of 240 is `want`. */
static bool history_in_fresh_process(const char *set, const char *want) {
    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid == 0) {
        char *argv[] = { g_self_exe, (char *)"--history", (char *)set, (char *)want, NULL };
        execv(g_self_exe, argv);
        _exit(2);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

static int subproc_history(const char *set, const char *want) {
    if (strcmp(set, "-") != 0) ravine_host_set_history_height(strtof(set, NULL));
    float got = ravine_host_history_height(240.0f);
    float wanted = strtof(want, NULL);
    if (got != wanted || ravine_linux_history_height(240.0f) != wanted) {
        fprintf(stderr, "  [history] read %.9g, wanted %.9g\n", (double)got, (double)wanted);
        return 1;
    }
    return 0;
}

static void test_history_height(void) {
    char dir[PATH_MAX], conf_dir[PATH_MAX], conf[PATH_MAX];
    CHECK(make_temp_dir(dir, "history"));
    snprintf(conf_dir, sizeof conf_dir, "%s/ravine", dir);
    snprintf(conf, sizeof conf, "%s/prefs.conf", conf_dir);
    const char *was = getenv("XDG_CONFIG_HOME");
    char was_copy[PATH_MAX] = { 0 };
    if (was) snprintf(was_copy, sizeof was_copy, "%s", was);
    setenv("XDG_CONFIG_HOME", dir, 1);

    /* Nothing kept: the fallback, whatever it is. Reading keeps nothing either. */
    CHECK(history_in_fresh_process("-", "240"));
    CHECK(access(conf, F_OK) != 0);

    /* A height that is set is read back by the process that set it and by the next one. */
    CHECK(history_in_fresh_process("312.5", "312.5"));
    char *kept = read_entire_file(conf, NULL);
    CHECK(kept != NULL && strcmp(kept, "appearance=system\nquit_behavior=ask\nhistory_height=312.5\nhistory_auto=false\n") == 0);
    free(kept);
    struct stat st;
    CHECK(stat(conf, &st) == 0 && (st.st_mode & 0777) == 0600);
    CHECK(history_in_fresh_process("-", "312.5"));
    /* One that has no short decimal comes back as the same float. */
    CHECK(history_in_fresh_process("280.3", "280.3"));
    CHECK(history_in_fresh_process("-", "280.3"));
    CHECK(history_in_fresh_process("0.001", "0.001") && history_in_fresh_process("-", "0.001"));
    CHECK(history_in_fresh_process("3e38", "3e38") && history_in_fresh_process("-", "3e38"));
    /* The largest float is written as nine digits that stand a hair above it, and is still read. */
    CHECK(history_in_fresh_process("3.40282347e+38", "3.40282347e+38") && history_in_fresh_process("-", "3.40282347e+38"));
    CHECK(history_in_fresh_process("1e-45", "1e-45") && history_in_fresh_process("-", "1e-45"));

    /* What is not a height is not kept, and what was kept stays. */
    CHECK(history_in_fresh_process("312.5", "312.5"));
    static const char *const NOT_HEIGHTS[] = { "0", "-12", "nan", "inf", "-inf", "-0.0" };
    for (size_t i = 0; i < sizeof NOT_HEIGHTS / sizeof *NOT_HEIGHTS; i++) {
        CHECK(history_in_fresh_process(NOT_HEIGHTS[i], "312.5"));
    }

    /* The look and the quit choice kept beside it are not lost. */
    CHECK(write_file_mode(conf, "appearance=dark\nquit_behavior=keep_running\nhistory_height=256.25\nhistory_auto=false\n", 0600));
    CHECK(history_in_fresh_process("-", "256.25"));
    CHECK(history_in_fresh_process("300", "300"));
    kept = read_entire_file(conf, NULL);
    CHECK(kept != NULL && strcmp(kept, "appearance=dark\nquit_behavior=keep_running\nhistory_height=300\nhistory_auto=false\n") == 0);
    free(kept);

    /* The height counts only once history_auto is a plain false, and only when it is a height. */
    static const struct {
        const char *body;
        const char *want;
    } KEPT[] = {
        { "history_height=300\n", "240" },
        { "history_height=300\nhistory_auto=true\n", "240" },
        { "history_height=300\nhistory_auto=FALSE\n", "240" },
        { "history_height=300\nhistory_auto=0\n", "240" },
        { "history_height=300\nhistory_auto=\n", "240" },
        { "history_height=300\nhistory_auto=false \n", "240" },
        { "history_auto=false\n", "240" },
        { "history_auto=false\nhistory_height=300\n", "300" },
        { "history_height=300\nhistory_auto=false\n", "300" },
        { "history_height=300.75\nhistory_auto=false", "300.75" },
        { "history_height=3e2\nhistory_auto=false\n", "300" },
        { "history_height=2.5E+2\nhistory_auto=false\n", "250" },
        { "history_height=25000e-2\nhistory_auto=false\n", "250" },
        { "history_height=bad\nhistory_auto=false\n", "240" },
        { "history_height=\nhistory_auto=false\n", "240" },
        { "history_height=300px\nhistory_auto=false\n", "240" },
        { "history_height= 300\nhistory_auto=false\n", "240" },
        { "history_height=312,5\nhistory_auto=false\n", "240" },
        { "history_height=3.1.2\nhistory_auto=false\n", "240" },
        { "history_height=3e\nhistory_auto=false\n", "240" },
        { "history_height=0x12c\nhistory_auto=false\n", "240" },
        { "history_height=-12\nhistory_auto=false\n", "240" },
        { "history_height=+12\nhistory_auto=false\n", "240" },
        { "history_height=0\nhistory_auto=false\n", "240" },
        { "history_height=0.0\nhistory_auto=false\n", "240" },
        { "history_height=nan\nhistory_auto=false\n", "240" },
        { "history_height=inf\nhistory_auto=false\n", "240" },
        { "history_height=true\nhistory_auto=false\n", "240" },
        { "history_height=1e300\nhistory_auto=false\n", "240" },
        { "history_height=1e-300\nhistory_auto=false\n", "240" },
        { "history_height=1e999999999999\nhistory_auto=false\n", "240" },
        { "history_height=1e-999999999999\nhistory_auto=false\n", "240" },
        { "history_height=99999999999999999999999999999999999999999999999999\nhistory_auto=false\n", "240" },
        { "history_height=300\nhistory_auto=false\nhistory_height=bad\n", "240" },
        { "history_height=300\nhistory_auto=false\nhistory_auto=true\n", "240" }
    };
    bool all_read = true;
    for (size_t i = 0; i < sizeof KEPT / sizeof *KEPT; i++) {
        if (!write_file_mode(conf, KEPT[i].body, 0600) || !history_in_fresh_process("-", KEPT[i].want)) {
            fprintf(stderr, "  prefs %zu read wrong: %s", i, KEPT[i].body);
            all_read = false;
        }
    }
    CHECK(all_read);

    /* In this process: set, read through both names, and what is not a height changes nothing. */
    (void)unlink(conf);
    ravine_linux_set_history_height(312.5f);
    CHECK(ravine_linux_history_height(240.0f) == 312.5f && ravine_host_history_height(1.0f) == 312.5f);
    ravine_linux_set_history_height(0.0f);
    ravine_linux_set_history_height(-12.0f);
    ravine_linux_set_history_height(NAN);
    ravine_linux_set_history_height(INFINITY);
    ravine_host_set_history_height(-INFINITY);
    CHECK(ravine_linux_history_height(240.0f) == 312.5f);
    kept = read_entire_file(conf, NULL);
    CHECK(kept != NULL && strstr(kept, "history_height=312.5\nhistory_auto=false\n") != NULL);
    free(kept);
    ravine_host_set_history_height(280.0f);
    CHECK(ravine_host_history_height(240.0f) == 280.0f);
    ravine_linux_set_history_height(FLT_MAX);
    CHECK(ravine_linux_history_height(240.0f) == FLT_MAX);
    ravine_linux_set_history_height(FLT_MIN);
    CHECK(ravine_linux_history_height(240.0f) == FLT_MIN);
    CHECK(history_in_fresh_process("-", "1.17549435e-38"));
    /* The fallback is given back as it came, whatever it is, only while nothing is kept. */
    ravine_linux_set_history_height(260.0f);
    CHECK(ravine_linux_history_height(NAN) == 260.0f && ravine_linux_history_height(-5.0f) == 260.0f);
    /* Another choice kept later does not lose the height. */
    uint32_t quit_was = ravine_linux_quit_choice();
    ravine_linux_keep_quit_choice(quit_was);
    CHECK(history_in_fresh_process("-", "260"));

    if (was_copy[0] != '\0') setenv("XDG_CONFIG_HOME", was_copy, 1);
    else unsetenv("XDG_CONFIG_HOME");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 18: the engine this app started, while it has not answered
 * -------------------------------------------------------------------------- */

static pid_t read_pid_file(const char *path) {
    char *txt = read_entire_file(path, NULL);
    long v = txt ? strtol(txt, NULL, 10) : 0;
    free(txt);
    return v > 1 ? (pid_t)v : 0;
}

/* The PID `path` comes to hold that is not `other`, or 0 when it holds none in time. */
static pid_t wait_for_pid_file(const char *path, pid_t other, uint32_t timeout_ms) {
    uint64_t end = rv_linux_awake_ms() + timeout_ms;
    while (rv_linux_awake_ms() <= end) {
        pid_t pid = read_pid_file(path);
        if (pid > 1 && pid != other) return pid;
        rv_linux_sleep_ms(10);
    }
    return 0;
}

static bool wait_until_gone(pid_t pid, uint32_t timeout_ms) {
    if (pid <= 1) return false;
    uint64_t end = rv_linux_awake_ms() + timeout_ms;
    while (rv_linux_awake_ms() <= end) {
        if (kill(pid, 0) != 0) return true;
        rv_linux_sleep_ms(10);
    }
    return false;
}

static _Atomic uint32_t g_race_sent = 0;

static void *engine_stop_racer(void *arg) {
    (void)arg;
    while (!atomic_load(&g_race_go)) sched_yield();
    atomic_fetch_add(&g_race_sent, ravine_host_stop_unconnected_engine());
    return NULL;
}

static void test_unconnected_engine(void) {
    char dir[PATH_MAX], data[PATH_MAX], state[PATH_MAX], script[PATH_MAX], fast[PATH_MAX];
    char started[PATH_MAX], stopped[PATH_MAX], fast_pid_file[PATH_MAX];
    CHECK(make_temp_dir(dir, "engine"));
    snprintf(data, sizeof data, "%s/data", dir);
    snprintf(state, sizeof state, "%s/state", dir);
    snprintf(script, sizeof script, "%s/fake-engine.sh", dir);
    snprintf(fast, sizeof fast, "%s/fast-engine.sh", dir);
    snprintf(started, sizeof started, "%s/started", data);
    snprintf(stopped, sizeof stopped, "%s/stopped", data);
    snprintf(fast_pid_file, sizeof fast_pid_file, "%s/fast.pid", data);
    CHECK(mkdir(data, 0700) == 0);
    CHECK(write_file_mode(script,
        "#!/bin/sh\n"
        "DATA=\"$2\"\n"
        "trap 'touch \"$DATA/stopped\"; exit 0' TERM\n"
        "echo $$ > \"$DATA/started\"\n"
        "i=0\n"
        "while [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done\n", 0700));
    CHECK(write_file_mode(fast, "#!/bin/sh\necho $$ > \"$2/fast.pid\"\nexit 0\n", 0700));
    const size_t data_len = strlen(data);

    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");
    setenv("XDG_STATE_HOME", state, 1);
#ifdef RAVINE_LINUX_WITH_CLIENT
    g_mock_lock_free = true;
    g_mock_plan_json = "{\"v\":10,\"plan\":{\"executable\":\"/opt/ravine-engine\",\"arguments\":[],\"log_path\":null}}";
    snprintf(g_mock_spawn_script, sizeof g_mock_spawn_script, "%s", script);
    snprintf(g_mock_spawn_data, sizeof g_mock_spawn_data, "%s", data);
#else
    setenv("RAVINE_ENGINE_BIN", script, 1);
#endif

    /* Nothing started, or one that answered: nothing to stop. */
    ravine_host_engine_answered();
    CHECK(ravine_linux_stop_unconnected_engine() == 0 && ravine_host_stop_unconnected_engine() == 0);

    /* One that has not answered is asked to end, once. A second is not started beside it. */
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t first = wait_for_pid_file(started, 0, 5000);
    CHECK(first > 1 && kill(first, 0) == 0);
#ifdef RAVINE_LINUX_WITH_CLIENT
    int spawned = g_mock_spawn_calls;
#endif
    CHECK(ravine_host_start_engine((const uint8_t *)data, data_len) == 0);
#ifdef RAVINE_LINUX_WITH_CLIENT
    CHECK(g_mock_spawn_calls == spawned);
#endif
    CHECK(access(stopped, F_OK) != 0);
    CHECK(ravine_linux_stop_unconnected_engine() == 1);
    CHECK(wait_for_file(stopped, 5000));
    CHECK(ravine_linux_stop_unconnected_engine() == 0);
    CHECK(wait_until_gone(first, 5000));

    /* One that answered is never signalled: neither by a stop, nor by the stop of the next one. */
    (void)unlink(started);
    (void)unlink(stopped);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t live = wait_for_pid_file(started, 0, 5000);
    CHECK(live > 1 && kill(live, 0) == 0);
    ravine_linux_engine_answered();
    CHECK(ravine_linux_stop_unconnected_engine() == 0);
    rv_linux_sleep_ms(150);
    CHECK(access(stopped, F_OK) != 0 && kill(live, 0) == 0);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t next = wait_for_pid_file(started, live, 5000);
    CHECK(next > 1 && next != live);
    CHECK(ravine_linux_stop_unconnected_engine() == 1);
    CHECK(wait_for_file(stopped, 5000) && wait_until_gone(next, 5000));
    CHECK(kill(live, 0) == 0);
    (void)unlink(stopped);
    if (live > 1) (void)kill(live, SIGTERM);
    CHECK(wait_for_file(stopped, 5000) && wait_until_gone(live, 5000));
    CHECK(ravine_linux_stop_unconnected_engine() == 0);

    /* One that ended by itself is waited for, and no signal goes to whatever has its PID by then. */
#ifdef RAVINE_LINUX_WITH_CLIENT
    snprintf(g_mock_spawn_script, sizeof g_mock_spawn_script, "%s", fast);
#else
    setenv("RAVINE_ENGINE_BIN", fast, 1);
#endif
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t brief = wait_for_pid_file(fast_pid_file, 0, 5000);
    CHECK(brief > 1 && wait_until_gone(brief, 5000));
    CHECK(ravine_linux_stop_unconnected_engine() == 0);
    /* And it does not stand in the way of the next one. */
    (void)unlink(fast_pid_file);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    brief = wait_for_pid_file(fast_pid_file, 0, 5000);
    CHECK(brief > 1 && wait_until_gone(brief, 5000));

    /* Asked from several threads at once: one of them signals it, and it is signalled once. */
#ifdef RAVINE_LINUX_WITH_CLIENT
    snprintf(g_mock_spawn_script, sizeof g_mock_spawn_script, "%s", script);
#else
    setenv("RAVINE_ENGINE_BIN", script, 1);
#endif
    (void)unlink(started);
    (void)unlink(stopped);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t raced = wait_for_pid_file(started, 0, 5000);
    CHECK(raced > 1);
    enum { RACERS = 8 };
    pthread_t racers[RACERS];
    uint32_t racing = 0;
    atomic_store(&g_race_go, 0);
    atomic_store(&g_race_sent, 0);
    for (; racing < RACERS; racing++) {
        if (pthread_create(&racers[racing], NULL, engine_stop_racer, NULL) != 0) break;
    }
    CHECK(racing == RACERS);
    atomic_store(&g_race_go, 1);
    for (uint32_t i = 0; i < racing; i++) pthread_join(racers[i], NULL);
    CHECK(atomic_load(&g_race_sent) == 1);
    CHECK(wait_for_file(stopped, 5000) && wait_until_gone(raced, 5000));
    CHECK(ravine_linux_stop_unconnected_engine() == 0);

    /* Where the person says no engine is started, none is, and there is none to stop. */
    (void)unlink(started);
    setenv("RAVINE_NO_AUTOSTART_ENGINE", "1", 1);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 0);
    CHECK(ravine_linux_stop_unconnected_engine() == 0);
    rv_linux_sleep_ms(50);
    CHECK(access(started, F_OK) != 0);
    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");

    /* Where no thread can be started to wait for it (pthread_create answers EAGAIN), the start fails
     * and leaves no engine: none runs, none is a zombie, and there is none to stop. Every engine
     * started above has been waited for by now, so this process has no child before or after. */
    (void)unlink(started);
    (void)unlink(stopped);
    CHECK(no_child_left());
#ifdef RAVINE_LINUX_WITH_CLIENT
    int spawned_before = g_mock_spawn_calls;
#endif
    rv_linux_refuse_threads_for_test(1, EAGAIN);
    CHECK(ravine_linux_start_engine((const uint8_t *)data, data_len) == 0);
    rv_linux_refuse_threads_for_test(0, 0);
    CHECK(no_child_left());
#ifdef RAVINE_LINUX_WITH_CLIENT
    CHECK(g_mock_spawn_calls == spawned_before);
#endif
    CHECK(access(started, F_OK) != 0);
    CHECK(ravine_linux_stop_unconnected_engine() == 0);
    /* The thread that could not be started is the only thing refused: the next start works, and that
     * engine is stopped and waited for as any other. */
    CHECK(ravine_host_start_engine((const uint8_t *)data, data_len) == 1);
    pid_t after_refusal = wait_for_pid_file(started, 0, 5000);
    CHECK(after_refusal > 1 && kill(after_refusal, 0) == 0);
    CHECK(ravine_linux_stop_unconnected_engine() == 1);
    CHECK(wait_for_file(stopped, 5000) && wait_until_gone(after_refusal, 5000));
    CHECK(no_child_left());

#ifdef RAVINE_LINUX_WITH_CLIENT
    g_mock_spawn_script[0] = '\0';
    g_mock_spawn_data[0] = '\0';
    CHECK(atomic_load(&g_mock_live_bufs) == 0);
#else
    unsetenv("RAVINE_ENGINE_BIN");
#endif
    unsetenv("XDG_STATE_HOME");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 19: stopping a recipe
 * -------------------------------------------------------------------------- */

static _Atomic uint32_t g_race_bad = 0;

static void *recipe_stop_racer(void *arg) {
    (void)arg;
    while (!atomic_load(&g_race_go)) sched_yield();
    for (int i = 0; i < 200; i++) {
        ravine_host_stop_recipe();
        if (ravine_host_recipe_is_running() > 1) atomic_fetch_add(&g_race_bad, 1);
    }
    return NULL;
}

/* Whether the recipe under way ends within five seconds as one that was stopped, and only once. */
static bool recipe_ends_stopped(void) {
    uint64_t arg = 99;
    char err[4097];
    if (!wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) || arg != 0) return false;
    if (ravine_linux_recipe_is_running() != 0) return false;
    return get_recipe_error_str(err) > 0 && strcmp(err, "The recipe was stopped.") == 0;
}

static void test_recipe_stop(void) {
    char dir[PATH_MAX], path[PATH_MAX], err[4097];
    CHECK(make_temp_dir(dir, "stop"));
    uint64_t arg = 99;
    bool ok = false;

    /* With nothing under way a stop does nothing, and is not kept for the recipe that comes next. */
    CHECK(ravine_linux_recipe_is_running() == 0 && ravine_host_recipe_is_running() == 0);
    ravine_linux_stop_recipe();
    ravine_host_stop_recipe();
    CHECK(ravine_linux_recipe_is_running() == 0);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    CHECK(run_script_recipe(dir, "sleep 0.1\n", &ok) && ok);
    CHECK(ravine_linux_recipe_is_running() == 0);

    /* A recipe with a child in its process group: the stop ends the whole group. */
    CHECK(begin_recipe_script(dir, NULL, "(exec sh -c 'echo $$ > pid; touch begun; sleep 30') &\nwait\nsleep 30\n"));
    CHECK(ravine_linux_recipe_is_running() == 1 && ravine_host_recipe_is_running() == 1);
    snprintf(path, sizeof path, "%s/pid", dir);
    pid_t child = read_pid_file(path);
    CHECK(child > 1 && kill(child, 0) == 0);
    ravine_linux_stop_recipe();
    ravine_linux_stop_recipe(); /* asked twice: stopped once */
    CHECK(recipe_ends_stopped());
    CHECK(!wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 150));
    bool child_gone = wait_until_gone(child, 3000);
    CHECK(child_gone);
    if (child > 1 && !child_gone) (void)kill(child, SIGKILL);

    /* One that ignores SIGTERM is killed once it has had the time a recipe is given to end. The clock
     * is held while the shell starts, so that it is the stop and not the limit that ends it. */
    atomic_store(&g_clock_ahead_ms, 0);
    ravine_linux_recipe_set_test_clock(fake_awake_ms);
    atomic_store(&g_clock_held_ms, rv_linux_awake_ms());
    CHECK(begin_recipe_script(dir, "400",
        "trap '' TERM\n(trap '' TERM; exec sh -c 'echo $$ > pid2; touch begun; sleep 30') &\nwait\nsleep 30\n"));
    CHECK(ravine_linux_recipe_is_running() == 1);
    snprintf(path, sizeof path, "%s/pid2", dir);
    pid_t stubborn = read_pid_file(path);
    CHECK(stubborn > 1 && kill(stubborn, 0) == 0);
    ravine_host_stop_recipe();
    atomic_store(&g_clock_held_ms, 0);
    CHECK(recipe_ends_stopped());
    bool stubborn_gone = wait_until_gone(stubborn, 3000);
    CHECK(stubborn_gone);
    if (stubborn > 1 && !stubborn_gone) (void)kill(stubborn, SIGKILL);

    /* The leader ends at once on SIGTERM and leaves a child that ignores it: the group is still swept. */
    atomic_store(&g_clock_held_ms, rv_linux_awake_ms());
    CHECK(begin_recipe_script(dir, "400",
        "(trap '' TERM; exec sh -c 'echo $$ > pid3; touch begun; exec sleep 30' </dev/null >/dev/null 2>&1) &\n"
        "exec >/dev/null 2>&1\nexec sleep 30\n"));
    CHECK(ravine_linux_recipe_is_running() == 1);
    snprintf(path, sizeof path, "%s/pid3", dir);
    pid_t orphan = read_pid_file(path);
    CHECK(orphan > 1 && kill(orphan, 0) == 0);
    ravine_linux_stop_recipe();
    atomic_store(&g_clock_held_ms, 0);
    CHECK(recipe_ends_stopped());
    bool orphan_gone = wait_until_gone(orphan, 3000);
    CHECK(orphan_gone);
    if (orphan > 1 && !orphan_gone) (void)kill(orphan, SIGKILL);
    ravine_linux_recipe_set_test_clock(NULL);

    /* A stop right after the start ends it promptly, wherever the start had got to. */
    char imm[PATH_MAX];
    snprintf(imm, sizeof imm, "%s/imm.sh", dir);
    CHECK(write_file_mode(imm, "#!/bin/sh\nsleep 30\n", 0700));
    setenv("RAVINE_CLI_BIN", imm, 1);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    drain_events();
    uint64_t imm_start = rv_linux_awake_ms();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box", "isolated") == 1);
    ravine_linux_stop_recipe();
    CHECK(recipe_ends_stopped() && rv_linux_awake_ms() - imm_start < 2000);

    /* Started and stopped again and again, the stop coming at every point of the start: each ends as
     * stopped, and no descriptor is left open. */
    int fds_before = count_open_fds();
    bool all_stopped = true;
    for (uint32_t i = 0; i < 24; i++) {
        drain_events();
        if (start_recipe_c("/ignored", "/tmp/d", "dev", "", "box", "isolated") != 1) all_stopped = false;
        if (i % 4 != 0) rv_linux_sleep_ms(i % 4 == 1 ? 1 : i % 4 == 2 ? 5 : 25);
        ravine_host_stop_recipe();
        if (!recipe_ends_stopped()) all_stopped = false;
    }
    CHECK(all_stopped);
    CHECK(count_open_fds() == fds_before);

    /* Stopped and asked about from several threads at once: it ends once, as stopped. */
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box", "isolated") == 1);
    enum { RACERS = 6 };
    pthread_t racers[RACERS];
    uint32_t racing = 0;
    atomic_store(&g_race_go, 0);
    atomic_store(&g_race_bad, 0);
    for (; racing < RACERS; racing++) {
        if (pthread_create(&racers[racing], NULL, recipe_stop_racer, NULL) != 0) break;
    }
    CHECK(racing == RACERS);
    atomic_store(&g_race_go, 1);
    CHECK(recipe_ends_stopped());
    for (uint32_t i = 0; i < racing; i++) pthread_join(racers[i], NULL);
    CHECK(atomic_load(&g_race_bad) == 0);
    CHECK(!wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 150));
    CHECK(ravine_linux_recipe_is_running() == 0);

    /* A stop that comes once the recipe has ended well, while its output is still waited for, does not
     * turn it into a failure. The clock is held from before the start, so that neither the limit nor
     * the wait for its output runs out, however long the shell takes to start. The runner waits for
     * the leader as it sees that it ended: once the leader is gone the runner is waiting for output,
     * which the child keeps open, and that is when the stop comes. */
    char drain_sh[PATH_MAX], leader_pid[PATH_MAX], body[PATH_MAX * 2];
    snprintf(drain_sh, sizeof drain_sh, "%s/drain.sh", dir);
    snprintf(leader_pid, sizeof leader_pid, "%s/leader", dir);
    snprintf(body, sizeof body, "#!/bin/sh\n(sleep 30) &\necho $$ > '%s'\nexit 0\n", leader_pid);
    CHECK(write_file_mode(drain_sh, body, 0700));
    setenv("RAVINE_CLI_BIN", drain_sh, 1);
    setenv("RAVINE_RECIPE_TIMEOUT_MS", "400", 1);
    atomic_store(&g_clock_ahead_ms, 0);
    atomic_store(&g_clock_held_ms, rv_linux_awake_ms());
    ravine_linux_recipe_set_test_clock(fake_awake_ms);
    drain_events();
    CHECK(start_recipe_c("/ignored", "/tmp/d", "dev", "", "box", "isolated") == 1);
    pid_t leader = wait_for_pid_file(leader_pid, 0, 5000);
    CHECK(leader > 1 && wait_until_gone(leader, 5000));
    CHECK(ravine_linux_recipe_is_running() == 1);
    ravine_linux_stop_recipe();
    atomic_store(&g_clock_held_ms, 0);
    arg = 99;
    CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) && arg == 1);
    CHECK(ravine_linux_recipe_is_running() == 0 && get_recipe_error_str(err) == 0);
    ravine_linux_recipe_set_test_clock(NULL);

    /* After all of it a recipe runs as before, and one that fails says why and not that it was stopped. */
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    CHECK(run_script_recipe(dir, "sleep 0.1\n", &ok) && ok && get_recipe_error_str(err) == 0);
    CHECK(run_script_recipe(dir, "echo 'recipe failed: no disk'\nexit 1\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "recipe failed: no disk") == 0);
    setenv("RAVINE_RECIPE_TIMEOUT_MS", "200", 1);
    CHECK(run_script_recipe(dir, "exec sleep 8\n", &ok) && !ok);
    CHECK(get_recipe_error_str(err) > 0 && strcmp(err, "ravine had not finished after 0.2 seconds, and was stopped.") == 0);

    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 21: a preview helper that ends by itself wakes whoever sleeps on the wake descriptor
 * (run on the pipe the host gave install_menus, and again on the descriptor open_events made)
 * -------------------------------------------------------------------------- */

typedef struct {
    pid_t pid;
    int   wake_r;
    bool  fired;
} MidPollKillCtx;

static void kill_helper_mid_poll(void *raw) {
    MidPollKillCtx *ctx = (MidPollKillCtx *)raw;
    if (ctx->fired) return;
    ctx->fired = true;
    if (ctx->pid > 1) (void)kill(ctx->pid, SIGKILL);
    /* Wait until the exit watcher has noticed the exit and signaled the wake descriptor. */
    struct pollfd pfd = { .fd = ctx->wake_r, .events = POLLIN, .revents = 0 };
    (void)poll(&pfd, 1, 5000);
}

static uint32_t open_test_preview(uint64_t preview, const uint8_t store[36]) {
    static const char key[] = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    static const char url[] = "http://3000.c7.localhost:49152/";
    uint32_t ports[] = { (3000u << 16) | 49152u };
    return ravine_linux_preview_open(
        preview, 7, store, 36, 49999, (const uint8_t *)key, 64, ports, 1,
        (const uint8_t *)"api", 3, (const uint8_t *)url, sizeof(url) - 1u);
}

static void test_preview_exit_wakes(int wake_r) {
    char dir[PATH_MAX], helper_sh[PATH_MAX], log_file[PATH_MAX], pid_file[PATH_MAX], hbody[PATH_MAX * 3];
    CHECK(make_temp_dir(dir, "preview-wake"));
    setenv("RAVINE_DATA", dir, 1);
    snprintf(helper_sh, sizeof helper_sh, "%s/preview-helper.sh", dir);
    snprintf(log_file, sizeof log_file, "%s/helper.log", dir);
    snprintf(pid_file, sizeof pid_file, "%s/helper.pid", dir);
    setenv("RAVINE_PREVIEW_BIN", helper_sh, 1);

    const char *hist = "0000000000000000000000000000abcd";
    uint8_t store[37];
    memset(store, 0, sizeof store);
    CHECK(ravine_linux_preview_store((const uint8_t *)hist, strlen(hist), 7, store, 36) == 36);
    struct pollfd woken = { .fd = wake_r, .events = POLLIN, .revents = 0 };

    /* A helper that stays until it is told to close, or is killed. */
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 0\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));

    /* Its window closed, or the helper crashed, while the app sleeps on the descriptor: from the kill
     * to the wake nothing calls the shim, and the descriptor still becomes readable. The next
     * poll_event then says which preview closed. */
    drain_events();
    drain_wake(wake_r);
    CHECK(open_test_preview(21, store) == 1);
    pid_t helper = wait_for_pid_file(pid_file, 0, 5000);
    CHECK(helper > 1 && kill(helper, 0) == 0);
    CHECK(poll(&woken, 1, 0) == 0);
    if (helper > 1) (void)kill(helper, SIGKILL);
    CHECK(poll(&woken, 1, 5000) == 1);
    CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 21));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_preview_count() == 0);
    /* Once the closing is reported nothing wakes the descriptor again for that helper. */
    drain_wake(wake_r);
    CHECK(poll(&woken, 1, 100) == 0);

    /* One the app closes itself posts no event and wakes nobody. */
    (void)unlink(pid_file);
    CHECK(open_test_preview(22, store) == 1);
    pid_t closed_by_app = wait_for_pid_file(pid_file, 0, 5000);
    CHECK(closed_by_app > 1 && kill(closed_by_app, 0) == 0);
    ravine_linux_preview_close(22);
    CHECK(kill(closed_by_app, 0) != 0);
    CHECK(poll(&woken, 1, 150) == 0);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_preview_count() == 0);

    /* Where no thread can be started to watch the helper (pthread_create answers EAGAIN), the preview
     * does not open and no helper is left, running or unwaited for. */
    (void)unlink(pid_file);
    CHECK(no_child_left());
    rv_linux_refuse_threads_for_test(1, EAGAIN);
    CHECK(open_test_preview(23, store) == 0);
    rv_linux_refuse_threads_for_test(0, 0);
    CHECK(no_child_left());
    CHECK(ravine_linux_preview_count() == 0);
    CHECK(poll(&woken, 1, 0) == 0 && next_event_is(RAVINE_LINUX_NONE, 0));

    /* A helper that ends by itself as soon as it has its first command wakes the descriptor too, with
     * no call into the shim after the opening. */
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 1\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));
    CHECK(open_test_preview(24, store) == 1);
    CHECK(poll(&woken, 1, 5000) == 1);
    CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 24));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_preview_count() == 0 && no_child_left());
    drain_wake(wake_r);

    /* Exact race window: helper exits AFTER rv_linux_preview_poll_exits() returns and BEFORE
     * ravine_linux_poll_event finishes. Its wakeup on wake_r MUST NOT be swallowed. */
    snprintf(hbody, sizeof hbody,
        "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 0\n", g_self_exe, log_file, pid_file);
    CHECK(write_file_mode(helper_sh, hbody, 0700));
    (void)unlink(pid_file);
    drain_events();
    drain_wake(wake_r);
    CHECK(open_test_preview(25, store) == 1);
    pid_t mid_helper = wait_for_pid_file(pid_file, 0, 5000);
    CHECK(mid_helper > 1 && kill(mid_helper, 0) == 0);
    MidPollKillCtx mid_ctx = { .pid = mid_helper, .wake_r = wake_r, .fired = false };
    rv_linux_set_after_preview_poll_hook_for_test(kill_helper_mid_poll, &mid_ctx);
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    rv_linux_set_after_preview_poll_hook_for_test(NULL, NULL);
    CHECK(mid_ctx.fired);
    /* The wake descriptor must still be readable so a sleeping caller immediately polls event 9! */
    CHECK(poll(&woken, 1, 500) == 1);
    CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 25));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(ravine_linux_preview_count() == 0 && no_child_left());
    drain_wake(wake_r);

    ravine_linux_preview_sweep(NULL, 0);
    unsetenv("RAVINE_PREVIEW_BIN");
    unsetenv("RAVINE_DATA");
    rm_rf(dir);
}

/* --------------------------------------------------------------------------
 * Test 20: the checks libravine_client answers without an engine
 * -------------------------------------------------------------------------- */

#define U8(s) ((const uint8_t *)(s))

static bool untouched(const uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (buf[i] != 0xAAu) return false;
    }
    return true;
}

#ifdef RAVINE_LINUX_WITH_CLIENT
static void *client_wrapper_racer(void *arg) {
    uintptr_t refused = (uintptr_t)arg;
    uint32_t bad = 0;
    while (!atomic_load(&g_race_go)) sched_yield();
    for (int i = 0; i < 300; i++) {
        uint8_t out[32];
        memset(out, 0xAA, sizeof out);
        uint64_t n = ravine_host_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, sizeof out);
        if (refused ? (n != 8 || memcmp(out, "reserved", 8) != 0) : (n != 0 || !untouched(out, sizeof out))) bad++;
        memset(out, 0xAA, sizeof out);
        n = ravine_host_extension_files_check(U8("/e/ext.json"), 11, U8("{}"), 2, out, 4);
        if (n != (refused ? 8u : 0u) || !untouched(out, sizeof out)) bad++;
        n = ravine_host_hosts_infer_name(U8("me@atlas.example.com"), 20, out, sizeof out);
        if (refused ? (n != 0 || !untouched(out, sizeof out)) : (n != 5 || memcmp(out, "atlas", 5) != 0)) bad++;
        memset(out, 0xAA, sizeof out);
        n = ravine_host_version_info(out, sizeof out);
        if (refused ? n != 0 : (n != 5 || memcmp(out, "atlas", 5) != 0)) bad++;
        n = ravine_host_extension_refusal_about(U8("a.json"), 6, U8("{}"), 2, U8("badHost"), 7, NULL, 0, out, sizeof out);
        if (refused ? n != 0 : (n != 5 || memcmp(out, "atlas", 5) != 0)) bad++;
    }
    atomic_fetch_add(&g_race_bad, bad);
    return NULL;
}
#endif

static void test_client_wrappers(void) {
    uint8_t out[256];
    memset(out, 0xAA, sizeof out);
    const char *manifest = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"ext\",\"name\":\"Ext\",\"decoders\":[\"a.rvn\"]}";
    const size_t manifest_len = strlen(manifest);

#ifndef RAVINE_LINUX_WITH_CLIENT
    /* Built without libravine_client nothing can be checked: every check refuses, so that nothing
     * unchecked passes for valid, and no text comes back. */
    CHECK(ravine_linux_text_check(1, U8("STRIPE_KEY"), 10, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_host_text_check(1, U8("STRIPE_KEY"), 10, NULL, 0) == UINT64_MAX);
    CHECK(ravine_linux_text_check(1, NULL, 0, NULL, 0) == UINT64_MAX);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_host_extension_files_check(NULL, 0, NULL, 0, NULL, 0) == UINT64_MAX);
    CHECK(ravine_linux_hosts_infer_name(U8("me@atlas.example.com"), 20, out, sizeof out) == 0);
    CHECK(ravine_host_hosts_infer_name(U8("me@atlas.example.com"), 20, out, sizeof out) == 0);
    CHECK(ravine_linux_version_info(out, sizeof out) == 0 && ravine_host_version_info(out, sizeof out) == 0);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8("presets.hosts[0]"), 16, out, sizeof out) == 0);
    CHECK(ravine_host_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, NULL, 0, out, sizeof out) == 0);
    CHECK(untouched(out, sizeof out));
#else
    const char *refusal = "{\"error\":\"syntax\",\"file\":\"a.rvn\",\"about\":\"a.rvn, line 4: a field has no type\"}";
    const size_t refusal_len = strlen(refusal);
    const char *about = "acme.json, line 2 (badHost at presets.hosts[0]): the host is not one";
    const size_t about_len = strlen(about);
    const char *version = "{\"version\":\"1.2.3\",\"protocol\":10,\"min_protocol\":9,\"versions\":[9,10]}";
    const size_t version_len = strlen(version);
    uint64_t n = 0;
    g_mock_record = true;

    /* text_check: 0 for valid text, with or without a place for the reason. */
    mock_answers(RAVINE_OK, NULL, NULL);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_ENV_VAR, U8("STRIPE_KEY"), 10, out, sizeof out) == 0);
    CHECK(g_mock_seen_kind == RAVINE_TEXT_ENV_VAR && mock_saw(0, "STRIPE_KEY") && untouched(out, sizeof out));
    CHECK(ravine_host_text_check(RAVINE_TEXT_LINK, U8("https://example.com"), 19, NULL, 0) == 0);
    CHECK(g_mock_seen_kind == RAVINE_TEXT_LINK && mock_saw(0, "https://example.com"));
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, NULL, 0, out, sizeof out) == 0 && mock_saw(0, ""));
    /* The bytes go as they are, for as long as they are said to be. */
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8("a\0b\xFF"), 4, out, sizeof out) == 0);
    CHECK(g_mock_seen_len[0] == 4 && memcmp(g_mock_seen[0], "a\0b\xFF", 4) == 0);

    /* A refusal: its reason and its length, the length alone where the reason does not fit, never 0. */
    mock_answers(RAVINE_INVALID_INPUT, "reserved", NULL);
    n = ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, sizeof out);
    CHECK(n == 8 && memcmp(out, "reserved", 8) == 0 && untouched(out + 8, sizeof out - 8));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_host_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, 8) == 8);
    CHECK(memcmp(out, "reserved", 8) == 0 && untouched(out + 8, sizeof out - 8));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, 7) == 8);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, 3) == 8);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, out, 0) == 8);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_GUEST_PATH, U8(".ravine/x"), 9, NULL, 0) == 8);
    CHECK(untouched(out, sizeof out));
    /* A refusal that gives no reason, and a failure of any other kind, are not "valid" either. */
    mock_answers(RAVINE_INVALID_INPUT, NULL, NULL);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_ENV_VAR, U8("x"), 1, out, sizeof out) == UINT64_MAX);
    mock_answers(RAVINE_INVALID_INPUT, "", NULL);
    CHECK(ravine_linux_text_check(RAVINE_TEXT_ENV_VAR, U8("x"), 1, out, sizeof out) == UINT64_MAX);
    mock_answers(RAVINE_INVALID_ARGUMENT, "unknown kind", NULL);
    CHECK(ravine_linux_text_check(0, U8("x"), 1, out, sizeof out) == UINT64_MAX && g_mock_seen_kind == 0);
    mock_answers(RAVINE_OUT_OF_MEMORY, NULL, NULL);
    CHECK(ravine_host_text_check(RAVINE_TEXT_ENV_VAR, U8("x"), 1, NULL, 0) == UINT64_MAX);
    CHECK(untouched(out, sizeof out) && atomic_load(&g_mock_live_bufs) == 0);

    /* hosts_infer_name: the name whole, or nothing. */
    mock_answers(RAVINE_OK, NULL, "atlas");
    n = ravine_linux_hosts_infer_name(U8("me@atlas.example.com"), 20, out, sizeof out);
    CHECK(n == 5 && memcmp(out, "atlas", 5) == 0 && untouched(out + 5, sizeof out - 5));
    CHECK(mock_saw(0, "me@atlas.example.com"));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_host_hosts_infer_name(U8("me@atlas.example.com"), 20, out, 5) == 5 && memcmp(out, "atlas", 5) == 0);
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_hosts_infer_name(U8("me@atlas.example.com"), 20, out, 4) == 0 && untouched(out, sizeof out));
    CHECK(ravine_linux_hosts_infer_name(NULL, 0, out, sizeof out) == 5 && mock_saw(0, ""));
    memset(out, 0xAA, sizeof out);
    mock_answers(RAVINE_OK, NULL, NULL);
    CHECK(ravine_linux_hosts_infer_name(U8("!!!"), 3, out, sizeof out) == 0);
    mock_answers(RAVINE_OK, NULL, "");
    CHECK(ravine_linux_hosts_infer_name(U8("!!!"), 3, out, sizeof out) == 0);
    mock_answers(RAVINE_INVALID_INPUT, "not a target", NULL);
    CHECK(ravine_linux_hosts_infer_name(U8("!!!"), 3, out, sizeof out) == 0);
    CHECK(untouched(out, sizeof out) && atomic_load(&g_mock_live_bufs) == 0);

    /* version_info */
    mock_answers(RAVINE_OK, NULL, version);
    n = ravine_linux_version_info(out, sizeof out);
    CHECK(n == version_len && memcmp(out, version, version_len) == 0 && untouched(out + n, sizeof out - n));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_host_version_info(out, version_len) == version_len);
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_version_info(out, version_len - 1u) == 0 && ravine_linux_version_info(out, 4) == 0);
    mock_answers(RAVINE_OUT_OF_MEMORY, "no memory", NULL);
    CHECK(ravine_linux_version_info(out, sizeof out) == 0);
    CHECK(untouched(out, sizeof out) && atomic_load(&g_mock_live_bufs) == 0);

    /* extension_files_check: as text_check, with the refusal as JSON. */
    mock_answers(RAVINE_OK, NULL, NULL);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, sizeof out) == 0);
    CHECK(mock_saw(0, "/e/ext.json") && mock_saw(1, manifest) && untouched(out, sizeof out));
    CHECK(ravine_host_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, NULL, 0) == 0);
    mock_answers(RAVINE_INVALID_INPUT, refusal, NULL);
    n = ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, sizeof out);
    CHECK(n == refusal_len && memcmp(out, refusal, refusal_len) == 0 && untouched(out + n, sizeof out - n));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_host_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, 4) == refusal_len);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, refusal_len - 1u) == refusal_len);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, NULL, 0) == refusal_len);
    CHECK(untouched(out, sizeof out));
    mock_answers(RAVINE_INVALID_INPUT, NULL, NULL);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, sizeof out) == UINT64_MAX);
    mock_answers(RAVINE_INVALID_ARGUMENT, "not a path", NULL);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, out, sizeof out) == UINT64_MAX);
    CHECK(untouched(out, sizeof out) && atomic_load(&g_mock_live_bufs) == 0);

    /* extension_refusal_about: the sentence whole, or nothing. */
    mock_answers(RAVINE_OK, NULL, about);
    n = ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8("presets.hosts[0]"), 16, out, sizeof out);
    CHECK(n == about_len && memcmp(out, about, about_len) == 0 && untouched(out + n, sizeof out - n));
    CHECK(mock_saw(0, "acme.json") && mock_saw(1, manifest) && mock_saw(2, "badHost") && mock_saw(3, "presets.hosts[0]"));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_host_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, NULL, 0, out, about_len) == about_len);
    CHECK(mock_saw(3, ""));
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8(""), 0, out, about_len - 1u) == 0);
    mock_answers(RAVINE_OK, NULL, NULL);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("unknownReason"), 13, U8(""), 0, out, sizeof out) == 0);
    mock_answers(RAVINE_INVALID_ARGUMENT, "not UTF-8", NULL);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8(""), 0, out, sizeof out) == 0);
    CHECK(untouched(out, sizeof out) && atomic_load(&g_mock_live_bufs) == 0);

    /* From several threads at once, refused and then accepted: every answer is whole, and every
     * buffer the library handed out is given back. */
    g_mock_record = false;
    for (uintptr_t refused = 0; refused < 2; refused++) {
        if (refused) mock_answers(RAVINE_INVALID_INPUT, "reserved", NULL);
        else mock_answers(RAVINE_OK, NULL, "atlas");
        enum { RACERS = 4 };
        pthread_t racers[RACERS];
        uint32_t racing = 0;
        int calls_at_start = atomic_load(&g_mock_client_calls);
        atomic_store(&g_race_go, 0);
        atomic_store(&g_race_bad, 0);
        for (; racing < RACERS; racing++) {
            if (pthread_create(&racers[racing], NULL, client_wrapper_racer, (void *)refused) != 0) break;
        }
        CHECK(racing == RACERS);
        atomic_store(&g_race_go, 1);
        for (uint32_t i = 0; i < racing; i++) pthread_join(racers[i], NULL);
        CHECK(atomic_load(&g_race_bad) == 0);
        CHECK(atomic_load(&g_mock_client_calls) - calls_at_start == (int)racing * 300 * 5);
        CHECK(atomic_load(&g_mock_live_bufs) == 0);
    }
    g_mock_record = true;
    mock_answers(RAVINE_OK, NULL, "atlas");
    int calls_before = atomic_load(&g_mock_client_calls);
#endif

    /* What no build takes: a length without bytes, or a place of some size that is no place. The
     * library is not asked. */
    memset(out, 0xAA, sizeof out);
    CHECK(ravine_linux_text_check(UINT32_MAX, U8("x"), 1, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_linux_text_check((uint32_t)INT32_MAX + 1u, U8("x"), 1, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_linux_text_check(1, NULL, 5, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_host_text_check(1, U8("FOO"), 3, NULL, 16) == UINT64_MAX);
    CHECK(ravine_linux_hosts_infer_name(NULL, 5, out, sizeof out) == 0);
    CHECK(ravine_linux_hosts_infer_name(U8("me@dev.example.com"), 18, NULL, sizeof out) == 0);
    CHECK(ravine_host_hosts_infer_name(U8("me@dev.example.com"), 18, out, 0) == 0);
    CHECK(ravine_linux_version_info(NULL, sizeof out) == 0 && ravine_host_version_info(out, 0) == 0);
    CHECK(ravine_linux_version_info(NULL, 0) == 0);
    CHECK(ravine_linux_extension_files_check(NULL, 3, U8(manifest), manifest_len, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_linux_extension_files_check(U8("/e/ext.json"), 11, NULL, 3, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_host_extension_files_check(U8("/e/ext.json"), 11, U8(manifest), manifest_len, NULL, sizeof out) == UINT64_MAX);
    CHECK(ravine_linux_extension_refusal_about(
        NULL, 2, U8(manifest), manifest_len, U8("badHost"), 7, U8(""), 0, out, sizeof out) == 0);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, NULL, 2, U8("badHost"), 7, U8(""), 0, out, sizeof out) == 0);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, NULL, 7, U8(""), 0, out, sizeof out) == 0);
    CHECK(ravine_linux_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, NULL, 1, out, sizeof out) == 0);
    CHECK(ravine_host_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8(""), 0, NULL, sizeof out) == 0);
    CHECK(ravine_host_extension_refusal_about(
        U8("acme.json"), 9, U8(manifest), manifest_len, U8("badHost"), 7, U8(""), 0, out, 0) == 0);
    CHECK(untouched(out, sizeof out));
#ifdef RAVINE_LINUX_WITH_CLIENT
    CHECK(atomic_load(&g_mock_client_calls) == calls_before && atomic_load(&g_mock_live_bufs) == 0);
    mock_answers(RAVINE_OK, NULL, NULL);
#endif
}

#undef U8

static void test_wave_c_linux_regressions(int wake_r, int wake_w) {
    /* H1: rv_linux_json_append_str and ravine_linux_preview_open reject NULL with non-zero len. */
    {
        char jbuf[64];
        size_t jpos = 0;
        CHECK(!rv_linux_json_append_str(jbuf, sizeof jbuf, &jpos, NULL, 16));
        jpos = 0;
        CHECK(rv_linux_json_append_str(jbuf, sizeof jbuf, &jpos, NULL, 0));
        CHECK(jpos == 2 && strcmp(jbuf, "\"\"") == 0);

        const uint8_t store[37] = "08566743-0445-81ef-bc95-87b75daf5680";
        const uint8_t key[65] = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        uint32_t ports[] = { (3000u << 16) | 49152u };
        const char *url = "http://3000.c7.localhost:49152/";
        CHECK(ravine_linux_preview_open(
            77, 7, store, 36, 44444, key, 64, ports, 1, NULL, 64,
            (const uint8_t *)url, strlen(url)) == 0);
    }

    /* H3: sigusr1_handler preserves errno even when the wake pipe is full (EAGAIN). */
    {
        drain_events();
        char drain_b[256];
        while (read(wake_r, drain_b, sizeof drain_b) > 0) {}

        int wflags = fcntl(wake_w, F_GETFL);
        CHECK(wflags >= 0);
        if (wflags >= 0) (void)fcntl(wake_w, F_SETFL, wflags | O_NONBLOCK);
        uint8_t fill[4096];
        memset(fill, 0x55, sizeof fill);
        while (write(wake_w, fill, sizeof fill) > 0) {}
        while (write(wake_w, fill, 1) > 0) {}
        /* Confirm wake pipe is truly full (EAGAIN). */
        errno = 0;
        ssize_t probe = write(wake_w, fill, 1);
        CHECK(probe < 0 && (errno == EAGAIN || errno == EWOULDBLOCK));

        errno = ENOENT;
        CHECK(raise(SIGUSR1) == 0);
        int after_errno = errno;
        CHECK(after_errno == ENOENT);

        while (read(wake_r, drain_b, sizeof drain_b) > 0) {}
        if (wflags >= 0) (void)fcntl(wake_w, F_SETFL, wflags);
        (void)ravine_linux_service_sigusr1();
    }

    /* M2: Caller-managed install_menus(wake_fd) must write 0 spurious wake bytes during multi-event drain. */
    {
        drain_events();
        char b[64];
        while (read(wake_r, b, sizeof b) > 0) {}
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 10));
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 11));
        CHECK(ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, 12));
        CHECK(read(wake_r, b, sizeof b) == 1);
        CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 10));
        CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 11));
        CHECK(next_event_is(RAVINE_LINUX_PANE_KEY, 12));
        CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
        struct pollfd pfd = { .fd = wake_r, .events = POLLIN, .revents = 0 };
        CHECK(poll(&pfd, 1, 0) == 0);
    }

    /* H7: content_rules blocks localhost.., *.local, 169.254.*, and skips zero guest/host ports. */
    {
        uint32_t ports[] = { (0u << 16) | 8080u, (3000u << 16) | 0u, 0u, (3000u << 16) | 49152u };
        char rules[8192];
        size_t rlen = ravine_linux_preview_content_rules(7, ports, 4, rules, sizeof rules);
        CHECK(rlen > 0);
        CHECK(strstr(rules, "localhost\\\\.*[:/]") != NULL);
        CHECK(strstr(rules, "\\\\.local\\\\.*[:/]") != NULL);
        CHECK(strstr(rules, "169\\\\.254\\\\.") != NULL);
        CHECK(strstr(rules, "://0\\\\.c7\\\\.localhost") == NULL);
        CHECK(strstr(rules, ":0[/?#]") == NULL);
    }

    /* H5 + L5: Fail closed on allow overflow / broken pipe; ensure_dir_private rejects 0777 dir;
     * deep 40-level cache tree is completely removed on sweep. */
    {
        char dir[PATH_MAX];
        CHECK(make_temp_dir(dir, "wavec_prev"));
        setenv("RAVINE_DATA", dir, 1);

        const uint8_t store[37] = "08566743-0445-81ef-bc95-87b75daf5680";
        const uint8_t key[65] = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        uint32_t ports[] = { (3000u << 16) | 49152u };
        const char *url = "http://3000.c7.localhost:49152/";

        char helper_sh[PATH_MAX], close_stdin_sh[PATH_MAX], closed_mark[PATH_MAX], log_file[PATH_MAX], pid_file[PATH_MAX];
        snprintf(helper_sh, sizeof helper_sh, "%s/helper.sh", dir);
        snprintf(close_stdin_sh, sizeof close_stdin_sh, "%s/close_stdin.sh", dir);
        snprintf(closed_mark, sizeof closed_mark, "%s/stdin_closed", dir);
        snprintf(log_file, sizeof log_file, "%s/helper.log", dir);
        snprintf(pid_file, sizeof pid_file, "%s/helper.pid", dir);

        char hbody[PATH_MAX * 3];
        snprintf(hbody, sizeof hbody,
            "#!/bin/sh\nexec '%s' --preview-helper '%s' '%s' 0\n", g_self_exe, log_file, pid_file);
        CHECK(write_file_mode(helper_sh, hbody, 0700));
        char csbody[PATH_MAX * 2];
        snprintf(csbody, sizeof csbody,
            "#!/bin/sh\nIFS= read -r _line\nexec <&-\ntouch '%s'\nsleep 30\n", closed_mark);
        CHECK(write_file_mode(close_stdin_sh, csbody, 0700));

        /* L5: Pre-existing 0777 storage dir must be rejected by ensure_dir_private. */
        char stores_root[PATH_MAX], bad_store_dir[PATH_MAX];
        snprintf(stores_root, sizeof stores_root, "%s/preview-stores", dir);
        snprintf(bad_store_dir, sizeof bad_store_dir, "%s/%s", stores_root, (const char *)store);
        CHECK(mkdir(stores_root, 0700) == 0);
        CHECK(mkdir(bad_store_dir, 0700) == 0);
        CHECK(chmod(bad_store_dir, 0777) == 0);
        setenv("RAVINE_PREVIEW_BIN", helper_sh, 1);
        CHECK(ravine_linux_preview_open(70, 7, store, 36, 49152, key, 64, ports, 1,
            (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
        CHECK(chmod(bad_store_dir, 0700) == 0);

        /* H5a: Overflowing 16 KiB content_rules on allow must fail closed and post PREVIEW_CLOSED. */
        drain_events();
        CHECK(ravine_linux_preview_open(71, 7, store, 36, 49152, key, 64, ports, 1,
            (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
        CHECK(wait_for_file(pid_file, 3000));
        uint32_t huge_ports[300];
        for (uint32_t i = 0; i < 300; i++) huge_ports[i] = ((3000u + i) << 16) | (40000u + i);
        ravine_linux_preview_allow(71, huge_ports, 300);
        CHECK(ravine_linux_preview_count() == 0);
        CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 71));

        /* H5b: Broken ctrl_fd pipe on allow fails closed and posts PREVIEW_CLOSED. */
        setenv("RAVINE_PREVIEW_BIN", close_stdin_sh, 1);
        drain_events();
        unlink(closed_mark);
        CHECK(ravine_linux_preview_open(72, 7, store, 36, 49152, key, 64, ports, 1,
            (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
        CHECK(wait_for_file(closed_mark, 3000));
        ravine_linux_preview_allow(72, ports, 1);
        CHECK(ravine_linux_preview_count() == 0);
        CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 72));

        /* H5c: Broken ctrl_fd pipe on navigate fails closed, returns 0, and posts PREVIEW_CLOSED. */
        drain_events();
        unlink(closed_mark);
        CHECK(ravine_linux_preview_open(73, 7, store, 36, 49152, key, 64, ports, 1,
            (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
        CHECK(wait_for_file(closed_mark, 3000));
        CHECK(ravine_linux_preview_open(73, 7, store, 36, 49152, key, 64, ports, 1,
            (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
        CHECK(ravine_linux_preview_count() == 0);
        CHECK(next_event_is(RAVINE_LINUX_PREVIEW_CLOSED, 73));

        /* L5: 40-level nested directory tree inside an unkept store is completely swept. */
        char deep_dir[PATH_MAX];
        snprintf(deep_dir, sizeof deep_dir, "%s/00000000-0000-8000-8000-000000000040", stores_root);
        CHECK(mkdir(deep_dir, 0700) == 0);
        char cur[PATH_MAX];
        snprintf(cur, sizeof cur, "%s", deep_dir);
        for (int depth = 0; depth < 40; depth++) {
            size_t cl = strlen(cur);
            snprintf(cur + cl, sizeof cur - cl, "/d");
            CHECK(mkdir(cur, 0700) == 0);
        }
        char leaf[PATH_MAX];
        snprintf(leaf, sizeof leaf, "%s/f", cur);
        CHECK(write_file_mode(leaf, "x", 0600));
        ravine_linux_preview_sweep(NULL, 0);
        CHECK(access(deep_dir, F_OK) != 0);

        unsetenv("RAVINE_PREVIEW_BIN");
        unsetenv("RAVINE_DATA");
        rm_rf(dir);
    }

    /* M11: trim_utf8_prefix strips stray trailing continuation bytes at the 127-byte menu name cap. */
    {
        uint64_t ids[2] = { 101, 102 };
        uint8_t names[300];
        size_t pos = 0;
        /* Name 1: 122 'a' + 4-byte emoji (126) + stray 0x80 (127) + "XYZ" -> must trim to 126 (valid UTF-8). */
        memset(names + pos, 'a', 122); pos += 122;
        names[pos++] = 0xF0; names[pos++] = 0x9F; names[pos++] = 0x98; names[pos++] = 0x80;
        names[pos++] = 0x80; names[pos++] = 'X'; names[pos++] = 'Y'; names[pos++] = '\n';
        /* Name 2: 123 'b' + four stray 0x80 (127) + "Z" -> must trim to 123 (valid UTF-8). */
        memset(names + pos, 'b', 123); pos += 123;
        names[pos++] = 0x80; names[pos++] = 0x80; names[pos++] = 0x80; names[pos++] = 0x80;
        names[pos++] = 'Z';

        ravine_linux_set_menus(ids, 2, names, pos, 0);
        RavineLinuxMenuItem items[2];
        CHECK(ravine_linux_get_menus(items, 2, NULL) == 2);
        CHECK(strlen(items[0].name) == 126 && is_valid_utf8_bytes((const uint8_t *)items[0].name, strlen(items[0].name)));
        CHECK(strlen(items[1].name) == 123 && is_valid_utf8_bytes((const uint8_t *)items[1].name, strlen(items[1].name)));
        ravine_linux_set_menus(NULL, 0, NULL, 0, 0);
    }

    /* M12: Stale prefs.conf.tmp.<pid> does not lock out save_prefs, and CRLF prefs.conf parses cleanly. */
    {
        char cfg[PATH_MAX], rdir[PATH_MAX], stale[PATH_MAX], prefs[PATH_MAX];
        CHECK(make_temp_dir(cfg, "wavec_prefs"));
        snprintf(rdir, sizeof rdir, "%s/ravine", cfg);
        snprintf(prefs, sizeof prefs, "%s/prefs.conf", rdir);
        snprintf(stale, sizeof stale, "%s/prefs.conf.tmp.%ld", rdir, (long)getpid());
        CHECK(mkdir(rdir, 0700) == 0);
        CHECK(write_file_mode(stale, "stale", 0600));
        setenv("XDG_CONFIG_HOME", cfg, 1);

        ravine_linux_keep_quit_choice(1);
        char *saved = read_entire_file(prefs, NULL);
        CHECK(saved != NULL && strstr(saved, "quit_behavior=keep_running") != NULL);
        free(saved);

        /* CRLF prefs.conf read by a fresh child process via history_in_fresh_process. */
        CHECK(write_file_mode(prefs,
            "appearance=light\r\nquit_behavior=stop_computers\r\nhistory_height=290\r\nhistory_auto=false\r\n", 0600));
        CHECK(history_in_fresh_process("-", "290"));
        unsetenv("XDG_CONFIG_HOME");
        rm_rf(cfg);
    }

    /* L6: Linux SIGUSR1 JSON includes connected, waiting, computers, materials. */
    {
        char dir[PATH_MAX], trace_file[PATH_MAX];
        CHECK(make_temp_dir(dir, "wavec_usr1"));
        snprintf(trace_file, sizeof trace_file, "%s/trace.jsonl", dir);
        setenv("RAVINE_TRACE", "full", 1);
        setenv("RAVINE_TRACE_FILE", trace_file, 1);
        rv_trace_reset_for_test();
        const uint64_t cids[2] = { 1, 2 };
        const char *cnames = "alpha-box\nbeta-box";
        ravine_linux_set_menus(cids, 2, (const uint8_t *)cnames, strlen(cnames), 0);
        ravine_linux_set_status_item(3, true);
        rv_linux_sleep_ms(1050);
        trigger_sigusr1();
        char *txt = read_entire_file(trace_file, NULL);
        CHECK(txt != NULL);
        if (txt) {
            CHECK(strstr(txt, "\"computers\":[\"alpha-box\",\"beta-box\"]") != NULL);
            CHECK(strstr(txt, "\"connected\":true") != NULL);
            CHECK(strstr(txt, "\"materials\":\"wgsl\"") != NULL);
            CHECK(strstr(txt, "\"waiting\":3") != NULL);
            free(txt);
        }
        ravine_linux_set_menus(NULL, 0, NULL, 0, 0);
        ravine_linux_set_status_item(0, false);
        unsetenv("RAVINE_TRACE");
        unsetenv("RAVINE_TRACE_FILE");
        rv_trace_reset_for_test();
        rm_rf(dir);
    }

#if defined(__linux__) && defined(MADV_WIPEONFORK)
    /* M1: Linux secret mmap pages are wiped on fork() via MADV_WIPEONFORK. */
    {
        const uint8_t sec[] = "super-secret-wipe-on-fork-token";
        ravine_linux_secret_show(99, 0, 0, 200, 28, true);
        CHECK(ravine_linux_secret_insert(99, sec, sizeof(sec) - 1u));
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            uint8_t got[64];
            memset(got, 0x5A, sizeof got);
            uint64_t glen = 0;
            uint32_t ok = ravine_linux_secret_take(99, got, sizeof got, &glen);
            /* Under MADV_WIPEONFORK, the mmap page is zero-filled in the child, so got must NOT contain sec! */
            bool wiped = (ok == 1u && glen == sizeof(sec) - 1u && memcmp(got, sec, sizeof(sec) - 1u) != 0);
            for (size_t i = 0; wiped && i < glen; i++) {
                if (got[i] != 0) wiped = false;
            }
            _exit(wiped ? 0 : 1);
        }
        int st = 0;
        while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
        CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 0);
        ravine_linux_secret_hide(99);
    }
#endif
}

static void test_open_events(void) {
    int32_t fd = ravine_host_open_events();
    CHECK(fd >= 0 && ravine_linux_open_events() == fd);
    drain_events();
    struct pollfd waited = { .fd = fd, .events = POLLIN, .revents = 0 };
    CHECK(poll(&waited, 1, 0) == 0);
    CHECK(ravine_linux_push_event(RAVINE_LINUX_REOPEN, 0));
    CHECK(ravine_linux_push_event(RAVINE_LINUX_SETTINGS, 0));
    CHECK(poll(&waited, 1, 0) == 1);
    CHECK(next_event_is(RAVINE_LINUX_REOPEN, 0));
    CHECK(next_event_is(RAVINE_LINUX_SETTINGS, 0));
    CHECK(next_event_is(RAVINE_LINUX_NONE, 0));
    CHECK(poll(&waited, 1, 0) == 0);
}

static void test_dst_utc_offset_at(void) {
    const char *prev_tz = getenv("TZ");
    char saved[128] = { 0 };
    if (prev_tz) snprintf(saved, sizeof saved, "%s", prev_tz);

    /* POSIX TZ rule for US Eastern (EST5EDT,M3.2.0/2,M11.1.0/2) works even on minimal containers without tzdata. */
    setenv("TZ", "EST5EDT,M3.2.0/2,M11.1.0/2", 1);
    tzset();
    /* 2026-01-15 12:00:00 UTC (EST = -18000s) vs 2026-07-15 12:00:00 UTC (EDT = -14400s). */
    CHECK(ravine_linux_utc_offset_at(1768478400LL) == -18000);
    CHECK(ravine_linux_utc_offset_at(1784116800LL) == -14400);
    CHECK(ravine_host_utc_offset_at(1772953199LL) == -18000);
    CHECK(ravine_host_utc_offset_at(1772953200LL) == -14400);
    CHECK(ravine_host_utc_offset_at(1793512799LL) == -14400);
    CHECK(ravine_host_utc_offset_at(1793512800LL) == -18000);

    setenv("TZ", "UTC0", 1);
    tzset();
    CHECK(ravine_linux_utc_offset_at(0) == 0);

    if (prev_tz) setenv("TZ", saved, 1);
    else unsetenv("TZ");
    tzset();

    /* Finding B regression: inherited SIGCHLD == SIG_IGN must fail closed on non-zero recipe exit. */
    char tmp_tpl[] = "/tmp/ravine-r3-chld-XXXXXX";
    char *tdir = mkdtemp(tmp_tpl);
    CHECK(tdir != NULL);
    if (tdir) {
        char fscript[PATH_MAX];
        snprintf(fscript, sizeof fscript, "%s/fail7.sh", tdir);
        CHECK(write_file_mode(fscript, "#!/bin/sh\nexit 7\n", 0700));
        setenv("RAVINE_CLI_BIN", fscript, 1);
        drain_events();
        struct sigaction prev_chld = { 0 }, ign_chld = { 0 };
        ign_chld.sa_handler = SIG_IGN;
        CHECK(sigaction(SIGCHLD, &ign_chld, &prev_chld) == 0);
        CHECK(ravine_linux_run_recipe(
            (const uint8_t *)fscript, strlen(fscript),
            (const uint8_t *)tdir, strlen(tdir),
            (const uint8_t *)"dev", 3,
            (const uint8_t *)"", 0,
            (const uint8_t *)"box", 3,
            (const uint8_t *)"isolated", 8) == 1);
        uint64_t arg = 99;
        CHECK(wait_for_event(RAVINE_LINUX_RECIPE_DONE, &arg, 5000) && arg == 0);
        CHECK(ravine_linux_recipe_is_running() == 0);
        CHECK(sigaction(SIGCHLD, &prev_chld, NULL) == 0);
        unsetenv("RAVINE_CLI_BIN");
        rm_rf(tdir);
    }
}

int main(int argc, char **argv) {
    resolve_self_exe(argc > 0 ? argv[0] : NULL);

    if (argc == 4 && strcmp(argv[1], "--fork-race") == 0) {
        return subproc_fork_race(argv[2], atoi(argv[3]));
    }
    if (argc == 4 && strcmp(argv[1], "--starve") == 0) {
        return subproc_starve(atoi(argv[2]), argv[3]);
    }
    if (argc == 5 && strcmp(argv[1], "--preview-helper") == 0) {
        return subproc_preview_helper(argv[2], argv[3], atoi(argv[4]));
    }
    if (argc == 3 && strcmp(argv[1], "--cloexec-stdio") == 0) {
        return subproc_cloexec_stdio(argv[2]);
    }
    if (argc == 4 && strcmp(argv[1], "--history") == 0) {
        return subproc_history(argv[2], argv[3]);
    }

    const char *session_bus = getenv("DBUS_SESSION_BUS_ADDRESS");
    g_no_sleep_watch = !session_bus || session_bus[0] == '\0';
#if !defined(__linux__)
    g_no_sleep_watch = true;
#endif

    int wake[2] = { -1, -1 };
    CHECK(rv_linux_pipe_cloexec(wake) == 0);
    int flags = fcntl(wake[0], F_GETFL);
    CHECK(flags >= 0 && fcntl(wake[0], F_SETFL, flags | O_NONBLOCK) == 0);
    CHECK(ravine_linux_install_menus(wake[1]) == 1 && ravine_linux_install_menus(wake[1]) == 1);
    uint64_t init_arg = 0;
    CHECK(ravine_linux_poll_event(&init_arg) == RAVINE_LINUX_APPEARANCE);

#define RUN_TEST(fn) do { \
    int was = g_failed; \
    fn; \
    printf("%-4s %s\n", was == g_failed ? "ok" : "FAIL", #fn); \
} while (0)

    RUN_TEST(test_abi_and_wgsl_parity());
    RUN_TEST(test_abi_full_parity());
    RUN_TEST(test_event_ring_and_wake(wake[0], wake[1]));
    RUN_TEST(test_lifecycle_events(wake[0]));
    RUN_TEST(test_secret_buffer());
    RUN_TEST(test_secret_memory_not_locked());
    RUN_TEST(test_text_pane());
    RUN_TEST(test_text_pane_styled());
    RUN_TEST(test_sigusr1_dump());
    RUN_TEST(test_trace_mask());
    RUN_TEST(test_trace_stream());
    RUN_TEST(test_trace_secret());
    RUN_TEST(test_trace_dump());
    RUN_TEST(test_trace_dump_each_invariant());
    RUN_TEST(test_trace_dump_elsewhere(wake[0]));
    RUN_TEST(test_trace_orphan());
    RUN_TEST(test_trace_queue());
    RUN_TEST(test_recipe_basic_and_tail());
    RUN_TEST(test_recipe_timeouts_and_deadline());
    RUN_TEST(test_recipe_stop());
    RUN_TEST(test_recipe_fork_race());
    RUN_TEST(test_recipe_emfile_starvation());
    RUN_TEST(test_preview_protocol_and_lifecycle());
    RUN_TEST(test_preview_exit_wakes(wake[0]));
    RUN_TEST(test_desktop_host_misc());
    RUN_TEST(test_audit_regressions());
    RUN_TEST(test_unconnected_engine());
    RUN_TEST(test_client_wrappers());
    RUN_TEST(test_history_height());
    RUN_TEST(test_wave_c_linux_regressions(wake[0], wake[1]));
    RUN_TEST(test_dst_utc_offset_at());
    RUN_TEST(test_open_events());
    RUN_TEST(test_preview_exit_wakes(ravine_linux_open_events()));

    close(wake[0]);
    close(wake[1]);

    printf("%d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0 ? 1 : 0;
}
