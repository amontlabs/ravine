/*
 * shell_shim_linux.c: Linux desktop host shim core (ui-blood/linux/).
 *
 * Implements:
 *   - Bounded 256-entry event ring buffer with appearance and sleep/wake/active coalescing,
 *     must-arrive eviction, and wake descriptor (eventfd on Linux, pipe fallback on POSIX)
 *   - The flight recorder: events kept in memory and streamed to a file that rotates, and one-line
 *     JSON dumps of it and of the windows (0600, O_NOFOLLOW, fstat-verified, strictly no secrets or
 *     user text), which an async-signal-safe SIGUSR1 handler asks the main thread for once a second
 *   - org.freedesktop.portal.Settings (color-scheme, contrast, reduced-motion) and
 *     org.kde.StatusNotifierItem tray bridge via runtime dlopen("libsystemd.so.0") with
 *     clean headless fallback
 *   - org.freedesktop.login1 PrepareForSleep watcher on the system bus (same dlopen, own thread)
 *     and the sleep/wake/active hooks the windowing host and the tests call
 *   - Detached ravine-engine launcher (setsid, lock check, private 0600 log, env whitelist,
 *     and ravine_launcher_resolve wire JSON / direct libravine_client hooks when linked), the
 *     unconnected-engine handle behind engine_answered / stop_unconnected_engine
 *   - Buffer-safe wrappers over the stateless libravine_client checks
 *   - Font directory registration (dlopen libfontconfig.so.1 on Linux), custom WGSL materials
 *     registration hook, XDG folders/prefs persistence, wall clock, and keyboard layout probe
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

#include "ravine_linux_internal.h"

#ifdef RAVINE_LINUX_WITH_CLIENT
#  include "../../engine/include/ravine_client.h"
#endif

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <inttypes.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(__linux__)
#  include <dlfcn.h>
#  include <sys/eventfd.h>
#  include <sys/syscall.h>
#endif
#if defined(__APPLE__)
#  include <mach-o/dyld.h>
#endif

extern char **environ;

/* --------------------------------------------------------------------------
 * Shared low-level POSIX utilities
 * -------------------------------------------------------------------------- */

void rv_linux_secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
#if defined(__GNUC__) || defined(__clang__)
    __asm__ __volatile__("" : : "r"(ptr) : "memory");
#endif
}

int rv_linux_pipe_cloexec(int fds[2]) {
    fds[0] = -1;
    fds[1] = -1;
#if defined(__linux__)
    if (pipe2(fds, O_CLOEXEC) != 0) {
        fds[0] = -1;
        fds[1] = -1;
        return -1;
    }
    return 0;
#else
    if (pipe(fds) != 0) {
        fds[0] = -1;
        fds[1] = -1;
        return -1;
    }
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0) {
        int saved = errno;
        close(fds[0]);
        close(fds[1]);
        fds[0] = -1;
        fds[1] = -1;
        errno = saved;
        return -1;
    }
    return 0;
#endif
}

void rv_linux_sleep_ms(uint32_t ms) {
    struct timespec req;
    req.tv_sec = (time_t)(ms / 1000u);
    req.tv_nsec = (long)((ms % 1000u) * 1000000u);
    struct timespec rem;
    while (nanosleep(&req, &rem) < 0 && errno == EINTR) {
        req = rem;
    }
}

uint64_t rv_linux_mono_ns(void) {
    struct timespec ts;
#if defined(__APPLE__) && defined(CLOCK_MONOTONIC_RAW)
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    }
#endif
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    }
    return 0;
}

uint64_t rv_linux_awake_ms(void) {
    struct timespec ts;
#if defined(__APPLE__) && defined(CLOCK_UPTIME_RAW)
    if (clock_gettime(CLOCK_UPTIME_RAW, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
    }
#endif
    /* On Linux, CLOCK_MONOTONIC excludes system suspend time (CLOCK_BOOTTIME includes it). */
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
    }
    return 0;
}

/* Writes `len` bytes to `fd` without delivering SIGPIPE even when SIGPIPE is SIG_DFL.
 * When `timeout_ms > 0`, waits up to `timeout_ms` ms total for POLLOUT on EAGAIN/EWOULDBLOCK;
 * when `timeout_ms == 0`, returns immediately on EAGAIN. Returns true iff all `len` bytes were written. */
bool rv_linux_write_nosigpipe_timed(int fd, const uint8_t *buf, size_t len, int timeout_ms) {
    if (fd < 0 || (!buf && len > 0)) return false;
    if (len == 0) return true;

    uint64_t deadline = (timeout_ms > 0) ? (rv_linux_awake_ms() + (uint64_t)timeout_ms) : 0;

#if defined(F_SETNOSIGPIPE)
    (void)fcntl(fd, F_SETNOSIGPIPE, 1);
    size_t left = len;
    const uint8_t *p = buf;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n > 0) {
            p += (size_t)n;
            left -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && timeout_ms > 0) {
            uint64_t now = rv_linux_awake_ms();
            if (now >= deadline) break;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            int rem = (int)(deadline - now);
            int pr = poll(&pfd, 1, rem > 0 ? rem : 1);
            if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) break;
        } else {
            break;
        }
    }
    return left == 0;
#else
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLOUT;
    pfd.revents = 0;
    if (poll(&pfd, 1, 0) > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
        return false;
    }

    sigset_t pipe_set, old_set, pending_before;
    sigemptyset(&pipe_set);
    sigaddset(&pipe_set, SIGPIPE);
    sigemptyset(&pending_before);
    bool masked = (pthread_sigmask(SIG_BLOCK, &pipe_set, &old_set) == 0);
    bool was_pending = false;
    if (masked && sigpending(&pending_before) == 0) {
        was_pending = sigismember(&pending_before, SIGPIPE) == 1;
    }

    bool got_epipe = false;
    size_t left = len;
    const uint8_t *p = buf;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n > 0) {
            p += (size_t)n;
            left -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && timeout_ms > 0) {
            uint64_t now = rv_linux_awake_ms();
            if (now >= deadline) break;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int rem = (int)(deadline - now);
            int pr = poll(&pfd, 1, rem > 0 ? rem : 1);
            if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) break;
        } else {
            if (n < 0 && errno == EPIPE) got_epipe = true;
            break;
        }
    }

    if (masked) {
        if (got_epipe && !was_pending) {
            struct timespec zero = { 0, 0 };
            (void)sigtimedwait(&pipe_set, NULL, &zero);
        }
        (void)pthread_sigmask(SIG_SETMASK, &old_set, NULL);
    }
    return left == 0;
#endif
}

bool rv_linux_write_nosigpipe(int fd, const uint8_t *buf, size_t len) {
    return rv_linux_write_nosigpipe_timed(fd, buf, len, 0);
}

bool rv_linux_pgrp_has_live_members(pid_t pgid, pid_t zombie_leader) {
    if (pgid <= 1) return false;
    if (kill(-pgid, 0) != 0) return false;
#if defined(__linux__)
    if (zombie_leader > 1) {
        /* On Linux, kill(-pgid, 0) returns 0 while the unreaped zombie leader remains in pgid.
         * Scan /proc for any OTHER non-zombie process in pgid so teardown completes promptly
         * while keeping zombie_leader pinned against PID reuse until final waitpid(). */
        DIR *d = opendir("/proc");
        if (!d) return true;
        bool any = false;
        struct dirent *ent = NULL;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] < '1' || ent->d_name[0] > '9') continue;
            char *end = NULL;
            long pid = strtol(ent->d_name, &end, 10);
            if (!end || *end != '\0' || pid <= 1 || (pid_t)pid == zombie_leader) continue;
            char spath[64];
            snprintf(spath, sizeof spath, "/proc/%ld/stat", pid);
            int fd = open(spath, O_RDONLY | O_CLOEXEC);
            if (fd < 0) continue;
            char buf[512];
            ssize_t n = read(fd, buf, sizeof buf - 1);
            close(fd);
            if (n <= 0) continue;
            buf[n] = '\0';
            char *rparen = strrchr(buf, ')');
            if (!rparen || rparen[1] != ' ') continue;
            char state = rparen[2];
            long ppid = 0, pgrp = 0;
            if (sscanf(rparen + 3, " %ld %ld", &ppid, &pgrp) == 2) {
                if ((pid_t)pgrp == pgid && state != 'Z' && state != 'X') {
                    any = true;
                    break;
                }
            }
        }
        closedir(d);
        return any;
    }
#else
    /* On macOS/BSD, kill(-pgid, 0) returns -1 (EPERM/ESRCH) once only the zombie leader remains. */
    (void)zombie_leader;
#endif
    return true;
}

static size_t json_utf8_len(const uint8_t *p, size_t left) {
    if (left == 0) return 0;
    uint8_t lead = p[0];
    if (lead < 0x80u) return 1u;
    size_t want = (lead >= 0xC2u && lead <= 0xDFu) ? 2u
                : (lead >= 0xE0u && lead <= 0xEFu) ? 3u
                : (lead >= 0xF0u && lead <= 0xF4u) ? 4u : 0u;
    if (want == 0 || want > left) return 0;
    for (size_t i = 1; i < want; i++) {
        if ((p[i] & 0xC0u) != 0x80u) return 0;
    }
    if ((lead == 0xE0u && p[1] < 0xA0u) ||
        (lead == 0xEDu && p[1] > 0x9Fu) ||
        (lead == 0xF0u && p[1] < 0x90u) ||
        (lead == 0xF4u && p[1] > 0x8Fu)) {
        return 0;
    }
    return want;
}

bool rv_linux_json_append_raw(char *buf, size_t cap, size_t *pos, const char *raw) {
    if (!buf || !pos || !raw) return false;
    size_t n = strlen(raw);
    if (n >= cap || *pos > cap - 1u - n) return false;
    memcpy(buf + *pos, raw, n);
    *pos += n;
    buf[*pos] = '\0';
    return true;
}

bool rv_linux_json_append_str(char *buf, size_t cap, size_t *pos, const char *s, size_t len) {
    if (!s && len > 0) return false;
    if (!rv_linux_json_append_raw(buf, cap, pos, "\"")) return false;
    static const char hex[] = "0123456789abcdef";
    static const char repl[3] = { (char)0xEF, (char)0xBF, (char)0xBD };
    const uint8_t *bytes = (const uint8_t *)s;
    for (size_t i = 0; i < len;) {
        uint8_t c = bytes[i];
        char esc[7];
        const char *piece = NULL;
        size_t plen = 0;
        size_t advance = 1u;
        if (c == '"') {
            piece = "\\\"";
            plen = 2;
        } else if (c == '\\') {
            piece = "\\\\";
            plen = 2;
        } else if (c == '\b') {
            piece = "\\b";
            plen = 2;
        } else if (c == '\f') {
            piece = "\\f";
            plen = 2;
        } else if (c == '\n') {
            piece = "\\n";
            plen = 2;
        } else if (c == '\r') {
            piece = "\\r";
            plen = 2;
        } else if (c == '\t') {
            piece = "\\t";
            plen = 2;
        } else if (c < 0x20u) {
            esc[0] = '\\';
            esc[1] = 'u';
            esc[2] = '0';
            esc[3] = '0';
            esc[4] = hex[(c >> 4) & 0x0Fu];
            esc[5] = hex[c & 0x0Fu];
            esc[6] = '\0';
            piece = esc;
            plen = 6;
        } else if (c < 0x80u) {
            esc[0] = (char)c;
            piece = esc;
            plen = 1;
        } else {
            size_t ulen = json_utf8_len(bytes + i, len - i);
            if (ulen > 0) {
                piece = (const char *)(bytes + i);
                plen = ulen;
                advance = ulen;
            } else {
                piece = repl;
                plen = 3;
            }
        }
        if (plen >= cap || *pos > cap - 1u - plen) return false;
        memcpy(buf + *pos, piece, plen);
        *pos += plen;
        buf[*pos] = '\0';
        i += advance;
    }
    return rv_linux_json_append_raw(buf, cap, pos, "\"");
}

/* --------------------------------------------------------------------------
 * Detached threads
 * -------------------------------------------------------------------------- */

static _Atomic uint32_t g_refused_threads = 0;
static _Atomic int      g_refused_thread_error = 0;
static void           (*g_after_preview_poll_hook)(void *) = NULL;
static void            *g_after_preview_poll_ctx = NULL;

void rv_linux_set_after_preview_poll_hook_for_test(void (*fn)(void *), void *ctx) {
    rv_linux_lock();
    g_after_preview_poll_hook = fn;
    g_after_preview_poll_ctx = ctx;
    rv_linux_unlock();
}

/* For tests: the next `count` calls of rv_linux_start_detached start nothing and return `error`, as
 * pthread_create does with EAGAIN when the system has no room for one more thread. */
void rv_linux_refuse_threads_for_test(uint32_t count, int error) {
    atomic_store_explicit(&g_refused_thread_error, error != 0 ? error : EAGAIN, memory_order_release);
    atomic_store_explicit(&g_refused_threads, count, memory_order_release);
}

/* Starts `fn(arg)` on a detached thread. Returns 0, or the error pthread gave when it started none. */
int rv_linux_start_detached(void *(*fn)(void *), void *arg) {
    uint32_t left = atomic_load_explicit(&g_refused_threads, memory_order_acquire);
    while (left > 0) {
        if (atomic_compare_exchange_weak_explicit(
                &g_refused_threads, &left, left - 1u, memory_order_acq_rel, memory_order_acquire)) {
            return atomic_load_explicit(&g_refused_thread_error, memory_order_acquire);
        }
    }
    pthread_attr_t attr;
    int error = pthread_attr_init(&attr);
    if (error != 0) return error;
    (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    sigset_t usr1_set, old_set;
    sigemptyset(&usr1_set);
    sigaddset(&usr1_set, SIGUSR1);
    bool blocked = (pthread_sigmask(SIG_BLOCK, &usr1_set, &old_set) == 0);
    pthread_t thr;
    error = pthread_create(&thr, &attr, fn, arg);
    if (blocked) (void)pthread_sigmask(SIG_SETMASK, &old_set, NULL);
    pthread_attr_destroy(&attr);
    return error;
}

/* --------------------------------------------------------------------------
 * Event ring buffer and wake pipe / eventfd
 * -------------------------------------------------------------------------- */

enum {
    EVENT_CAP = 256
};

typedef struct {
    uint32_t kind;
    uint64_t arg;
} LinuxEvent;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static LinuxEvent      g_events[EVENT_CAP];
static uint32_t        g_first = 0;
static uint32_t        g_count = 0;
static int             g_wake = -1;
static int             g_waited_on = -1;
static bool            g_wake_is_eventfd = false;
static bool            g_installed = false;
static uint32_t        g_pending_quits = 0;
/* Events that found no room, or gave theirs to a later one, and how many of them the recorder counted. */
static _Atomic uint64_t g_lost = 0;
static _Atomic uint64_t g_lost_told = 0;
/* How many secret fields have the keyboard, known from what each says as it takes it and lets it go. */
static _Atomic int      g_secret_focus = 0;

/* Async-signal-safe packed (fd, is_efd) mirror of the wake descriptor for SIGUSR1. */
static const uint64_t   ASYNC_WAKE_NONE = UINT64_MAX;
static _Atomic uint64_t g_async_wake = UINT64_MAX;

static uint64_t pack_async_wake(int fd, bool is_efd) {
    if (fd < 0) return ASYNC_WAKE_NONE;
    return ((uint64_t)(uint32_t)fd) | ((uint64_t)(is_efd ? 1u : 0u) << 32);
}

void rv_linux_lock(void) {
    (void)pthread_mutex_lock(&g_lock);
}

void rv_linux_unlock(void) {
    (void)pthread_mutex_unlock(&g_lock);
}

uint32_t rv_linux_event_count_locked(void) {
    return g_count;
}

static void wake_write_fd(int fd, bool is_efd) {
    if (fd < 0) return;
    if (is_efd) {
        uint64_t one = 1;
        while (write(fd, &one, sizeof one) < 0 && errno == EINTR) {}
    } else {
        uint8_t byte = 1;
        rv_linux_write_nosigpipe(fd, &byte, 1);
    }
}

static void wake_locked(void) {
    wake_write_fd(g_wake, g_wake_is_eventfd);
}

/* Makes the wake descriptor readable with no event queued, for a thread that has seen something the
 * main thread reports from its next poll_event. Called with rv_linux_lock held, so that it never
 * writes to a descriptor install_menus has replaced. */
void rv_linux_wake_locked(void) {
    wake_locked();
}

void rv_linux_wake_signal_async_safe(void) {
    uint64_t packed = atomic_load_explicit(&g_async_wake, memory_order_acquire);
    if (packed == ASYNC_WAKE_NONE) return;
    int fd = (int)(uint32_t)(packed & 0xFFFFFFFFu);
    bool is_efd = ((packed >> 32) & 1u) != 0u;
    if (fd < 0) return;
    if (is_efd) {
        uint64_t one = 1;
        ssize_t n = write(fd, &one, sizeof one);
        (void)n;
    } else {
#if !defined(F_SETNOSIGPIPE)
        /* poll() is POSIX async-signal-safe: skip broken pipe write when SIGPIPE may be SIG_DFL. */
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        if (poll(&pfd, 1, 0) > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
            return;
        }
#endif
        uint8_t b = 1;
        ssize_t n = write(fd, &b, 1);
        (void)n;
    }
}

/* An appearance replaces a trailing appearance, and consecutive sleep/wake/active notices coalesce,
 * so a queue nobody reads does not fill with duplicates. On overflow, critical events (quit, closed
 * preview, finished recipe) and sleep/wake/active events evict the oldest ordinary event first, and
 * fall back to the oldest sleep/wake/active event: neither a critical event nor a fresh transition
 * is dropped, and a quit is never evicted. */
static bool must_arrive(uint32_t kind) {
    return kind == RAVINE_LINUX_QUIT ||
           kind == RAVINE_LINUX_PREVIEW_CLOSED ||
           kind == RAVINE_LINUX_RECIPE_DONE;
}

static bool is_lifecycle(uint32_t kind) {
    return kind == RAVINE_LINUX_WILL_SLEEP ||
           kind == RAVINE_LINUX_DID_WAKE ||
           kind == RAVINE_LINUX_BECAME_ACTIVE;
}

static bool evict_matching_locked(bool include_lifecycle) {
    uint32_t gone = 0;
    while (gone < g_count) {
        uint32_t k = g_events[(g_first + gone) % EVENT_CAP].kind;
        if (!must_arrive(k) && (include_lifecycle || !is_lifecycle(k))) break;
        gone++;
    }
    if (gone == g_count) return false;
    for (uint32_t i = gone; i + 1 < g_count; i++) {
        g_events[(g_first + i) % EVENT_CAP] = g_events[(g_first + i + 1) % EVENT_CAP];
    }
    g_count--;
    atomic_fetch_add(&g_lost, 1);
    return true;
}

bool rv_linux_push_locked(uint32_t kind, uint64_t arg) {
    if (g_count > 0) {
        uint32_t last = (g_first + g_count + EVENT_CAP - 1u) % EVENT_CAP;
        if (g_events[last].kind == kind && (kind == RAVINE_LINUX_APPEARANCE || is_lifecycle(kind))) {
            g_events[last].arg = arg;
            return true;
        }
    }
    if (g_count == EVENT_CAP && (must_arrive(kind) || is_lifecycle(kind))) {
        if (!evict_matching_locked(false)) (void)evict_matching_locked(true);
    }
    if (g_count < EVENT_CAP) {
        uint32_t at = (g_first + g_count++) % EVENT_CAP;
        g_events[at].kind = kind;
        g_events[at].arg = arg;
        if (kind == RAVINE_LINUX_QUIT) g_pending_quits++;
        if (g_count == 1) wake_locked();
        return true;
    }
    atomic_fetch_add(&g_lost, 1);
    return false;
}

static void trace_queue_lost(void);
static void trace_service_due(void);

bool ravine_linux_push_event(uint32_t kind, uint64_t arg) {
    if (kind == RAVINE_LINUX_SECRET_FOCUS) atomic_fetch_add(&g_secret_focus, arg != 0 ? 1 : -1);
    rv_linux_lock();
    bool queued = rv_linux_push_locked(kind, arg);
    rv_linux_unlock();
    trace_queue_lost();
    return queued;
}

uint32_t ravine_linux_poll_event(uint64_t *arg) {
    /* Drain the wake descriptor BEFORE polling SIGUSR1 and preview exits so a helper exiting
     * or a SIGUSR1 arriving after the check can never have its wakeup swallowed. */
    rv_linux_lock();
    if (g_waited_on >= 0) {
        if (g_wake_is_eventfd) {
            uint64_t drain_val = 0;
            while (read(g_waited_on, &drain_val, sizeof drain_val) > 0) {}
        } else {
            char drain_buf[16];
            while (read(g_waited_on, drain_buf, sizeof drain_buf) > 0) {}
        }
    }
    rv_linux_unlock();

    (void)ravine_linux_service_sigusr1();
    trace_queue_lost();
    trace_service_due();
    rv_linux_preview_poll_exits();

    rv_linux_lock();
    void (*hook)(void *) = g_after_preview_poll_hook;
    void *hook_ctx = g_after_preview_poll_ctx;
    rv_linux_unlock();
    if (hook) hook(hook_ctx);

    rv_linux_lock();
    uint32_t kind = g_count > 0 ? g_events[g_first].kind : RAVINE_LINUX_NONE;
    if (arg) *arg = g_count > 0 ? g_events[g_first].arg : 0u;
    if (g_count > 0) {
        g_first = (g_first + 1u) % EVENT_CAP;
        g_count--;
        if (g_count > 0 && g_waited_on >= 0) wake_locked();
    }
    rv_linux_unlock();

    return kind;
}

/* --------------------------------------------------------------------------
 * Window tracking, menus, appearance, quit policy, portal & tray bridge
 * -------------------------------------------------------------------------- */

typedef struct {
    uint64_t host;
    bool     visible;
    float    x, y, w, h;
} WindowPlace;

static WindowPlace g_main_win = { 0 };
static WindowPlace g_deck_win = { 0 };

enum { MAX_MENU_COMPUTERS = 256 };
static RavineLinuxMenuItem g_menu_computers[MAX_MENU_COMPUTERS];
static size_t              g_menu_computer_count = 0;
static uint32_t            g_menu_state = 0;

static uint32_t g_look = RAVINE_LINUX_LOOK_SYSTEM;
static bool     g_portal_connected = false;
static bool     g_portal_dark = false;
static bool     g_portal_more_contrast = false;
static bool     g_portal_less_motion = false;
static uint32_t g_quit_choice = 0;
/* The Overview history split: no height kept is 0, and it is used only once history_auto is false. */
static double   g_history_height = 0.0;
static bool     g_history_auto = true;
static bool     g_prefs_loaded = false;

static RavineLinuxTrayState g_tray = {
    .registered = false,
    .connected = false,
    .waiting_count = 0,
    .status = "Passive",
    .tooltip = "Ravine"
};

static const char *const LOOK_NAMES[3] = { "system", "dark", "light" };
static const char *const QUIT_NAMES[3] = { "ask", "keep_running", "stop_computers" };

static uint64_t current_appearance_bits(void) {
    bool dark = (g_look == RAVINE_LINUX_LOOK_DARK) ? true
              : (g_look == RAVINE_LINUX_LOOK_LIGHT) ? false
              : g_portal_dark;
    return (dark ? (uint64_t)RAVINE_LINUX_DARK : 0u)
         | (g_portal_more_contrast ? (uint64_t)RAVINE_LINUX_MORE_CONTRAST : 0u)
         | (g_portal_less_motion ? (uint64_t)RAVINE_LINUX_LESS_MOTION : 0u)
         | ((uint64_t)(g_look & 3u) << 8);
}

static void push_appearance(void) {
    (void)ravine_linux_push_event(RAVINE_LINUX_APPEARANCE, current_appearance_bits());
}

/* Persistent XDG preferences ($XDG_CONFIG_HOME/ravine/prefs.conf or ~/.config/ravine/prefs.conf). */
static bool prefs_path(char *out, size_t cap) {
    const char *xdg = getenv("XDG_CONFIG_HOME");
    if (xdg && xdg[0] != '\0') {
        int n = snprintf(out, cap, "%s/ravine/prefs.conf", xdg);
        return n > 0 && (size_t)n < cap;
    }
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') return false;
    int n = snprintf(out, cap, "%s/.config/ravine/prefs.conf", home);
    return n > 0 && (size_t)n < cap;
}

static void mkdir_parent_private(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof tmp) return;
    memcpy(tmp, path, len + 1);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0700);
            *p = '/';
        }
    }
}

/* Reads digits[.digits][e[+-]digits] whatever the locale is, which strtod does not: false for
 * anything else. Nine significant digits, as save_prefs writes them, give back the same float. */
static bool parse_plain_decimal(const char *s, double *out) {
    double mantissa = 0.0;
    int scale = 0;
    bool any = false, dot = false;
    for (; (*s >= '0' && *s <= '9') || (*s == '.' && !dot); s++) {
        if (*s == '.') {
            dot = true;
            continue;
        }
        any = true;
        if (mantissa < 1e17) {
            mantissa = mantissa * 10.0 + (double)(*s - '0');
            if (dot) scale--;
        } else if (!dot) {
            scale++;
        }
    }
    if (!any) return false;
    if (*s == 'e' || *s == 'E') {
        s++;
        bool neg = (*s == '-');
        if (*s == '-' || *s == '+') s++;
        if (*s < '0' || *s > '9') return false;
        int exp10 = 0;
        for (; *s >= '0' && *s <= '9'; s++) {
            if (exp10 < 10000) exp10 = exp10 * 10 + (*s - '0');
        }
        scale += neg ? -exp10 : exp10;
    }
    if (*s != '\0') return false;
    for (; scale > 0 && isfinite(mantissa); scale--) mantissa *= 10.0;
    for (; scale < 0 && mantissa > 0.0; scale++) mantissa /= 10.0;
    *out = mantissa;
    return true;
}

static _Atomic uint64_t g_prefs_tmp_seq = 0;

static void load_prefs_once(void) {
    if (g_prefs_loaded) return;
    g_prefs_loaded = true;
    char path[PATH_MAX];
    if (!prefs_path(path, sizeof path)) return;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return;
    }
    char buf[512];
    size_t got = 0;
    while (got + 1u < sizeof buf) {
        ssize_t r = read(fd, buf + got, sizeof buf - 1u - got);
        if (r > 0) {
            got += (size_t)r;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);
    if (got == 0) return;
    buf[got] = '\0';

    char *line = buf;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        size_t llen = strlen(line);
        if (llen > 0 && line[llen - 1u] == '\r') line[llen - 1u] = '\0';
        if (strncmp(line, "appearance=", 11) == 0) {
            const char *v = line + 11;
            for (uint32_t i = 0; i < 3; i++) {
                if (strcmp(v, LOOK_NAMES[i]) == 0) g_look = i;
            }
        } else if (strncmp(line, "quit_behavior=", 14) == 0) {
            const char *v = line + 14;
            for (uint32_t i = 0; i < 3; i++) {
                if (strcmp(v, QUIT_NAMES[i]) == 0) g_quit_choice = i;
            }
        } else if (strncmp(line, "history_height=", 15) == 0) {
            double h = 0.0;
            g_history_height = parse_plain_decimal(line + 15, &h) ? h : 0.0;
        } else if (strncmp(line, "history_auto=", 13) == 0) {
            /* Anything but a plain false leaves the height automatic. */
            g_history_auto = strcmp(line + 13, "false") != 0;
        }
        line = nl ? nl + 1 : NULL;
    }
}

static void save_prefs(void) {
    char path[PATH_MAX];
    if (!prefs_path(path, sizeof path)) return;
    mkdir_parent_private(path);

    char tmp[PATH_MAX];
    int fd = -1;
    for (int attempt = 0; attempt < 8; attempt++) {
        uint64_t seq = atomic_fetch_add_explicit(&g_prefs_tmp_seq, 1u, memory_order_relaxed) + 1u;
        int tn = snprintf(tmp, sizeof tmp, "%s.tmp.%ld.%llu", path, (long)getpid(), (unsigned long long)seq);
        if (tn <= 0 || (size_t)tn >= sizeof tmp) return;
        fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) break;
        if (errno != EEXIST) return;
    }
    if (fd < 0) return;
    (void)fchmod(fd, 0600);

    char body[256];
    int bn = snprintf(body, sizeof body, "appearance=%s\nquit_behavior=%s\n",
                      LOOK_NAMES[g_look < 3 ? g_look : 0],
                      QUIT_NAMES[g_quit_choice < 3 ? g_quit_choice : 0]);
    if (bn > 0 && (size_t)bn < sizeof body && g_history_height > 0.0 && isfinite(g_history_height)) {
        /* %g writes the decimal point of the locale, which may be more than one byte: whatever
         * stands between the digits becomes a '.', so that the file reads the same everywhere. */
        char raw[48], num[48];
        snprintf(raw, sizeof raw, "%.9g", g_history_height);
        size_t nn = 0;
        for (size_t i = 0; raw[i] != '\0' && nn + 1 < sizeof num; i++) {
            char c = raw[i];
            bool plain = (c >= '0' && c <= '9') || c == 'e' || c == 'E' || c == '+' || c == '-';
            if (plain) num[nn++] = c;
            else if (nn == 0 || num[nn - 1] != '.') num[nn++] = '.';
        }
        num[nn] = '\0';
        int hn = snprintf(body + bn, sizeof body - (size_t)bn, "history_height=%s\nhistory_auto=%s\n",
                          num, g_history_auto ? "true" : "false");
        bn = (hn > 0) ? bn + hn : -1;
    }
    bool ok = false;
    if (bn > 0 && (size_t)bn < sizeof body) {
        size_t want = (size_t)bn;
        size_t off = 0;
        while (off < want) {
            ssize_t wr = write(fd, body + off, want - off);
            if (wr > 0) off += (size_t)wr;
            else if (wr < 0 && errno == EINTR) continue;
            else break;
        }
        ok = (off == want) && (fsync(fd) == 0);
    }
    if (close(fd) != 0) ok = false;
    if (ok) {
        if (rename(tmp, path) != 0) (void)unlink(tmp);
    } else {
        (void)unlink(tmp);
    }
}

/* --------------------------------------------------------------------------
 * Runtime D-Bus bridge (org.freedesktop.portal.Settings & StatusNotifierItem)
 *
 * Uses dlopen("libsystemd.so.0") on Linux so there is zero hard link dependency
 * on libsystemd or libdbus-1; headless / musl environments fall back cleanly.
 * -------------------------------------------------------------------------- */

#if defined(__linux__)
typedef struct sd_bus sd_bus;
typedef struct sd_bus_message sd_bus_message;
typedef struct {
    const char *name;
    const char *message;
    int         _need_free;
} RvSdBusError;

typedef int (*FnSdBusOpenUser)(sd_bus **ret);
typedef sd_bus *(*FnSdBusUnref)(sd_bus *bus);
typedef int (*FnSdBusMsgNewMethodCall)(
    sd_bus *bus, sd_bus_message **m, const char *dest, const char *path,
    const char *iface, const char *member);
typedef int (*FnSdBusMsgAppendBasic)(sd_bus_message *m, char type, const void *p);
typedef int (*FnSdBusCall)(
    sd_bus *bus, sd_bus_message *m, uint64_t usec, RvSdBusError *ret_error, sd_bus_message **reply);
typedef int (*FnSdBusMsgEnter)(sd_bus_message *m, char type, const char *contents);
typedef int (*FnSdBusMsgExit)(sd_bus_message *m);
typedef int (*FnSdBusMsgReadBasic)(sd_bus_message *m, char type, void *p);
typedef sd_bus_message *(*FnSdBusMsgUnref)(sd_bus_message *m);
typedef void (*FnSdBusErrorFree)(RvSdBusError *e);
typedef int (*FnSdBusOpenSystem)(sd_bus **ret);
typedef int (*RvSdBusHandler)(sd_bus_message *m, void *userdata, RvSdBusError *ret_error);
typedef int (*FnSdBusAddMatch)(sd_bus *bus, void **slot, const char *match, RvSdBusHandler cb, void *userdata);
typedef int (*FnSdBusProcess)(sd_bus *bus, sd_bus_message **ret);
typedef int (*FnSdBusWait)(sd_bus *bus, uint64_t timeout_usec);

typedef struct {
    bool                     probed;
    void                    *lib;
    FnSdBusOpenUser          open_user;
    FnSdBusUnref             unref;
    FnSdBusMsgNewMethodCall  new_method_call;
    FnSdBusMsgAppendBasic    append_basic;
    FnSdBusCall              call;
    FnSdBusMsgEnter          enter_container;
    FnSdBusMsgExit           exit_container;
    FnSdBusMsgReadBasic      read_basic;
    FnSdBusMsgUnref          msg_unref;
    FnSdBusErrorFree         error_free;
    /* What the sleep watcher needs besides: all four are there, or `can_watch` is false. */
    bool                     can_watch;
    FnSdBusOpenSystem        open_system;
    FnSdBusAddMatch          add_match;
    FnSdBusProcess           process;
    FnSdBusWait              wait;
} SdBusApi;

static SdBusApi g_sdbus = { 0 };

static bool load_sdbus_sym(void *lib, const char *name, void *dst_fn_ptr) {
    void *sym = dlsym(lib, name);
    if (!sym) return false;
    memcpy(dst_fn_ptr, &sym, sizeof sym);
    return true;
}

static bool ensure_sdbus(void) {
    if (g_sdbus.probed) return g_sdbus.lib != NULL;
    g_sdbus.probed = true;
    const char *addr = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (!addr || addr[0] == '\0') return false;
    void *lib = dlopen("libsystemd.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return false;
    bool ok = load_sdbus_sym(lib, "sd_bus_open_user", &g_sdbus.open_user)
           && load_sdbus_sym(lib, "sd_bus_unref", &g_sdbus.unref)
           && load_sdbus_sym(lib, "sd_bus_message_new_method_call", &g_sdbus.new_method_call)
           && load_sdbus_sym(lib, "sd_bus_message_append_basic", &g_sdbus.append_basic)
           && load_sdbus_sym(lib, "sd_bus_call", &g_sdbus.call)
           && load_sdbus_sym(lib, "sd_bus_message_enter_container", &g_sdbus.enter_container)
           && load_sdbus_sym(lib, "sd_bus_message_exit_container", &g_sdbus.exit_container)
           && load_sdbus_sym(lib, "sd_bus_message_read_basic", &g_sdbus.read_basic)
           && load_sdbus_sym(lib, "sd_bus_message_unref", &g_sdbus.msg_unref)
           && load_sdbus_sym(lib, "sd_bus_error_free", &g_sdbus.error_free);
    if (!ok) {
        dlclose(lib);
        return false;
    }
    g_sdbus.can_watch = load_sdbus_sym(lib, "sd_bus_open_system", &g_sdbus.open_system)
                     && load_sdbus_sym(lib, "sd_bus_add_match", &g_sdbus.add_match)
                     && load_sdbus_sym(lib, "sd_bus_process", &g_sdbus.process)
                     && load_sdbus_sym(lib, "sd_bus_wait", &g_sdbus.wait);
    g_sdbus.lib = lib;
    return true;
}

static bool portal_call_settings(
    sd_bus *bus, const char *member, const char *ns, const char *key, sd_bus_message **out_reply) {
    static const uint64_t PORTAL_TIMEOUT_USEC = 200ULL * 1000ULL;
    *out_reply = NULL;
    sd_bus_message *req = NULL;
    if (g_sdbus.new_method_call(
            bus, &req,
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.Settings",
            member) < 0 || !req) {
        return false;
    }
    bool ok = (g_sdbus.append_basic(req, 's', ns) >= 0)
           && (g_sdbus.append_basic(req, 's', key) >= 0);
    RvSdBusError err = { 0 };
    sd_bus_message *reply = NULL;
    if (ok) {
        int r = g_sdbus.call(bus, req, PORTAL_TIMEOUT_USEC, &err, &reply);
        ok = (r >= 0 && reply != NULL);
    }
    g_sdbus.msg_unref(req);
    g_sdbus.error_free(&err);
    if (!ok) {
        if (reply) g_sdbus.msg_unref(reply);
        return false;
    }
    *out_reply = reply;
    return true;
}

static bool portal_read_u32(sd_bus *bus, const char *ns, const char *key, uint32_t *out_val) {
    sd_bus_message *reply = NULL;
    if (portal_call_settings(bus, "ReadOne", ns, key, &reply)) {
        bool ok = false;
        if (g_sdbus.enter_container(reply, 'v', "u") > 0) {
            uint32_t v = 0;
            if (g_sdbus.read_basic(reply, 'u', &v) >= 0) {
                *out_val = v;
                ok = true;
            }
            (void)g_sdbus.exit_container(reply);
        }
        g_sdbus.msg_unref(reply);
        if (ok) return true;
    }
    /* Fallback for xdg-desktop-portal < 1.18 (Ubuntu 22.04 LTS / Debian 12): Read returns v{v{u}}. */
    if (portal_call_settings(bus, "Read", ns, key, &reply)) {
        bool ok = false;
        if (g_sdbus.enter_container(reply, 'v', "v") > 0) {
            if (g_sdbus.enter_container(reply, 'v', "u") > 0) {
                uint32_t v = 0;
                if (g_sdbus.read_basic(reply, 'u', &v) >= 0) {
                    *out_val = v;
                    ok = true;
                }
                (void)g_sdbus.exit_container(reply);
            }
            (void)g_sdbus.exit_container(reply);
        }
        g_sdbus.msg_unref(reply);
        return ok;
    }
    return false;
}
#endif

bool ravine_linux_portal_refresh(RavineLinuxPortalState *out) {
    load_prefs_once();
#if defined(__linux__)
    if (ensure_sdbus()) {
        sd_bus *bus = NULL;
        if (g_sdbus.open_user(&bus) >= 0 && bus) {
            uint32_t val = 0;
            bool any = false;
            if (portal_read_u32(bus, "org.freedesktop.appearance", "color-scheme", &val)) {
                g_portal_dark = (val == 1u);
                any = true;
            }
            if (portal_read_u32(bus, "org.freedesktop.appearance", "contrast", &val)) {
                g_portal_more_contrast = (val == 1u);
                any = true;
            }
            if (portal_read_u32(bus, "org.freedesktop.appearance", "reduced-motion", &val)) {
                g_portal_less_motion = (val == 1u);
                any = true;
            }
            g_portal_connected = any;
            g_sdbus.unref(bus);
        }
    }
#endif
    if (out) {
        out->portal_connected = g_portal_connected;
        out->dark = (current_appearance_bits() & RAVINE_LINUX_DARK) != 0;
        out->more_contrast = g_portal_more_contrast;
        out->less_motion = g_portal_less_motion;
        out->look = g_look;
    }
    return g_portal_connected;
}

void ravine_linux_portal_apply(bool dark, bool more_contrast, bool less_motion) {
    g_portal_dark = dark;
    g_portal_more_contrast = more_contrast;
    g_portal_less_motion = less_motion;
    push_appearance();
}

void ravine_linux_set_appearance(uint32_t look) {
    if (look > RAVINE_LINUX_LOOK_LIGHT) return;
    load_prefs_once();
    g_look = look;
    save_prefs();
    push_appearance();
}

void ravine_linux_set_status_item(uint32_t waiting_count, bool connected) {
    g_tray.waiting_count = waiting_count;
    g_tray.connected = connected;
    if (!connected) {
        snprintf(g_tray.status, sizeof g_tray.status, "Passive");
    } else if (waiting_count > 0) {
        snprintf(g_tray.status, sizeof g_tray.status, "NeedsAttention");
    } else {
        snprintf(g_tray.status, sizeof g_tray.status, "Active");
    }
    if (waiting_count > 0) {
        snprintf(g_tray.tooltip, sizeof g_tray.tooltip, "Ravine, %u waiting", waiting_count);
    } else {
        snprintf(g_tray.tooltip, sizeof g_tray.tooltip, "Ravine");
    }
    /* Keep g_tray.registered accurately false until a persistent sd_bus connection
     * exports the org.kde.StatusNotifierItem object vtable on the session bus. */
}

void ravine_linux_tray_state(RavineLinuxTrayState *out) {
    if (!out) return;
    *out = g_tray;
}

void ravine_linux_tray_activate(void) {
    (void)ravine_linux_push_event(RAVINE_LINUX_STATUS_ITEM, 0u);
}

bool rv_linux_more_contrast(void) {
    return g_portal_more_contrast;
}

/* --------------------------------------------------------------------------
 * Sleep, wake and activation
 * -------------------------------------------------------------------------- */

static bool         g_app_active = false;
static _Atomic bool g_sleep_watch_on = false;

void ravine_linux_note_sleep(bool going_to_sleep) {
    (void)ravine_linux_push_event(going_to_sleep ? RAVINE_LINUX_WILL_SLEEP : RAVINE_LINUX_DID_WAKE, 0u);
}

void ravine_linux_note_app_active(bool active) {
    rv_linux_lock();
    bool came_forward = active && !g_app_active;
    g_app_active = active;
    if (came_forward) (void)rv_linux_push_locked(RAVINE_LINUX_BECAME_ACTIVE, 0u);
    rv_linux_unlock();
}

bool ravine_linux_sleep_watch_active(void) {
    return atomic_load_explicit(&g_sleep_watch_on, memory_order_acquire);
}

#if defined(__linux__)
/* logind says PrepareForSleep(true) before the machine sleeps and PrepareForSleep(false) once it woke. */
static int on_prepare_for_sleep(sd_bus_message *m, void *userdata, RvSdBusError *ret_error) {
    (void)userdata;
    (void)ret_error;
    int going = 0;
    if (g_sdbus.read_basic(m, 'b', &going) >= 0) ravine_linux_note_sleep(going != 0);
    return 0;
}

/* Holds a connection of its own to the system bus, which no other thread touches, until the bus goes. */
static void *sleep_watch_thread(void *arg) {
    (void)arg;
    sigset_t all;
    sigfillset(&all);
    (void)pthread_sigmask(SIG_BLOCK, &all, NULL);

    sd_bus *bus = NULL;
    if (g_sdbus.open_system(&bus) < 0 || !bus) return NULL;
    int r = g_sdbus.add_match(
        bus, NULL,
        "type='signal',sender='org.freedesktop.login1',path='/org/freedesktop/login1',"
        "interface='org.freedesktop.login1.Manager',member='PrepareForSleep'",
        on_prepare_for_sleep, NULL);
    if (r >= 0) {
        atomic_store_explicit(&g_sleep_watch_on, true, memory_order_release);
        for (;;) {
            r = g_sdbus.process(bus, NULL);
            if (r > 0) continue;
            if (r == 0) r = g_sdbus.wait(bus, UINT64_MAX);
            if (r < 0 && r != -EINTR) break;
        }
        atomic_store_explicit(&g_sleep_watch_on, false, memory_order_release);
    }
    g_sdbus.unref(bus);
    return NULL;
}
#endif

/* Starts the PrepareForSleep watcher where there is a desktop session and a libsystemd to load. Called
 * once, on the main thread, after ensure_sdbus: the thread only reads what that resolved. */
static void start_sleep_watch(void) {
#if defined(__linux__)
    if (!ensure_sdbus() || !g_sdbus.can_watch) return;
    pthread_t thr;
    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) return;
    (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    (void)pthread_create(&thr, &attr, sleep_watch_thread, NULL);
    pthread_attr_destroy(&attr);
#endif
}

/* --------------------------------------------------------------------------
 * The flight recorder, and its dump on SIGUSR1
 * -------------------------------------------------------------------------- */

static const uint64_t SIGNAL_DUMP_INTERVAL_NS = 1000000000ULL;
static _Atomic int    g_sigusr1_pending = 0;
static bool           g_sigusr1_installed = false;
static uint64_t       g_last_signal_dump_ns = 0;

static void sigusr1_handler(int sig) {
    int saved_errno = errno;
    (void)sig;
    atomic_store_explicit(&g_sigusr1_pending, 1, memory_order_release);
    rv_linux_wake_signal_async_safe();
    errno = saved_errno;
}

static void install_sigusr1_once(void) {
    if (g_sigusr1_installed) return;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = sigusr1_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    if (sigaction(SIGUSR1, &sa, NULL) == 0) {
        g_sigusr1_installed = true;
    }
}

static bool str_ieq_trimmed(const char *s, size_t len, const char *lit) {
    size_t llen = strlen(lit);
    if (len != llen) return false;
    for (size_t i = 0; i < len; i++) {
        if (tolower((unsigned char)s[i]) != tolower((unsigned char)lit[i])) return false;
    }
    return true;
}

static void trim_ws(const char *raw, const char **out_start, size_t *out_len) {
    if (!raw) {
        *out_start = "";
        *out_len = 0;
        return;
    }
    const char *s = raw;
    while (*s && isspace((unsigned char)*s)) s++;
    size_t len = strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) len--;
    *out_start = s;
    *out_len = len;
}

/* The flight recorder, the same as that of ui-blood/mac/shell_shim.m but for the crash line, which only macOS has.
 * What it holds is static: the program outlives the library Blood reloads. g_trace_lock guards all of it but the mask,
 * which is read on every call. */
enum {
    TRACE_ALL = RAVINE_LINUX_TRACE_INPUT | RAVINE_LINUX_TRACE_FOCUS | RAVINE_LINUX_TRACE_PANEL | RAVINE_LINUX_TRACE_STORE
        | RAVINE_LINUX_TRACE_HOT | RAVINE_LINUX_TRACE_INVARIANTS,
    TRACE_KINDS = 7,
    TRACE_RING = 64,
    TRACE_RING_MOST = 4096,
    TRACE_EVENT_CAP = 4096,
    TRACE_STATE_CAP = 16 << 10,
    TRACE_LOOKS_CAP = 64 << 10,
    TRACE_DUMP_CAP = 128 << 10,
    TRACE_AUTO_DUMPS = 64,
    TRACE_NAMED = 16,
    TRACE_JSON_DEPTH = 32,
};
static const uint64_t TRACE_AUTO_INTERVAL_NS = 10000000000ULL;
static const char *const TRACE_NAMES[TRACE_KINDS] = { "input", "focus", "panel", "store", "hot", "invariants", "dump" };

typedef struct { size_t len; char bytes[]; } TraceLine;
typedef struct { uint64_t name, at; } TraceNamed; /* when what trace_name calls `name` last had a dump, 0 for never */

static pthread_mutex_t g_trace_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t g_trace_mask;
static atomic_bool g_trace_ready;
static _Atomic uint32_t g_trace_dumps_due[TRACE_KINDS]; /* how many dumps other threads asked for, for each kind */
static _Atomic uint64_t g_trace_ahead_ns; /* how much later than it is the time between two such dumps is taken to be */
static struct {
    char *dump_path, *event_path, *old_event_path; /* NULL when all goes to standard error */
    uint64_t max_events, max_bytes;                /* 0 for no limit */
    uint64_t file_events, said_bytes;
    bool cut; /* the last line on standard error is not whole */
    TraceLine **ring;
    uint32_t ring_cap, ring_first, ring_count;
    uint64_t seq, failed, refusals, dumps, dropped;
    uint64_t auto_dumps, auto_at[TRACE_KINDS]; /* when each kind last had one, but for the invariants */
    TraceNamed named[TRACE_NAMED];             /* and when each of those did */
    uint32_t apart; /* how many calls in a row the native views were not those the app means to show */
    uint64_t lost_seen; /* how many of the events the queue lost are counted in `dropped` */
    bool drop_told;
    char *looks; /* what the main thread last saw of the windows, as the members of a JSON object */
    size_t looks_len;
    size_t state_len;
    char state[TRACE_STATE_CAP];
} g_trace;

/* ---- JSON of an event, which goes in a line as it is ---- */

static const uint8_t *json_space(const uint8_t *p, const uint8_t *end) {
    while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
    return p;
}

/* Each of these answers where what starts at `p` ends, or NULL when it is not strict JSON in UTF-8. */
static const uint8_t *json_string(const uint8_t *p, const uint8_t *end) {
    if (p == end || *p++ != '"') return NULL;
    while (p < end) {
        uint8_t c = *p++;
        if (c == '"') return p;
        if (c < 0x20) return NULL;
        if (c == '\\') {
            if (p == end || !*p || !strchr("\"\\/bfnrtu", *p)) return NULL;
            int digits = *p++ == 'u' ? 4 : 0;
            for (; digits > 0; digits--, p++) {
                if (p == end || !isxdigit(*p)) return NULL;
            }
        } else if (c >= 0x80) {
            int more = c >= 0xC2 && c <= 0xDF ? 1 : c >= 0xE0 && c <= 0xEF ? 2 : c >= 0xF0 && c <= 0xF4 ? 3 : 0;
            /* The second byte rules out the long forms, the surrogates and what is past the last character. */
            uint8_t low = c == 0xE0 ? 0xA0 : c == 0xF0 ? 0x90 : 0x80, high = c == 0xED ? 0x9F : c == 0xF4 ? 0x8F : 0xBF;
            if (more == 0 || end - p < more || *p < low || *p > high) return NULL;
            for (p++, more--; more > 0; more--, p++) {
                if ((*p & 0xC0) != 0x80) return NULL;
            }
        }
    }
    return NULL;
}

static const uint8_t *json_digits(const uint8_t *p, const uint8_t *end) {
    const uint8_t *from = p;
    while (p < end && isdigit(*p)) p++;
    return p > from ? p : NULL;
}

static const uint8_t *json_number(const uint8_t *p, const uint8_t *end) {
    if (p < end && *p == '-') p++;
    p = p < end && *p == '0' ? p + 1 : json_digits(p, end);
    if (p && p < end && *p == '.') p = json_digits(p + 1, end);
    if (p && p < end && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < end && (*p == '+' || *p == '-')) p++;
        p = json_digits(p, end);
    }
    return p;
}

static const uint8_t *json_value(const uint8_t *p, const uint8_t *end, int depth);

static const uint8_t *json_member(const uint8_t *p, const uint8_t *end, int depth, const uint8_t **value) {
    p = json_string(p, end);
    if (p) p = json_space(p, end);
    if (!p || p == end || *p != ':') return NULL;
    *value = json_space(p + 1, end);
    return json_value(*value, end, depth);
}

static const uint8_t *json_value(const uint8_t *p, const uint8_t *end, int depth) {
    static const char *const words[] = { "true", "false", "null" };
    if (p == end) return NULL;
    if (*p == '"') return json_string(p, end);
    if (*p != '{' && *p != '[') {
        for (size_t i = 0; i < sizeof words / sizeof *words; i++) {
            size_t size = strlen(words[i]);
            if ((size_t)(end - p) >= size && memcmp(p, words[i], size) == 0) return p + size;
        }
        return json_number(p, end);
    }
    if (depth == 0) return NULL;
    uint8_t close = *p == '{' ? '}' : ']';
    p = json_space(p + 1, end);
    if (p < end && *p == close) return p + 1;
    while (p) {
        const uint8_t *value;
        p = close == '}' ? json_member(p, end, depth - 1, &value) : json_value(p, end, depth - 1);
        if (p) p = json_space(p, end);
        if (!p || p == end) return NULL;
        if (*p == close) return p + 1;
        p = *p == ',' ? json_space(p + 1, end) : NULL;
    }
    return NULL;
}

static bool json_is_object(const uint8_t *json, size_t len) {
    if (!json || len == 0) return false;
    const uint8_t *end = json + len, *p = json_space(json, end);
    if (p == end || *p != '{') return false;
    p = json_value(p, end, TRACE_JSON_DEPTH);
    return p && json_space(p, end) == end;
}

/* Between two values, a new line is only space. */
static void json_flatten(char *json, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (json[i] == '\n' || json[i] == '\r' || json[i] == '\t') json[i] = ' ';
    }
}

static bool json_is(const uint8_t *from, const uint8_t *to, const char *text) {
    return (size_t)(to - from) == strlen(text) && memcmp(from, text, (size_t)(to - from)) == 0;
}

/* Takes one character of a JSON string's text at `p`: what an escape stands for, each half of a pair on its own, or
 * else one byte. */
static uint32_t json_next(const uint8_t **p) {
    static const char letters[] = "bfnrt", controls[] = "\b\f\n\r\t";
    uint8_t c = *(*p)++;
    if (c != '\\') return c;
    c = *(*p)++;
    const char *control = strchr(letters, c);
    if (control) return (uint8_t)controls[control - letters];
    if (c != 'u') return c;
    uint32_t value = 0;
    for (int i = 0; i < 4; i++) {
        uint8_t digit = *(*p)++;
        value = value << 4 | (uint32_t)(isdigit(digit) ? digit - '0' : tolower(digit) - 'a' + 10);
    }
    return value;
}

/* Whether a JSON string, with its quotes, has the text `text`, which is ASCII, however it is spelled. */
static bool json_says(const uint8_t *from, const uint8_t *to, const char *text) {
    for (const uint8_t *p = from + 1; p < to - 1; text++) {
        if (!*text || json_next(&p) != (uint8_t)*text) return false;
    }
    return !*text;
}

static bool has_text(const char *bytes, size_t len, const char *text) {
    size_t size = strlen(text);
    for (size_t i = 0; i + size <= len; i++) {
        if (strncasecmp(bytes + i, text, size) == 0) return true;
    }
    return false;
}

typedef struct { bool broke, control; } TraceSaid;

/* Copies in `out` the members of `event`, an object of strict JSON, each after a comma and none named as what the
 * recorder adds itself. Answers how many bytes that is, at most one more than `len`. */
static size_t trace_members(char *out, const uint8_t *event, size_t len, TraceSaid *said) {
    static const char *const keys[] = { "\"escape\"", "\"esc\"", "\"return\"", "\"enter\"", "\"tab\"", "\"backtab\"", "\"shift-tab\"", "\"shift_tab\"" };
    const uint8_t *end = event + len, *p = json_space(json_space(event, end) + 1, end);
    size_t used = 0;
    *said = (TraceSaid){ 0 };
    while (*p == '"') {
        const uint8_t *key = p, *key_end = json_string(p, end), *value;
        p = json_member(p, end, TRACE_JSON_DEPTH, &value);
        if (json_says(key, key_end, "ok")) said->broke |= json_is(value, p, "false");
        if (json_says(key, key_end, "failed") || json_says(key, key_end, "broken")) said->broke |= json_is(value, p, "true");
        if (json_says(key, key_end, "event")) {
            said->broke |= has_text((const char *)value, (size_t)(p - value), "broken") || has_text((const char *)value, (size_t)(p - value), "fail");
        }
        for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) {
            said->control |= (size_t)(p - value) == strlen(keys[i]) && strncasecmp((const char *)value, keys[i], strlen(keys[i])) == 0;
        }
        if (!json_says(key, key_end, "seq") && !json_says(key, key_end, "ts_ms") && !json_says(key, key_end, "cat")) {
            out[used++] = ',';
            memcpy(out + used, key, (size_t)(p - key));
            used += (size_t)(p - key);
        }
        p = json_space(p, end);
        if (*p == ',') p = json_space(p + 1, end);
    }
    json_flatten(out, used);
    return used;
}

/* Tells apart the invariants that events are about, by a hash of the text of `name`, or else of `kind` or of `event`.
 * It is 0 for an event with none of them, or that is not taken. */
static uint64_t trace_name(const uint8_t *event, size_t len) {
    static const char *const keys[] = { "name", "kind", "event" };
    if (len > TRACE_EVENT_CAP || !json_is_object(event, len)) return 0;
    const uint8_t *end = event + len, *p = json_space(json_space(event, end) + 1, end);
    size_t best = sizeof keys / sizeof *keys;
    uint64_t hash = 0;
    while (*p == '"') {
        const uint8_t *key = p, *key_end = json_string(p, end), *value;
        p = json_member(p, end, TRACE_JSON_DEPTH, &value);
        for (size_t i = 0; *value == '"' && i < best; i++) {
            if (!json_says(key, key_end, keys[i])) continue;
            best = i;
            hash = 0xCBF29CE484222325; /* FNV-1a */
            for (const uint8_t *at = value + 1; at < p - 1;) hash = (hash ^ json_next(&at)) * 0x100000001B3;
        }
        p = json_space(p, end);
        if (*p == ',') p = json_space(p + 1, end);
    }
    return hash;
}

/* ---- What RAVINE_TRACE asks for ---- */

/* The next word of a list with commas, in small letters and with no space around it: "?" when it is longer than any
 * known one. Answers false past the last. */
static bool next_word(const char **list, char word[32]) {
    const char *at = *list;
    if (!at) return false;
    size_t size = strcspn(at, ",");
    *list = at[size] ? at + size + 1 : NULL;
    while (size > 0 && isspace((unsigned char)*at)) at++, size--;
    while (size > 0 && isspace((unsigned char)at[size - 1])) size--;
    if (size > 31) at = "?", size = 1;
    for (size_t i = 0; i < size; i++) word[i] = (char)tolower((unsigned char)at[i]);
    word[size] = 0;
    return true;
}

static uint32_t trace_mask_of(const char *list) {
    static const struct { const char *word; uint32_t kinds; bool alone; } known[] = {
        { "debug", TRACE_ALL, true }, { "1", TRACE_ALL, true }, { "on", TRACE_ALL, true }, { "true", TRACE_ALL, true },
        { "yes", TRACE_ALL, true }, { "full", TRACE_ALL, true }, { "all", TRACE_ALL, false },
        { "input", RAVINE_LINUX_TRACE_INPUT, false }, { "hittest", RAVINE_LINUX_TRACE_INPUT, false },
        { "focus", RAVINE_LINUX_TRACE_FOCUS, false }, { "panel", RAVINE_LINUX_TRACE_PANEL, false },
        { "store", RAVINE_LINUX_TRACE_STORE, false }, { "hot", RAVINE_LINUX_TRACE_HOT, false },
        { "invariants", RAVINE_LINUX_TRACE_INVARIANTS, false },
    };
    bool alone = list && !strchr(list, ',');
    uint32_t mask = 0;
    for (char word[32]; next_word(&list, word);) {
        if (!word[0]) continue;
        uint32_t kinds = 0;
        for (size_t i = 0; i < sizeof known / sizeof *known; i++) {
            if (strcmp(word, known[i].word) == 0 && (alone || !known[i].alone)) kinds = known[i].kinds;
        }
        if (kinds == 0) return 0;
        mask |= kinds;
    }
    return mask;
}

/* The number the variable `name` holds, 0 for none, or `otherwise` when it holds no number. */
static uint64_t trace_number(const char *name, uint64_t otherwise) {
    const char *list = getenv(name);
    char word[32];
    if (!next_word(&list, word) || list || !word[0]) return otherwise;
    if (strcmp(word, "none") == 0) return 0;
    return word[strspn(word, "0123456789")] ? otherwise : strtoull(word, NULL, 10);
}

/* `path` with no space around it, for free(), or NULL when nothing is left. */
static char *trace_path(const char *path) {
    if (!path) return NULL;
    while (isspace((unsigned char)*path)) path++;
    size_t size = strlen(path);
    while (size > 0 && isspace((unsigned char)path[size - 1])) size--;
    return size > 0 ? strndup(path, size) : NULL;
}

/* ---- Its files ---- */

static int trace_open(const char *path, struct stat *is) {
    int fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (fstat(fd, is) == 0 && S_ISREG(is->st_mode) && is->st_uid == geteuid() && (is->st_mode & 0077) == 0 && is->st_nlink == 1) return fd;
    close(fd);
    return -1;
}

/* Answers how many bytes were taken: what cannot be written at once is dropped, since nobody here waits for a reader. */
static size_t trace_write(int fd, const char *bytes, size_t len) {
    size_t wrote = 0;
    while (wrote < len) {
        ssize_t n = write(fd, bytes + wrote, len - wrote);
        if (n > 0) wrote += (size_t)n;
        else if (n == 0 || errno != EINTR) break;
    }
    return wrote;
}

/* Adds a line to the file whole or, on a full disk, not at all, and closes it. */
static bool trace_add(int fd, const struct stat *is, const char *line, size_t len) {
    size_t wrote = trace_write(fd, line, len);
    if (wrote > 0 && wrote < len && ftruncate(fd, is->st_size) != 0) wrote = 0;
    close(fd);
    return wrote == len;
}

/* Writes a line to standard error, and first ends the one before when that was not whole. */
static bool trace_say(const char *line, size_t len) {
    int fd = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) return false;
    /* A copy of a descriptor shares its flags with every process that has the same standard error, such as the shell
     * Ravine was started from: they are put back once the line is written. */
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (g_trace.cut && rv_linux_write_nosigpipe(fd, (const uint8_t *)"\n", 1)) g_trace.cut = false;
    bool whole = !g_trace.cut && rv_linux_write_nosigpipe(fd, (const uint8_t *)line, len);
    g_trace.cut = !whole;
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags);
    close(fd);
    return whole;
}

/* Adds an event's line to the stream. A full file gives its name to an empty one and is kept beside it, in place of
 * the one kept before, so that recording goes on and at most two are there. Its name is taken from it only while it is
 * still the file just checked; when it cannot be, the file is emptied. */
static void trace_stream_locked(const char *line, size_t len) {
    uint64_t most = g_trace.max_events ?: UINT64_MAX, room = g_trace.max_bytes ?: UINT64_MAX;
    if (!g_trace.event_path) {
        if (g_trace.file_events >= most || len > room || g_trace.said_bytes > room - len) return;
        g_trace.file_events++;
        g_trace.said_bytes += len;
        (void)trace_say(line, len);
        return;
    }
    struct stat is, named;
    int fd = trace_open(g_trace.event_path, &is);
    if (fd < 0) return;
    if (is.st_size == 0) g_trace.file_events = 0;
    if (is.st_size > 0 && (g_trace.file_events >= most || len > room || (uint64_t)is.st_size > room - len)) {
        bool mine = lstat(g_trace.event_path, &named) == 0 && named.st_dev == is.st_dev && named.st_ino == is.st_ino;
        if (mine && rename(g_trace.event_path, g_trace.old_event_path) != 0) {
            if (ftruncate(fd, 0) != 0) {
                close(fd);
                return;
            }
            is.st_size = 0;
        } else {
            close(fd);
            fd = trace_open(g_trace.event_path, &is);
            if (fd < 0) return;
        }
        g_trace.file_events = 0;
    }
    if (trace_add(fd, &is, line, len)) g_trace.file_events++;
}

/* ---- A dump's line ---- */

typedef struct { char *at, *end; } TracePage;

static void trace_put(TracePage *page, const char *bytes, size_t len) {
    if (len == 0 || len > (size_t)(page->end - page->at)) return;
    memcpy(page->at, bytes, len);
    page->at += len;
}

/* The most bytes trace_rest_locked can need. */
static size_t trace_rest_size_locked(void) {
    size_t size = g_trace.looks_len + g_trace.state_len + 512;
    for (uint32_t i = 0; i < g_trace.ring_count; i++) size += g_trace.ring[(g_trace.ring_first + i) % g_trace.ring_cap]->len;
    return size;
}

/* Writes in `out` a dump's members but its first ones, the end of the object and that of the line. When `cap` is too
 * small for all of it, the oldest events are left out. Answers how many bytes that is. */
static size_t trace_rest_locked(char *out, size_t cap) {
    TracePage page = { out, out + cap };
    char counts[256];
    int size = snprintf(counts, sizeof counts,
        "\"trace\":{\"seq\":%" PRIu64 ",\"failed\":%" PRIu64 ",\"refusals\":%" PRIu64 ",\"dumps\":%" PRIu64
        ",\"dropped_events\":%" PRIu64 ",\"native_orphan\":%s},\"app\":",
        g_trace.seq, g_trace.failed, g_trace.refusals, g_trace.dumps, g_trace.dropped, g_trace.apart >= 2 ? "true" : "false");
    if (g_trace.looks_len > 0 && g_trace.looks_len + g_trace.state_len + 512 <= cap) {
        trace_put(&page, g_trace.looks, g_trace.looks_len);
        trace_put(&page, ",", 1);
    }
    trace_put(&page, counts, (size_t)size);
    if (g_trace.state_len > 0) trace_put(&page, g_trace.state, g_trace.state_len);
    else trace_put(&page, "null", 4);
    trace_put(&page, ",\"ring\":[", 9);
    size_t room = (size_t)(page.end - page.at) - 3;
    uint32_t first = g_trace.ring_count;
    while (first > 0) {
        size_t next = g_trace.ring[(g_trace.ring_first + first - 1) % g_trace.ring_cap]->len;
        if (next > room) break;
        room -= next;
        first--;
    }
    for (uint32_t i = first; i < g_trace.ring_count; i++) {
        TraceLine *line = g_trace.ring[(g_trace.ring_first + i) % g_trace.ring_cap];
        if (i > first) trace_put(&page, ",", 1);
        trace_put(&page, line->bytes, line->len - 1);
    }
    trace_put(&page, "]}\n", 3);
    return (size_t)(page.at - out);
}

/* ---- Recording ---- */

/* `stem` of `size` bytes and `ending`, for free(). */
static char *trace_named(const char *stem, size_t size, const char *ending) {
    size_t end = strlen(ending);
    char *name = malloc(size + end + 1);
    if (!name) return NULL;
    memcpy(name, stem, size);
    memcpy(name + size, ending, end + 1);
    return name;
}

static void trace_load_locked(void) {
    uint32_t mask = trace_mask_of(getenv("RAVINE_TRACE"));
    if (mask != 0) {
        uint64_t ring = trace_number("RAVINE_TRACE_RING", TRACE_RING);
        g_trace.ring_cap = ring < 1 ? 1 : ring > TRACE_RING_MOST ? TRACE_RING_MOST : (uint32_t)ring;
        g_trace.ring = calloc(g_trace.ring_cap, sizeof *g_trace.ring);
        g_trace.max_events = trace_number("RAVINE_TRACE_MAX_EVENTS", 100000);
        g_trace.max_bytes = trace_number("RAVINE_TRACE_MAX_BYTES", 64 << 20);
        g_trace.lost_seen = atomic_load(&g_lost);
        char *file = trace_path(getenv("RAVINE_TRACE_FILE"));
        if (file) {
            size_t size = strlen(file), stem = size >= 6 && strcmp(file + size - 6, ".jsonl") == 0 ? size - 6 : size;
            g_trace.event_path = trace_named(file, stem, ".events.jsonl");
            g_trace.old_event_path = trace_named(file, stem, ".events.jsonl.1");
            g_trace.dump_path = file;
        }
        if (!g_trace.ring || (file && (!g_trace.event_path || !g_trace.old_event_path))) mask = 0;
    }
    atomic_store(&g_trace_mask, mask);
    atomic_store(&g_trace_ready, true);
}

uint32_t ravine_linux_trace_mask(void) {
    if (atomic_load(&g_trace_ready)) return atomic_load(&g_trace_mask);
    (void)pthread_mutex_lock(&g_trace_lock);
    if (!atomic_load(&g_trace_ready)) trace_load_locked();
    (void)pthread_mutex_unlock(&g_trace_lock);
    return atomic_load(&g_trace_mask);
}

void rv_trace_reset_for_test(void) {
    (void)pthread_mutex_lock(&g_trace_lock);
    for (uint32_t i = 0; i < g_trace.ring_cap && g_trace.ring; i++) free(g_trace.ring[i]);
    free(g_trace.ring);
    free(g_trace.dump_path);
    free(g_trace.event_path);
    free(g_trace.old_event_path);
    free(g_trace.looks);
    memset(&g_trace, 0, sizeof g_trace);
    g_last_signal_dump_ns = 0;
    for (uint32_t kind = 0; kind < TRACE_KINDS; kind++) atomic_store(&g_trace_dumps_due[kind], 0);
    atomic_store(&g_trace_ahead_ns, 0);
    atomic_store(&g_trace_mask, 0);
    atomic_store(&g_trace_ready, false);
    (void)pthread_mutex_unlock(&g_trace_lock);
}

void rv_trace_advance_for_test(uint64_t ms) { atomic_fetch_add(&g_trace_ahead_ns, ms * 1000000u); }

/* Records one event of the kind numbered `kind`. `guarded` says that the secret field has the keyboard: only an event
 * that names a key which types nothing is then recorded, and none of the others is counted, for that would say how
 * much was typed. Answers whether the event may also dump. */
static bool trace_record(uint32_t kind, const uint8_t *event, size_t len, bool guarded) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    int64_t ms = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
    bool good = len <= TRACE_EVENT_CAP && json_is_object(event, len);
    TraceSaid said = { 0 };
    TraceLine *line = good ? malloc(sizeof *line + len + 128) : NULL;
    size_t used = 0;
    if (line) used = trace_members(line->bytes + 100, event, len, &said);
    if (guarded && !(said.control && !memchr(event, '\\', len) && !has_text((const char *)event, len, "edit")
            && !has_text((const char *)event, len, "char") && !has_text((const char *)event, len, "text"))) {
        free(line);
        return false;
    }
    (void)pthread_mutex_lock(&g_trace_lock);
    if (!line || !g_trace.ring) {
        g_trace.dropped++;
        (void)pthread_mutex_unlock(&g_trace_lock);
        free(line);
        return true;
    }
    int head = snprintf(line->bytes, 100, "{\"seq\":%" PRIu64 ",\"ts_ms\":%" PRId64 ",\"cat\":\"%s\"", ++g_trace.seq, ms, TRACE_NAMES[kind]);
    memmove(line->bytes + head, line->bytes + 100, used);
    line->len = (size_t)head + used;
    memcpy(line->bytes + line->len, "}\n", 2);
    line->len += 2;
    if (1u << kind == RAVINE_LINUX_TRACE_INVARIANTS && said.broke) g_trace.failed++;
    if (1u << kind == RAVINE_LINUX_TRACE_STORE && has_text((const char *)event, len, "refusal\"")) g_trace.refusals++;
    uint32_t at = (g_trace.ring_first + g_trace.ring_count) % g_trace.ring_cap;
    if (g_trace.ring_count == g_trace.ring_cap) g_trace.ring_first = (g_trace.ring_first + 1) % g_trace.ring_cap;
    else g_trace.ring_count++;
    free(g_trace.ring[at]);
    g_trace.ring[at] = line;
    trace_stream_locked(line->bytes, line->len);
    (void)pthread_mutex_unlock(&g_trace_lock);
    return true;
}

static bool on_main_thread(void) {
#if defined(__linux__)
    return (pid_t)syscall(SYS_gettid) == getpid();
#elif defined(__APPLE__)
    return pthread_main_np() != 0;
#else
    return true;
#endif
}

static bool trace_write_dump(const char *event, const char *req, const char *reason);

/* Where it is kept when the last dump by itself was: one time for a kind, and one for each invariant, so that one which
 * breaks hides no other. An invariant with no place yet has that of the one dumped for longest ago. */
static uint64_t *trace_last_auto_locked(uint32_t kind, uint64_t name) {
    if (1u << kind != RAVINE_LINUX_TRACE_INVARIANTS) return &g_trace.auto_at[kind];
    TraceNamed *place = g_trace.named;
    for (TraceNamed *one = g_trace.named; one < g_trace.named + TRACE_NAMED; one++) {
        if (one->at != 0 && one->name == name) return &one->at;
        if (one->at < place->at) place = one;
    }
    *place = (TraceNamed){ .name = name };
    return &place->at;
}

/* Dumps on behalf of an event of the kind numbered `kind`, which trace_name calls `name`. What a dump says of the
 * windows is the main thread's: for another thread, it dumps from its next poll_event. */
static void trace_dump_by_itself(uint32_t kind, uint64_t name) {
    (void)pthread_mutex_lock(&g_trace_lock);
    uint64_t now = rv_linux_mono_ns() + atomic_load(&g_trace_ahead_ns);
    uint64_t *last = trace_last_auto_locked(kind, name);
    bool due = g_trace.auto_dumps < TRACE_AUTO_DUMPS && (*last == 0 || (now >= *last && now - *last >= TRACE_AUTO_INTERVAL_NS));
    if (due) {
        g_trace.auto_dumps++;
        *last = now;
    }
    (void)pthread_mutex_unlock(&g_trace_lock);
    if (!due) return;
    if (on_main_thread()) {
        (void)trace_write_dump("ravine_linux.dump", NULL, TRACE_NAMES[kind]);
        return;
    }
    atomic_fetch_add(&g_trace_dumps_due[kind], 1);
    rv_linux_lock();
    wake_locked();
    rv_linux_unlock();
}

static void trace_service_due(void) {
    for (uint32_t kind = 0; kind < TRACE_KINDS; kind++) {
        uint32_t due = atomic_exchange(&g_trace_dumps_due[kind], 0);
        for (; due > 0; due--) (void)trace_write_dump("ravine_linux.dump", NULL, TRACE_NAMES[kind]);
    }
}

void ravine_linux_trace_event(uint32_t kind, const uint8_t *event, size_t event_len) {
    uint32_t mask = ravine_linux_trace_mask(), wanted = kind & mask;
    bool dumps = mask != 0 && (kind & RAVINE_LINUX_TRACE_DUMP) != 0;
    if (wanted == 0 && !dumps) return;
    bool guarded = (kind & RAVINE_LINUX_TRACE_INPUT) != 0 && rv_secret_field_is_focused();
    uint32_t of = (kind & TRACE_ALL) ? (kind & TRACE_ALL) : RAVINE_LINUX_TRACE_DUMP;
    /* An event of a kind that is off is not recorded, and may still ask for a dump. A dump may come with no event. */
    if (wanted != 0) of = wanted;
    bool alone = of == RAVINE_LINUX_TRACE_DUMP;
    if (wanted != 0 || (alone && event_len > 0)) {
        if (!trace_record((uint32_t)__builtin_ctz(of), event, event_len, guarded)) return;
    } else if (guarded) {
        return;
    }
    if (dumps) trace_dump_by_itself((uint32_t)__builtin_ctz(of), trace_name(event, event_len));
}

/* Counts what the queue lost since this was last called: a recipe's end is pushed under the queue's lock, where nothing
 * can be recorded. */
static void trace_queue_lost(void) {
    if (atomic_load(&g_lost) == atomic_load(&g_lost_told) || ravine_linux_trace_mask() == 0) return;
    (void)pthread_mutex_lock(&g_trace_lock);
    uint64_t lost = atomic_load(&g_lost);
    g_trace.dropped += lost - g_trace.lost_seen;
    bool first = lost > g_trace.lost_seen && !g_trace.drop_told;
    if (first) g_trace.drop_told = true;
    g_trace.lost_seen = lost;
    atomic_store(&g_lost_told, lost);
    (void)pthread_mutex_unlock(&g_trace_lock);
    static const char said[] = "{\"event\":\"invariant.broken\",\"name\":\"event_queue_full\",\"ok\":false}";
    if (first) ravine_linux_trace_event(RAVINE_LINUX_TRACE_INVARIANTS, (const uint8_t *)said, sizeof said - 1);
}

void ravine_linux_trace_state(const uint8_t *state, size_t state_len, uint32_t natives) {
    if (ravine_linux_trace_mask() == 0) return;
    trace_queue_lost();
    bool secret = rv_secret_field_is_mounted(), pane = rv_text_pane_is_mounted();
    bool wants_secret = (natives & 1) != 0, wants_pane = (natives & 2) != 0;
    bool good = state_len > 0 && state_len <= TRACE_STATE_CAP && json_is_object(state, state_len);
    (void)pthread_mutex_lock(&g_trace_lock);
    if (good) {
        memcpy(g_trace.state, state, state_len);
        json_flatten(g_trace.state, state_len);
        g_trace.state_len = state_len;
    } else if (state_len > 0) {
        g_trace.dropped++;
    }
    /* The view comes and goes just after Blood says so: once is not enough. */
    bool apart = secret != wants_secret || pane != wants_pane, was = g_trace.apart >= 2;
    g_trace.apart = !apart ? 0 : was ? g_trace.apart : g_trace.apart + 1;
    bool orphaned = g_trace.apart >= 2;
    (void)pthread_mutex_unlock(&g_trace_lock);
    /* Said when it breaks, with a dump, and when it holds again: never twice the same. */
    if (orphaned == was || (ravine_linux_trace_mask() & RAVINE_LINUX_TRACE_INVARIANTS) == 0) return;
    char said[256];
    int size = snprintf(said, sizeof said,
        "{\"event\":\"invariant.%s\",\"name\":\"native_orphan\",\"ok\":%s,\"broken\":%s,\"secret_expected\":%s,\"secret_mounted\":%s,"
        "\"pane_expected\":%s,\"pane_mounted\":%s}",
        orphaned ? "broken" : "clear", orphaned ? "false" : "true", orphaned ? "true" : "false",
        wants_secret ? "true" : "false", secret ? "true" : "false", wants_pane ? "true" : "false", pane ? "true" : "false");
    ravine_linux_trace_event(RAVINE_LINUX_TRACE_INVARIANTS | (orphaned ? RAVINE_LINUX_TRACE_DUMP : 0), (const uint8_t *)said, (size_t)size);
}

/* ---- The views of this folder, looked for in the two windows that can hold them ---- */

bool rv_secret_field_is_mounted(void) {
    return ravine_linux_secret_is_visible(g_main_win.host) || ravine_linux_secret_is_visible(g_deck_win.host);
}

bool rv_text_pane_is_mounted(void) {
    return ravine_linux_text_pane_is_visible(g_main_win.host) || ravine_linux_text_pane_is_visible(g_deck_win.host);
}

/* The main thread also asks the field itself, so that one whose notice was missed is still found. */
bool rv_secret_field_is_focused(void) {
    if (atomic_load(&g_secret_focus) > 0) return true;
    return on_main_thread() && (ravine_linux_secret_is_focused(g_main_win.host) || ravine_linux_secret_is_focused(g_deck_win.host));
}

/* Locale-independent 1-decimal formatter; sanitizes NaN/Inf to 0.0 so JSON is always valid. */
static bool append_fixed1(char *buf, size_t cap, size_t *pos, float v) {
    if (!isfinite(v)) {
        return rv_linux_json_append_raw(buf, cap, pos, "0.0");
    }
    double dv = (double)v;
    if (dv > 1e9) dv = 1e9;
    if (dv < -1e9) dv = -1e9;
    double scaled = dv * 10.0;
    long long tenths = (long long)(scaled >= 0.0 ? scaled + 0.5 : scaled - 0.5);
    char tmp[48];
    if (tenths < 0) {
        unsigned long long mag = (unsigned long long)(-(tenths + 1)) + 1ULL;
        snprintf(tmp, sizeof tmp, "-%llu.%llu", mag / 10ULL, mag % 10ULL);
    } else {
        unsigned long long mag = (unsigned long long)tenths;
        snprintf(tmp, sizeof tmp, "%llu.%llu", mag / 10ULL, mag % 10ULL);
    }
    return rv_linux_json_append_raw(buf, cap, pos, tmp);
}

static bool append_window_json(char *buf, size_t cap, size_t *pos, const WindowPlace *w) {
    if (!w || w->host == 0) {
        return rv_linux_json_append_raw(buf, cap, pos, "null");
    }
    return rv_linux_json_append_raw(buf, cap, pos, "{\"frame\":[")
        && append_fixed1(buf, cap, pos, w->x)
        && rv_linux_json_append_raw(buf, cap, pos, ",")
        && append_fixed1(buf, cap, pos, w->y)
        && rv_linux_json_append_raw(buf, cap, pos, ",")
        && append_fixed1(buf, cap, pos, w->w)
        && rv_linux_json_append_raw(buf, cap, pos, ",")
        && append_fixed1(buf, cap, pos, w->h)
        && rv_linux_json_append_raw(buf, cap, pos, "],\"visible\":")
        && rv_linux_json_append_raw(buf, cap, pos, w->visible ? "true}" : "false}");
}

/* ---- Dumps ---- */

/* What a dump says of the windows. The names of the computers in the menu are in it. A secret or a text that was typed
 * never is, nor what a computer answered. The text pane keeps to itself whether it has the keyboard: while one is
 * shown, who has it is `other`. The host says whether the app is in front, not which window is: the panel takes the
 * keyboard whenever it is shown. */
static void trace_look(void) {
    char *looks = malloc(TRACE_LOOKS_CAP);
    if (!looks) return;
    rv_linux_lock();
    uint32_t queued = g_count;
    bool active = g_app_active;
    rv_linux_unlock();
    uint64_t bits = current_appearance_bits();
    size_t cap = TRACE_LOOKS_CAP, pos = 0;
    looks[0] = '\0';
    bool ok = rv_linux_json_append_raw(looks, cap, &pos, "\"computers\":[");
    for (size_t i = 0; ok && i < g_menu_computer_count; i++) {
        /* Each byte of a name is six in the line at most. */
        if (pos + 6 * sizeof g_menu_computers[i].name + 1024 >= cap) break;
        if (i > 0) ok = rv_linux_json_append_raw(looks, cap, &pos, ",");
        ok = ok && rv_linux_json_append_str(looks, cap, &pos, g_menu_computers[i].name, strlen(g_menu_computers[i].name));
    }
    ok = ok && rv_linux_json_append_raw(looks, cap, &pos, "],\"connected\":")
            && rv_linux_json_append_raw(looks, cap, &pos, g_tray.connected ? "true" : "false")
            && rv_linux_json_append_raw(looks, cap, &pos, ",\"dark\":")
            && rv_linux_json_append_raw(looks, cap, &pos, (bits & RAVINE_LINUX_DARK) ? "true" : "false")
            && rv_linux_json_append_raw(looks, cap, &pos, ",\"deck\":")
            && append_window_json(looks, cap, &pos, &g_deck_win);
    char mid[160];
    snprintf(mid, sizeof mid, ",\"events\":%u,\"less_motion\":%s,\"look\":\"%s\",\"main\":",
             queued, (bits & RAVINE_LINUX_LESS_MOTION) ? "true" : "false", LOOK_NAMES[g_look < 3 ? g_look : 0]);
    ok = ok && rv_linux_json_append_raw(looks, cap, &pos, mid) && append_window_json(looks, cap, &pos, &g_main_win);
    bool secret = rv_secret_field_is_mounted(), pane = rv_text_pane_is_mounted();
    char tail[384];
    snprintf(tail, sizeof tail,
             ",\"materials\":\"wgsl\",\"more_contrast\":%s,\"native\":{\"first_responder\":\"%s\",\"key_window\":\"%s\","
             "\"pane_mounted\":%s,\"secret_mounted\":%s},\"previews\":%zu,\"waiting\":%u",
             (bits & RAVINE_LINUX_MORE_CONTRAST) ? "true" : "false",
             rv_secret_field_is_focused() ? "secret" : !active ? "none" : pane ? "other" : "blood",
             !active ? "none" : g_deck_win.host != 0 && g_deck_win.visible ? "deck" : g_main_win.host != 0 ? "main" : "other",
             pane ? "true" : "false", secret ? "true" : "false", rv_linux_preview_active_count(), g_tray.waiting_count);
    ok = ok && rv_linux_json_append_raw(looks, cap, &pos, tail);
    if (!ok) {
        free(looks);
        return;
    }
    (void)pthread_mutex_lock(&g_trace_lock);
    free(g_trace.looks);
    g_trace.looks = looks;
    g_trace.looks_len = pos;
    (void)pthread_mutex_unlock(&g_trace_lock);
}

/* Writes one line: what it is and who asked for it, then all the recorder holds. When RAVINE_TRACE_FILE is set, it must
 * be a single-link regular file owned by this user with no group/other permissions; rejected paths are refused without
 * falling back to standard error. Main thread only. */
static bool trace_write_dump(const char *event, const char *req, const char *reason) {
    if (ravine_linux_trace_mask() == 0) return false;
    trace_queue_lost();
    trace_look();
    char head[1536];
    size_t pos = 0;
    snprintf(head, sizeof head, "{\"event\":\"%s\",\"pid\":%ld,", event, (long)getpid());
    pos = strlen(head);
    bool ok = !reason || (rv_linux_json_append_raw(head, sizeof head, &pos, "\"reason\":")
        && rv_linux_json_append_str(head, sizeof head, &pos, reason, strlen(reason)) && rv_linux_json_append_raw(head, sizeof head, &pos, ","));
    ok = ok && (!req || (rv_linux_json_append_raw(head, sizeof head, &pos, "\"req\":")
        && rv_linux_json_append_str(head, sizeof head, &pos, req, strlen(req)) && rv_linux_json_append_raw(head, sizeof head, &pos, ",")));
    if (!ok) return false;
    (void)pthread_mutex_lock(&g_trace_lock);
    g_trace.dumps++;
    size_t size = pos + trace_rest_size_locked();
    if (size > TRACE_DUMP_CAP) size = TRACE_DUMP_CAP;
    char *line = malloc(size);
    bool written = false;
    if (line) {
        memcpy(line, head, pos);
        size_t len = pos + trace_rest_locked(line + pos, size - pos);
        struct stat is;
        int fd = g_trace.dump_path ? trace_open(g_trace.dump_path, &is) : -1;
        if (fd >= 0) written = trace_add(fd, &is, line, len);
        else if (!g_trace.dump_path) written = trace_say(line, len);
        free(line);
    }
    if (!written) g_trace.dumps--;
    (void)pthread_mutex_unlock(&g_trace_lock);
    return written;
}

bool rv_trace_dump_req(const char *req_id, const char *reason) {
    if (!req_id || !reason || !on_main_thread()) return false;
    return trace_write_dump("ravine_linux.dump", req_id, reason);
}

/* At most once per second, so that whoever sends the signal over and over fills no disk. */
bool ravine_linux_service_sigusr1(void) {
    if (atomic_exchange_explicit(&g_sigusr1_pending, 0, memory_order_acq_rel) == 0) return false;
    if (ravine_linux_trace_mask() == 0) return false;
    uint64_t now = rv_linux_mono_ns();
    if (g_last_signal_dump_ns != 0 && now - g_last_signal_dump_ns < SIGNAL_DUMP_INTERVAL_NS) return false;
    g_last_signal_dump_ns = now;
    return trace_write_dump("ravine_linux.sigusr1", NULL, NULL);
}

/* --------------------------------------------------------------------------
 * Menus, open_events, main window, deck, quit answering
 * -------------------------------------------------------------------------- */

static uint32_t install_menus_internal(int32_t wake_fd, bool is_eventfd) {
    int next = -1;
    if (wake_fd >= 0) {
        next = fcntl(wake_fd, F_DUPFD_CLOEXEC, 0);
        if (next < 0) return 0;
        int flags = fcntl(next, F_GETFL);
        if (flags < 0 || fcntl(next, F_SETFL, flags | O_NONBLOCK) < 0) {
            close(next);
            return 0;
        }
#if defined(F_SETNOSIGPIPE)
        (void)fcntl(next, F_SETNOSIGPIPE, 1);
#else
        if (!is_eventfd) {
            struct sigaction cur_pipe;
            if (sigaction(SIGPIPE, NULL, &cur_pipe) == 0 && cur_pipe.sa_handler == SIG_DFL) {
                (void)signal(SIGPIPE, SIG_IGN);
            }
        }
#endif
    }

    sigset_t usr1_set, old_set;
    sigemptyset(&usr1_set);
    sigaddset(&usr1_set, SIGUSR1);
    bool usr1_blocked = (pthread_sigmask(SIG_BLOCK, &usr1_set, &old_set) == 0);

    rv_linux_lock();
    int old = g_wake;
    g_wake = next;
    g_wake_is_eventfd = (next >= 0) && is_eventfd;
    atomic_store_explicit(&g_async_wake, pack_async_wake(g_wake, g_wake_is_eventfd), memory_order_release);
    if (g_count > 0) wake_locked();
    rv_linux_unlock();

    if (old >= 0) close(old);
    if (usr1_blocked) (void)pthread_sigmask(SIG_SETMASK, &old_set, NULL);

    if (g_installed) return 1;
    g_installed = true;

    install_sigusr1_once();
    load_prefs_once();
    (void)ravine_linux_portal_refresh(NULL);
    start_sleep_watch();
    push_appearance();
    return 1;
}

uint32_t ravine_linux_install_menus(int32_t wake_fd) {
    return install_menus_internal(wake_fd, false);
}

int32_t ravine_linux_open_events(void) {
    if (g_waited_on >= 0) return g_waited_on;
#if defined(__linux__)
    int efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (efd < 0) return -1;
    if (install_menus_internal(efd, true) == 0) {
        close(efd);
        return -1;
    }
    g_waited_on = efd;
    return efd;
#else
    int ends[2] = { -1, -1 };
    if (rv_linux_pipe_cloexec(ends) != 0) return -1;
    int flags = fcntl(ends[0], F_GETFL);
    bool made = (flags >= 0 && fcntl(ends[0], F_SETFL, flags | O_NONBLOCK) == 0 &&
                 install_menus_internal(ends[1], false) != 0);
    close(ends[1]);
    if (made) {
        g_waited_on = ends[0];
        return ends[0];
    }
    close(ends[0]);
    return -1;
#endif
}

static size_t trim_utf8_prefix(const uint8_t *s, size_t max_len) {
    if (!s || max_len == 0) return 0;
    size_t end = max_len;
    while (end > 0) {
        size_t i = end - 1u;
        while (i > 0 && (s[i] & 0xC0u) == 0x80u) i--;
        uint8_t lead = s[i];
        size_t want = (lead < 0x80u) ? 1u
                    : (lead >= 0xC2u && lead <= 0xDFu) ? 2u
                    : (lead >= 0xE0u && lead <= 0xEFu) ? 3u
                    : (lead >= 0xF0u && lead <= 0xF4u) ? 4u : 0u;
        size_t avail = end - i;
        if (want == 0u || avail < want) {
            end = i;
            continue;
        }
        if ((want == 3u && ((lead == 0xE0u && s[i + 1] < 0xA0u) || (lead == 0xEDu && s[i + 1] > 0x9Fu))) ||
            (want == 4u && ((lead == 0xF0u && s[i + 1] < 0x90u) || (lead == 0xF4u && s[i + 1] > 0x8Fu)))) {
            end = i;
            continue;
        }
        return i + want;
    }
    return 0;
}

void ravine_linux_set_menus(
    const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state) {
    g_menu_state = state;
    g_menu_computer_count = 0;
    if (!ids || !names || names_len == 0 || count == 0) return;

    size_t pos = 0;
    size_t idx = 0;
    while (idx < count && idx < MAX_MENU_COMPUTERS && pos <= names_len) {
        size_t start = pos;
        while (pos < names_len && names[pos] != '\n') pos++;
        size_t nlen = pos - start;
        if (nlen >= sizeof g_menu_computers[idx].name) {
            nlen = trim_utf8_prefix(names + start, sizeof g_menu_computers[idx].name - 1u);
        }
        g_menu_computers[idx].id = ids[idx];
        if (nlen > 0) memcpy(g_menu_computers[idx].name, names + start, nlen);
        g_menu_computers[idx].name[nlen] = '\0';
        idx++;
        if (pos >= names_len) break;
        pos++; /* skip '\n' */
    }
    g_menu_computer_count = idx;
}

size_t ravine_linux_get_menus(RavineLinuxMenuItem *out_items, size_t cap, uint32_t *out_state) {
    if (out_state) *out_state = g_menu_state;
    if (out_items && cap > 0) {
        size_t copy = g_menu_computer_count < cap ? g_menu_computer_count : cap;
        if (copy > 0) memcpy(out_items, g_menu_computers, copy * sizeof(RavineLinuxMenuItem));
    }
    return g_menu_computer_count;
}

uint32_t ravine_linux_configure_main_window(uint64_t host) {
    if (host == 0) return 0;
    g_main_win.host = host;
    return 1;
}

uint32_t ravine_linux_configure_deck(uint64_t host) {
    if (host == 0) return 0;
    g_deck_win.host = host;
    return 1;
}

void ravine_linux_set_window_geometry(
    uint64_t host, bool visible, float x, float y, float w, float h) {
    if (host == 0) return;
    if (g_main_win.host == host) {
        g_main_win.visible = visible;
        g_main_win.x = x;
        g_main_win.y = y;
        g_main_win.w = w;
        g_main_win.h = h;
    }
    if (g_deck_win.host == host) {
        g_deck_win.visible = visible;
        g_deck_win.x = x;
        g_deck_win.y = y;
        g_deck_win.w = w;
        g_deck_win.h = h;
    }
}

void ravine_linux_note_window_closed(uint64_t host) {
    if (host == 0) return;
    /* The field goes with its window and says nothing of the keyboard. */
    if (ravine_linux_secret_is_focused(host)) atomic_fetch_sub(&g_secret_focus, 1);
    if (g_main_win.host == host) memset(&g_main_win, 0, sizeof g_main_win);
    if (g_deck_win.host == host) memset(&g_deck_win, 0, sizeof g_deck_win);
    ravine_linux_secret_on_window_close(host);
    rv_linux_text_pane_on_window_close(host);
}

uint32_t ravine_linux_answer_quit(bool quit) {
    (void)quit;
    rv_linux_lock();
    uint32_t answered = g_pending_quits;
    g_pending_quits = 0;
    rv_linux_unlock();
    return answered;
}

/* --------------------------------------------------------------------------
 * Fonts and custom WGSL materials
 * -------------------------------------------------------------------------- */

static bool has_font_ext(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot[1] == '\0') return false;
    const char *ext = dot + 1;
    size_t len = strlen(ext);
    return str_ieq_trimmed(ext, len, "ttf") ||
           str_ieq_trimmed(ext, len, "otf") ||
           str_ieq_trimmed(ext, len, "woff2");
}

#if defined(__linux__)
typedef int (*FnFcConfigAppFontAddFile)(void *config, const unsigned char *file);
static FnFcConfigAppFontAddFile g_fc_add_font = NULL;
static bool                     g_fc_probed = false;

static void ensure_fontconfig(void) {
    if (g_fc_probed) return;
    g_fc_probed = true;
    void *lib = dlopen("libfontconfig.so.1", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return;
    void *sym = dlsym(lib, "FcConfigAppFontAddFile");
    if (sym) memcpy(&g_fc_add_font, &sym, sizeof sym);
}
#endif

uint32_t ravine_linux_register_fonts(const uint8_t *dir, size_t dir_len) {
    if (!dir || dir_len == 0 || dir_len >= PATH_MAX || memchr(dir, '\0', dir_len) != NULL) {
        return 0;
    }
    char folder[PATH_MAX];
    memcpy(folder, dir, dir_len);
    folder[dir_len] = '\0';

    DIR *d = opendir(folder);
    if (!d) return 0;

#if defined(__linux__)
    ensure_fontconfig();
#endif

    uint32_t count = 0;
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        if (!has_font_ext(ent->d_name)) continue;
        char full[PATH_MAX];
        int n = snprintf(full, sizeof full, "%s/%s", folder, ent->d_name);
        if (n <= 0 || (size_t)n >= sizeof full) continue;
        struct stat st;
        if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
#if defined(__linux__)
        if (g_fc_add_font && g_fc_add_font(NULL, (const unsigned char *)full) != 0) {
            count++;
        }
#else
        count++;
#endif
    }
    closedir(d);
    return count;
}

/* Exact embedded copy of ui-blood/linux/materials.wgsl (verified byte-for-byte in linux_shim_tests.c). */
static const char RV_MATERIALS_WGSL[] =
    "// Ravine custom material fragment shaders for Linux wgpu Vulkan (ui-blood/linux/materials.wgsl).\n"
    "//\n"
    "// Pixel-exact WGSL port of ui-blood/mac/shell_shim.m's Metal material shaders:\n"
    "//   - slot 1: rv_raised  (raised plate with 1pt ring, satin shading, and inner top lip of strength border.x)\n"
    "//   - slot 2: rv_recess  (recessed plate with 1pt ring and 2pt inner top shadow of strength border.x)\n"
    "//   - slot 3: rv_ridge   (timeline ridge column with fixed-elevation contours, height-scaled fill, crisp crest)\n"
    "//\n"
    "// Struct layouts, packed f16x4 storage encoding (vec2<u32> via unpack2x16float), QuadVOut interface,\n"
    "// and @group(0) bindings match blood-fork/pkg/ui/linux/shaders.wgsl.inc byte for byte:\n"
    "//   @group(0) @binding(0) u:     FrameUniforms (uniform)\n"
    "//   @group(0) @binding(1) quads: array<QuadInst> (storage, read)\n"
    "//   @group(0) @binding(3) clips: array<ClipRect> (storage, read)\n"
    "//\n"
    "// Standard premultiplied source-over blend state (One, OneMinusSrcAlpha) matches wgpu_linux.c make_pso().\n"
    "\n"
    "struct QuadInst {\n"
    "    rect: vec4<f32>,\n"
    "    clip: vec4<f32>,\n"
    "    kind: u32,\n"
    "    flags: u32,\n"
    "    radii: vec2<u32>,\n"
    "    border: vec2<u32>,\n"
    "    fill: vec2<u32>,\n"
    "    second_ink: vec2<u32>,\n"
    "    shadow: vec2<u32>,\n"
    "}\n"
    "\n"
    "struct FrameUniforms {\n"
    "    viewport_pt: vec2<f32>,\n"
    "    scale: f32,\n"
    "    frame_ix: u32,\n"
    "}\n"
    "\n"
    "struct ClipRect {\n"
    "    rect: vec4<f32>,\n"
    "    radii: vec4<f32>,\n"
    "}\n"
    "\n"
    "@group(0) @binding(0) var<uniform> u: FrameUniforms;\n"
    "@group(0) @binding(1) var<storage, read> quads: array<QuadInst>;\n"
    "@group(0) @binding(3) var<storage, read> clips: array<ClipRect>;\n"
    "\n"
    "struct QuadVOut {\n"
    "    @builtin(position) pos: vec4<f32>,\n"
    "    @location(0) pt: vec2<f32>,\n"
    "    @location(1) @interpolate(flat) iid: u32,\n"
    "}\n"
    "\n"
    "fn f16x4(v: vec2<u32>) -> vec4<f32> {\n"
    "    return vec4<f32>(unpack2x16float(v.x), unpack2x16float(v.y));\n"
    "}\n"
    "\n"
    "fn to_ndc(pt: vec2<f32>) -> vec4<f32> {\n"
    "    let vp = max(u.viewport_pt, vec2<f32>(1.0));\n"
    "    return vec4<f32>((pt.x / vp.x) * 2.0 - 1.0, 1.0 - (pt.y / vp.y) * 2.0, 0.0, 1.0);\n"
    "}\n"
    "\n"
    "@vertex\n"
    "fn quad_vs(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> QuadVOut {\n"
    "    let q = quads[iid];\n"
    "    let sh = f16x4(q.shadow);\n"
    "    // Only a plain rect casts a shadow: material quads pad by 1.5pt for AA and ridge bottom edge.\n"
    "    let pad = select(1.5, sh.x * 2.4 + abs(sh.y) + 2.0, q.kind == 0u && sh.x > 0.01 && sh.w > 0.001);\n"
    "    let lo = q.rect.xy - vec2<f32>(pad);\n"
    "    let hi = q.rect.xy + q.rect.zw + vec2<f32>(pad);\n"
    "    var corners = array<vec2<f32>, 6>(\n"
    "        vec2<f32>(lo.x, lo.y), vec2<f32>(hi.x, lo.y), vec2<f32>(lo.x, hi.y),\n"
    "        vec2<f32>(hi.x, lo.y), vec2<f32>(hi.x, hi.y), vec2<f32>(lo.x, hi.y),\n"
    "    );\n"
    "    var out: QuadVOut;\n"
    "    out.pt = corners[vid];\n"
    "    out.pos = to_ndc(out.pt);\n"
    "    out.iid = iid;\n"
    "    return out;\n"
    "}\n"
    "\n"
    "// Logical point coordinates derived directly from rasterized fragment position so adjacent\n"
    "// quads sharing an edge compute identical bit-for-bit coordinates (matching Metal frag_pt).\n"
    "fn rv_frag_pt(pos: vec4<f32>) -> vec2<f32> {\n"
    "    let s = max(u.scale, 1e-4);\n"
    "    let vp = max(u.viewport_pt, vec2<f32>(1.0));\n"
    "    let px = max(round(vp * s), vec2<f32>(1.0));\n"
    "    return select((pos.xy * vp) / px, pos.xy / s, px == vp * s);\n"
    "}\n"
    "\n"
    "fn rv_cover(d: f32, aa: f32) -> f32 {\n"
    "    return clamp(0.5 - d / (2.0 * aa), 0.0, 1.0);\n"
    "}\n"
    "\n"
    "// Half-open [x0, x1) x [y0, y1) scissor clip matching Metal clip_reject (no double-blend on shared edges).\n"
    "fn rv_clip_reject(c: vec4<f32>, pt: vec2<f32>) -> bool {\n"
    "    if (all(c == vec4<f32>(0.0))) { return false; }\n"
    "    return !(c.z > 0.0) || !(c.w > 0.0) ||\n"
    "           pt.x < c.x || pt.x >= c.x + c.z ||\n"
    "           pt.y < c.y || pt.y >= c.y + c.w;\n"
    "}\n"
    "\n"
    "// Exact 4-corner CSG rounded clip coverage in [0, 1] with half-open sharp-rect fast path.\n"
    "fn rv_clip_coverage(cr: ClipRect, pt: vec2<f32>, aa: f32) -> f32 {\n"
    "    let c = cr.rect;\n"
    "    if (all(c == vec4<f32>(0.0))) { return 1.0; }\n"
    "    let x0 = c.x;\n"
    "    let y0 = c.y;\n"
    "    let x1 = c.x + c.z;\n"
    "    let y1 = c.y + c.w;\n"
    "    if (!(c.z > 0.0 && c.w > 0.0 && c.z < 1e9 && c.w < 1e9) ||\n"
    "        !(pt.x >= x0 && pt.x <= x1 && pt.y >= y0 && pt.y <= y1)) {\n"
    "        return 0.0;\n"
    "    }\n"
    "    let tl = select(0.0, cr.radii.x, cr.radii.x > 0.01 && cr.radii.x < 1e9);\n"
    "    let tr = select(0.0, cr.radii.y, cr.radii.y > 0.01 && cr.radii.y < 1e9);\n"
    "    let br = select(0.0, cr.radii.z, cr.radii.z > 0.01 && cr.radii.z < 1e9);\n"
    "    let bl = select(0.0, cr.radii.w, cr.radii.w > 0.01 && cr.radii.w < 1e9);\n"
    "    let max_r = max(max(tl, tr), max(br, bl));\n"
    "    if (max_r <= 0.01) {\n"
    "        return select(0.0, 1.0, pt.x < x1 && pt.y < y1);\n"
    "    }\n"
    "    let qbox = vec2<f32>(max(x0 - pt.x, pt.x - x1), max(y0 - pt.y, pt.y - y1));\n"
    "    var d = length(max(qbox, vec2<f32>(0.0))) + min(max(qbox.x, qbox.y), 0.0);\n"
    "    if (tl > 0.0 && pt.x < x0 + tl && pt.y < y0 + tl) { d = max(d, length(pt - vec2<f32>(x0 + tl, y0 + tl)) - tl); }\n"
    "    if (tr > 0.0 && pt.x > x1 - tr && pt.y < y0 + tr) { d = max(d, length(pt - vec2<f32>(x1 - tr, y0 + tr)) - tr); }\n"
    "    if (br > 0.0 && pt.x > x1 - br && pt.y > y1 - br) { d = max(d, length(pt - vec2<f32>(x1 - br, y1 - br)) - br); }\n"
    "    if (bl > 0.0 && pt.x < x0 + bl && pt.y > y1 - bl) { d = max(d, length(pt - vec2<f32>(x0 + bl, y1 - bl)) - bl); }\n"
    "    return clamp(0.5 - d / (2.0 * aa), 0.0, 1.0);\n"
    "}\n"
    "\n"
    "fn rv_clip_of(q: QuadInst, pt: vec2<f32>, aa: f32) -> f32 {\n"
    "    if ((q.flags & 32u) == 0u) {\n"
    "        return select(1.0, 0.0, rv_clip_reject(q.clip, pt));\n"
    "    }\n"
    "    let slot = q.flags >> 16u;\n"
    "    if (slot < 16384u && slot < arrayLength(&clips)) {\n"
    "        return rv_clip_coverage(clips[slot], pt, aa);\n"
    "    }\n"
    "    return 0.0;\n"
    "}\n"
    "\n"
    "// Abramowitz & Stegun 7.1.26 polynomial erf (max error < 1.5e-7) matching shaders.wgsl.inc.\n"
    "fn rv_poly_erf(x: f32) -> f32 {\n"
    "    let s = sign(x);\n"
    "    let a = abs(x);\n"
    "    let t = 1.0 / (1.0 + 0.3275911 * a);\n"
    "    let y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);\n"
    "    return s * y;\n"
    "}\n"
    "\n"
    "// Analytical Gaussian-convolved rounded box shadow matching shaders.wgsl.inc and shaders.metal.inc.\n"
    "fn rv_shadow_rounded_box(p: vec2<f32>, half_size: vec2<f32>, r: f32, sigma: f32, sharp: bool) -> f32 {\n"
    "    let s = max(sigma * 0.5, 0.5);\n"
    "    let inv_s = 1.0 / (1.41421356 * s);\n"
    "    let qa = abs(p);\n"
    "    if (sharp) {\n"
    "        let gx = 0.5 * (rv_poly_erf((half_size.x - qa.x) * inv_s) + rv_poly_erf((half_size.x + qa.x) * inv_s));\n"
    "        let gy = 0.5 * (rv_poly_erf((half_size.y - qa.y) * inv_s) + rv_poly_erf((half_size.y + qa.y) * inv_s));\n"
    "        return clamp(gx * gy, 0.0, 1.0);\n"
    "    }\n"
    "    let rad = clamp(r, 0.0, min(half_size.x, half_size.y));\n"
    "    let q = qa - (half_size - vec2<f32>(rad));\n"
    "    let qp = max(q, vec2<f32>(0.0));\n"
    "    let d = length(qp) + min(max(q.x, q.y), 0.0) - rad;\n"
    "    let base = 0.5 * (1.0 - rv_poly_erf(d * inv_s));\n"
    "    let delta = 3.0 * s * s / (2.0 * max(rad, 1e-3));\n"
    "    let arc = 0.6666667 * base + 0.3333333 * (0.5 * (1.0 - rv_poly_erf((d + delta) * inv_s)));\n"
    "    var corner_w = 0.0;\n"
    "    if (q.x > 0.0 && q.y > 0.0) {\n"
    "        corner_w = 1.0;\n"
    "    } else if (q.y > 0.0) {\n"
    "        corner_w = clamp(0.5 + q.x * (0.5 / s), 0.0, 1.0);\n"
    "    } else if (q.x > 0.0) {\n"
    "        corner_w = clamp(0.5 + q.y * (0.5 / s), 0.0, 1.0);\n"
    "    }\n"
    "    return clamp(mix(base, arc, corner_w), 0.0, 1.0);\n"
    "}\n"
    "\n"
    "// Rounded rectangle SDF matching shaders.wgsl.inc and shaders.metal.inc.\n"
    "fn rv_sdf_rrect(p: vec2<f32>, half_size: vec2<f32>, r: f32, squircle: bool) -> f32 {\n"
    "    let min_half = min(half_size.x, half_size.y);\n"
    "    let rad = min(r, min_half);\n"
    "    let q = abs(p) - (half_size - vec2<f32>(rad));\n"
    "    let qp = max(q, vec2<f32>(0.0));\n"
    "    var outer: f32;\n"
    "    if (squircle && rad > 1.5 && rad < min_half * 0.95 && qp.x > 0.0 && qp.y > 0.0) {\n"
    "        let ratio = rad / max(min_half, 1e-4);\n"
    "        let exp_p = mix(2.7, 2.0, smoothstep(0.55, 0.95, ratio));\n"
    "        let n = qp / rad;\n"
    "        outer = pow(pow(n.x, exp_p) + pow(n.y, exp_p), 1.0 / exp_p) * rad;\n"
    "    } else {\n"
    "        outer = length(qp);\n"
    "    }\n"
    "    return outer + min(max(q.x, q.y), 0.0) - rad;\n"
    "}\n"
    "\n"
    "struct RvSlab {\n"
    "    p: vec2<f32>,\n"
    "    h: vec2<f32>,\n"
    "    r: f32,\n"
    "    aa: f32,\n"
    "    d: f32,\n"
    "    cov: f32,\n"
    "    clip: f32,\n"
    "}\n"
    "\n"
    "fn rv_slab_of(pos: vec4<f32>, q: QuadInst) -> RvSlab {\n"
    "    var s: RvSlab;\n"
    "    if (!(q.rect.z > 0.0 && q.rect.w > 0.0)) {\n"
    "        s.cov = 0.0;\n"
    "        s.clip = 0.0;\n"
    "        return s;\n"
    "    }\n"
    "    let pt = rv_frag_pt(pos);\n"
    "    let end = q.rect.xy + q.rect.zw;\n"
    "    s.aa = 0.5 / max(u.scale, 1.0);\n"
    "    s.clip = rv_clip_of(q, pt, s.aa);\n"
    "    s.h = q.rect.zw * 0.5;\n"
    "    s.p = pt - (q.rect.xy + s.h);\n"
    "    s.r = max(f16x4(q.radii).x, 0.0);\n"
    "    s.d = rv_sdf_rrect(s.p, s.h, s.r, false);\n"
    "    let in_box = all(pt >= q.rect.xy) && all(pt < end);\n"
    "    s.cov = select(select(0.0, 1.0, in_box), rv_cover(s.d, s.aa), s.r > 0.01);\n"
    "    return s;\n"
    "}\n"
    "\n"
    "fn rv_ringed(s: RvSlab, c: vec4<f32>, ink: vec4<f32>) -> vec4<f32> {\n"
    "    let k = ink * clamp(s.cov - rv_cover(s.d + 1.0, s.aa), 0.0, 1.0);\n"
    "    return (k + c * max(s.cov - k.a, 0.0)) * s.clip;\n"
    "}\n"
    "\n"
    "// How much of its light a raised face keeps `t` of the way down: the foot of a dark face is 9% darker on screen\n"
    "// than its top, that of a light one 5.5%.\n"
    "fn rv_satin(c: vec4<f32>, t: f32) -> f32 {\n"
    "    let luma = dot(c.rgb / max(c.a, 0.0005), vec3<f32>(0.2126, 0.7152, 0.0722));\n"
    "    return pow(1.0 - mix(0.09, 0.055, smoothstep(0.05, 0.5, luma)) * t, 2.2);\n"
    "}\n"
    "\n"
    "// Slot 1: Raised plate with 1pt hairline ring (second_ink), satin shading, and inner top lip (border.x).\n"
    "@fragment\n"
    "fn rv_raised(in: QuadVOut) -> @location(0) vec4<f32> {\n"
    "    let q = quads[in.iid];\n"
    "    let s = rv_slab_of(in.pos, q);\n"
    "    if (s.cov * s.clip <= 0.0005) { discard; }\n"
    "    var c = f16x4(q.fill);\n"
    "    let lit = f16x4(q.border).x;\n"
    "    if (lit > 0.0) {\n"
    "        let t = clamp((s.p.y + s.h.y) / max(2.0 * s.h.y, 1.0), 0.0, 1.0);\n"
    "        var rgb = c.rgb * rv_satin(c, t);\n"
    "        let ih = max(s.h - vec2<f32>(1.0), vec2<f32>(0.0));\n"
    "        let ir = max(s.r - 1.0, 0.0);\n"
    "        let below = rv_cover(rv_sdf_rrect(s.p - vec2<f32>(0.0, 1.0), ih, ir, false), s.aa);\n"
    "        let lip = rv_cover(s.d + 1.0, s.aa) * (1.0 - below) * lit;\n"
    "        rgb = rgb * (1.0 - lip) + vec3<f32>(lip * c.a);\n"
    "        c = vec4<f32>(rgb, c.a);\n"
    "    }\n"
    "    return rv_ringed(s, c, f16x4(q.second_ink));\n"
    "}\n"
    "\n"
    "// Slot 2: Recessed plate with 1pt hairline ring (second_ink) and 2pt inner top shadow (border.x).\n"
    "@fragment\n"
    "fn rv_recess(in: QuadVOut) -> @location(0) vec4<f32> {\n"
    "    let q = quads[in.iid];\n"
    "    let s = rv_slab_of(in.pos, q);\n"
    "    if (s.cov * s.clip <= 0.0005) { discard; }\n"
    "    let edge = f16x4(q.border).x;\n"
    "    let ih = max(s.h - vec2<f32>(1.0), vec2<f32>(0.0));\n"
    "    let ir = max(s.r - 1.0, 0.0);\n"
    "    let dim = (1.0 - rv_shadow_rounded_box(s.p - vec2<f32>(0.0, 1.0), ih, ir, 2.0, ir <= 0.01)) * edge;\n"
    "    let c = f16x4(q.fill);\n"
    "    return rv_ringed(s, vec4<f32>(c.rgb * (1.0 - dim), c.a), f16x4(q.second_ink));\n"
    "}\n"
    "\n"
    "fn rv_lin_to_srgb(c: vec3<f32>) -> vec3<f32> {\n"
    "    let cc = clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));\n"
    "    let hi = 1.055 * pow(max(cc, vec3<f32>(0.0031308)), vec3<f32>(1.0 / 2.4)) - vec3<f32>(0.055);\n"
    "    let lo = cc * 12.92;\n"
    "    return select(hi, lo, cc <= vec3<f32>(0.0031308));\n"
    "}\n"
    "\n"
    "fn rv_srgb_to_lin(c: vec3<f32>) -> vec3<f32> {\n"
    "    let cc = clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));\n"
    "    let hi = pow(max(cc + vec3<f32>(0.055), vec3<f32>(0.09545)) / 1.055, vec3<f32>(2.4));\n"
    "    let lo = cc / 12.92;\n"
    "    return select(hi, lo, cc <= vec3<f32>(0.04045));\n"
    "}\n"
    "\n"
    "// Slot 3: Timeline ridge column, crest interpolating radii.x -> border.x points above the bottom,\n"
    "// rendered with fixed-elevation contour steps, height-scaled fill, and a crisp crest. Blends in sRGB over second_ink when opaque, else linear.\n"
    "@fragment\n"
    "fn rv_ridge(in: QuadVOut) -> @location(0) vec4<f32> {\n"
    "    let q = quads[in.iid];\n"
    "    let pt = rv_frag_pt(in.pos);\n"
    "    let w = q.rect.z;\n"
    "    let y = q.rect.y + q.rect.w - pt.y;\n"
    "    if (!(w > 0.0 && q.rect.w > 0.0) || pt.x < q.rect.x || pt.x >= q.rect.x + w || y < -1.0 || y > q.rect.w) {\n"
    "        discard;\n"
    "    }\n"
    "    let aa = 0.5 / max(u.scale, 1.0);\n"
    "    let clip = rv_clip_of(q, pt, aa);\n"
    "    let h0 = f16x4(q.radii).x;\n"
    "    let h1 = f16x4(q.border).x;\n"
    "    let h = mix(h0, h1, (pt.x - q.rect.x) / w);\n"
    "    let m = (h1 - h0) / w;\n"
    "    if (clip <= 0.0005 || h < 0.05) { discard; }\n"
    "    var a = mix(0.05, 0.24, clamp(h / max(q.rect.w, 1.0), 0.0, 1.0)) * rv_cover(y - h, aa) * step(0.0, y);\n"
    "    let gap = max(q.rect.w / 8.0, 2.0);\n"
    "    let k = clamp(round(y / gap), 1.0, 7.0);\n"
    "    let deep = (h - y) / sqrt(1.0 + m * m);\n"
    "    let line = rv_cover(abs(y - k * gap) - 0.46, aa) * smoothstep(0.8, 2.0, deep) * (0.32 + 0.056 * (8.0 - k));\n"
    "    a = line + a * (1.0 - line);\n"
    "    let crest = rv_cover(abs(deep) - 0.46, aa) * 0.96;\n"
    "    a = crest + a * (1.0 - crest);\n"
    "    let ink = f16x4(q.fill);\n"
    "    let under = f16x4(q.second_ink);\n"
    "    if (under.a <= 0.0005) {\n"
    "        return ink * (a * clip);\n"
    "    }\n"
    "    let fade = clamp(ink.a, 0.0, 1.0);\n"
    "    if (a <= 0.0005 || fade <= 0.0005) { discard; }\n"
    "    let fg = rv_lin_to_srgb(ink.rgb / max(ink.a, 0.0005));\n"
    "    let bg = rv_lin_to_srgb(under.rgb / under.a);\n"
    "    return vec4<f32>(rv_srgb_to_lin(mix(bg, fg, a)) * (fade * clip), fade * clip);\n"
    "}\n";

static RavineLinuxMaterialRegisterFn g_mat_register_fn = NULL;
static void                         *g_mat_register_ctx = NULL;

void ravine_linux_set_material_register_hook(RavineLinuxMaterialRegisterFn fn, void *ctx) {
    g_mat_register_fn = fn;
    g_mat_register_ctx = ctx;
}

const char *ravine_linux_materials_wgsl(size_t *out_len) {
    if (out_len) *out_len = sizeof(RV_MATERIALS_WGSL) - 1u;
    return RV_MATERIALS_WGSL;
}

uint32_t ravine_linux_register_materials(uint64_t host) {
    if (host == 0 || !g_mat_register_fn) return 0;
    static const char *const NAMES[3] = { "rv_raised", "rv_recess", "rv_ridge" };
    size_t src_len = sizeof(RV_MATERIALS_WGSL) - 1u;
    for (uint32_t i = 0; i < 3; i++) {
        if (!g_mat_register_fn(host, i + 1u, RV_MATERIALS_WGSL, (uint64_t)src_len,
                               NAMES[i], (uint64_t)strlen(NAMES[i]), g_mat_register_ctx)) {
            return 0;
        }
    }
    return 1;
}

/* --------------------------------------------------------------------------
 * Clock, keyboard layout, XDG folders, quit policy
 * -------------------------------------------------------------------------- */

static int64_t local_utc_offset_s(time_t sec) {
    struct tm local_tm, utc_tm;
    if (localtime_r(&sec, &local_tm) == NULL || gmtime_r(&sec, &utc_tm) == NULL) return 0;
    int day_diff = local_tm.tm_yday - utc_tm.tm_yday;
    if (local_tm.tm_year != utc_tm.tm_year) {
        day_diff = (local_tm.tm_year > utc_tm.tm_year) ? 1 : -1;
    }
    return (int64_t)day_diff * 86400LL
         + (int64_t)(local_tm.tm_hour - utc_tm.tm_hour) * 3600LL
         + (int64_t)(local_tm.tm_min - utc_tm.tm_min) * 60LL
         + (int64_t)(local_tm.tm_sec - utc_tm.tm_sec);
}

int64_t ravine_linux_utc_offset_at(int64_t epoch_s) {
    return local_utc_offset_s((time_t)epoch_s);
}

int64_t ravine_linux_clock(int64_t *utc_offset_s) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
        if (utc_offset_s) *utc_offset_s = 0;
        return 0;
    }
    if (utc_offset_s) *utc_offset_s = local_utc_offset_s(ts.tv_sec);
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

static RavineLinuxKeyCharFn g_key_char_fn = NULL;
static void                *g_key_char_ctx = NULL;

void ravine_linux_set_key_char_hook(RavineLinuxKeyCharFn fn, void *ctx) {
    g_key_char_fn = fn;
    g_key_char_ctx = ctx;
}

#if defined(__linux__)
typedef struct xkb_context xkb_context;
typedef struct xkb_keymap xkb_keymap;
typedef struct xkb_state xkb_state;
typedef uint32_t (*FnXkbStateKeyGetUtf32)(xkb_state *state, uint32_t key);
typedef xkb_context *(*FnXkbContextNew)(int flags);
typedef void (*FnXkbContextUnref)(xkb_context *ctx);
typedef xkb_keymap *(*FnXkbKeymapNewFromNames)(xkb_context *ctx, const void *names, int flags);
typedef void (*FnXkbKeymapUnref)(xkb_keymap *keymap);
typedef xkb_state *(*FnXkbStateNew)(xkb_keymap *keymap);

static xkb_state            *g_xkb_state = NULL;
static FnXkbStateKeyGetUtf32 g_xkb_key_utf32 = NULL;
static bool                  g_xkb_probed = false;

static void ensure_xkb_state(void) {
    if (g_xkb_probed) return;
    g_xkb_probed = true;
    void *lib = dlopen("libxkbcommon.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return;
    FnXkbContextNew ctx_new = NULL;
    FnXkbContextUnref ctx_unref = NULL;
    FnXkbKeymapNewFromNames km_new = NULL;
    FnXkbKeymapUnref km_unref = NULL;
    FnXkbStateNew st_new = NULL;
    FnXkbStateKeyGetUtf32 utf32 = NULL;
    if (!load_sdbus_sym(lib, "xkb_context_new", &ctx_new) ||
        !load_sdbus_sym(lib, "xkb_context_unref", &ctx_unref) ||
        !load_sdbus_sym(lib, "xkb_keymap_new_from_names", &km_new) ||
        !load_sdbus_sym(lib, "xkb_keymap_unref", &km_unref) ||
        !load_sdbus_sym(lib, "xkb_state_new", &st_new) ||
        !load_sdbus_sym(lib, "xkb_state_key_get_utf32", &utf32)) {
        dlclose(lib);
        return;
    }
    xkb_context *ctx = ctx_new(0);
    if (!ctx) {
        dlclose(lib);
        return;
    }
    xkb_keymap *km = km_new(ctx, NULL, 0);
    if (km) {
        g_xkb_state = st_new(km);
        km_unref(km);
    }
    ctx_unref(ctx);
    if (g_xkb_state) {
        g_xkb_key_utf32 = utf32;
    } else {
        dlclose(lib);
    }
}
#endif

uint32_t ravine_linux_key_char(uint32_t code) {
    if (g_key_char_fn) {
        return g_key_char_fn(code, g_key_char_ctx);
    }
    /* Map Ravine lens codes (macOS 18..21 or Linux evdev 2..5) to XKB keycodes 10..13 (evdev + 8). */
    uint32_t xkb_code = 0;
    uint32_t fallback = 0;
    switch (code) {
        case 18: case 2: xkb_code = 10u; fallback = (uint32_t)'1'; break;
        case 19: case 3: xkb_code = 11u; fallback = (uint32_t)'2'; break;
        case 20: case 4: xkb_code = 12u; fallback = (uint32_t)'3'; break;
        case 21: case 5: xkb_code = 13u; fallback = (uint32_t)'4'; break;
        default:         return 0u;
    }
#if defined(__linux__)
    ensure_xkb_state();
    if (g_xkb_state && g_xkb_key_utf32) {
        uint32_t ch = g_xkb_key_utf32(g_xkb_state, xkb_code);
        if (ch != 0u) return ch;
    }
#else
    (void)xkb_code;
#endif
    return fallback;
}

size_t rv_linux_resolve_data_dir(char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    const char *env = getenv("RAVINE_DATA");
    int n = 0;
    if (env && env[0] != '\0') {
        n = snprintf(out, cap, "%s", env);
    } else {
        const char *xdg = getenv("XDG_DATA_HOME");
        if (xdg && xdg[0] != '\0') {
            n = snprintf(out, cap, "%s/ravine", xdg);
        } else {
            const char *home = getenv("HOME");
            if (!home || home[0] == '\0') return 0;
            n = snprintf(out, cap, "%s/.local/share/ravine", home);
        }
    }
    return (n > 0 && (size_t)n < cap) ? (size_t)n : 0;
}

size_t rv_linux_resolve_programs_dir(char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    char exe[PATH_MAX];
    exe[0] = '\0';
#if defined(__linux__)
    ssize_t len = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (len <= 0) return 0;
    exe[len] = '\0';
#elif defined(__APPLE__)
    uint32_t sz = (uint32_t)sizeof exe;
    if (_NSGetExecutablePath(exe, &sz) != 0) return 0;
    char resolved[PATH_MAX];
    if (realpath(exe, resolved) != NULL) {
        snprintf(exe, sizeof exe, "%s", resolved);
    }
#else
    return 0;
#endif
    char *slash = strrchr(exe, '/');
    if (!slash) return 0;
    if (slash == exe) {
        slash[1] = '\0';
    } else {
        *slash = '\0';
    }
    size_t dlen = strlen(exe);
    if (dlen == 0 || dlen >= cap) return 0;
    memcpy(out, exe, dlen + 1);
    return dlen;
}

uint64_t ravine_linux_folder(uint32_t which, uint8_t *out, size_t cap) {
    char path[PATH_MAX];
    size_t len = 0;
    if (which == RAVINE_LINUX_FOLDER_DATA) {
        len = rv_linux_resolve_data_dir(path, sizeof path);
    } else if (which == RAVINE_LINUX_FOLDER_PROGRAMS) {
        len = rv_linux_resolve_programs_dir(path, sizeof path);
    } else if (which == RAVINE_LINUX_FOLDER_RESOURCES) {
        const char *env = getenv("RAVINE_RESOURCES");
        if (env && env[0] != '\0') {
            int n = snprintf(path, sizeof path, "%s", env);
            len = (n > 0 && (size_t)n < sizeof path) ? (size_t)n : 0;
        } else {
            char prog[PATH_MAX];
            if (rv_linux_resolve_programs_dir(prog, sizeof prog) > 0) {
                int n = snprintf(path, sizeof path, "%s/resources", prog);
                len = (n > 0 && (size_t)n < sizeof path) ? (size_t)n : 0;
            }
        }
    } else {
        return 0;
    }
    if (!out || len == 0 || len > cap) return 0;
    memcpy(out, path, len);
    return (uint64_t)len;
}

uint32_t ravine_linux_quit_choice(void) {
    load_prefs_once();
    return g_quit_choice;
}

void ravine_linux_keep_quit_choice(uint32_t choice) {
    if (choice > 2u) return;
    load_prefs_once();
    g_quit_choice = choice;
    save_prefs();
}

float ravine_linux_history_height(float fallback) {
    load_prefs_once();
    if (g_history_auto) return fallback;
    double h = g_history_height;
    /* Nine digits can stand a hair above the float they were written from, as FLT_MAX's do: what
     * rounds to the largest float is the largest float. */
    if (h > (double)FLT_MAX && h < (double)FLT_MAX * (1.0 + 0x1p-25)) h = (double)FLT_MAX;
    if (!isfinite(h) || h <= 0.0 || h > (double)FLT_MAX) return fallback;
    float f = (float)h;
    return isfinite(f) && f > 0.0f ? f : fallback;
}

void ravine_linux_set_history_height(float h) {
    if (!isfinite(h) || h <= 0.0f) return;
    load_prefs_once();
    g_history_height = (double)h;
    g_history_auto = false;
    save_prefs();
}

/* --------------------------------------------------------------------------
 * Detached ravine-engine launcher (setsid + ravine_launcher_resolve protocol)
 * -------------------------------------------------------------------------- */

static bool env_is_yes(const char *raw) {
    const char *s = NULL;
    size_t len = 0;
    trim_ws(raw, &s, &len);
    return str_ieq_trimmed(s, len, "1") ||
           str_ieq_trimmed(s, len, "true") ||
           str_ieq_trimmed(s, len, "yes") ||
           str_ieq_trimmed(s, len, "on");
}

static size_t resolve_engine_log_path(char *out, size_t cap) {
    const char *xdg = getenv("XDG_STATE_HOME");
    int n = 0;
    if (xdg && xdg[0] != '\0') {
        n = snprintf(out, cap, "%s/ravine/engine.log", xdg);
    } else {
        const char *home = getenv("HOME");
        if (!home || home[0] == '\0') return 0;
        n = snprintf(out, cap, "%s/.local/state/ravine/engine.log", home);
    }
    return (n > 0 && (size_t)n < cap) ? (size_t)n : 0;
}

/* Environment keys passed to ravine_launcher_resolve (includes discovery overrides). */
static const char *const LAUNCHER_ENV_KEYS[] = {
    "HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "TZ",
    "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR",
    "RAVINE_ENGINE_BIN", "RAVINE_NO_AUTOSTART_ENGINE",
    "RAVINE_LIBKRUN", "RAVINE_GVPROXY", "RAVINE_KERNEL", "RAVINE_BASE_DISK",
    "RAVINE_HELPER_BIN", "RAVINE_BASE_IMAGE_URL", "RAVINE_BASE_IMAGE_MIRROR_URL",
    "RAVINE_BASE_IMAGE_SHA256", "RAVINE_BASE_IMAGE_SIZE"
};

#ifndef RAVINE_LINUX_WITH_CLIENT
/* Exact curated environment inherited by the spawned engine (engine/src/appcore/launch.zig `inherited`). */
static const char *const SPAWN_INHERITED_KEYS[] = {
    "HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "TZ",
    "XDG_CONFIG_HOME", "RAVINE_LIBKRUN", "RAVINE_GVPROXY", "RAVINE_KERNEL",
    "RAVINE_BASE_DISK", "RAVINE_HELPER_BIN", "RAVINE_ENGINE_LAUNCHD",
    "RAVINE_BASE_IMAGE_URL", "RAVINE_BASE_IMAGE_MIRROR_URL",
    "RAVINE_BASE_IMAGE_SHA256", "RAVINE_BASE_IMAGE_SIZE"
};
#endif

size_t ravine_linux_launcher_resolve_request(
    const char *data_dir, const char *executable_dir, const char *log_path,
    bool keychain_in_memory, char *out, size_t cap) {
    if (!data_dir || !out || cap == 0) return 0;
    size_t pos = 0;
    out[0] = '\0';
    bool ok = rv_linux_json_append_raw(out, cap, &pos, "{\"data_dir\":")
           && rv_linux_json_append_str(out, cap, &pos, data_dir, strlen(data_dir))
           && rv_linux_json_append_raw(out, cap, &pos, ",\"executable_dir\":");
    if (ok) {
        ok = (executable_dir && executable_dir[0] != '\0')
           ? rv_linux_json_append_str(out, cap, &pos, executable_dir, strlen(executable_dir))
           : rv_linux_json_append_raw(out, cap, &pos, "null");
    }
    ok = ok && rv_linux_json_append_raw(out, cap, &pos, ",\"environment\":{");
    bool first = true;
    for (size_t i = 0; ok && i < sizeof LAUNCHER_ENV_KEYS / sizeof *LAUNCHER_ENV_KEYS; i++) {
        const char *k = LAUNCHER_ENV_KEYS[i];
        const char *v = getenv(k);
        if (!v || v[0] == '\0') continue;
        if (!first) ok = rv_linux_json_append_raw(out, cap, &pos, ",");
        first = false;
        ok = ok && rv_linux_json_append_str(out, cap, &pos, k, strlen(k))
                && rv_linux_json_append_raw(out, cap, &pos, ":")
                && rv_linux_json_append_str(out, cap, &pos, v, strlen(v));
    }
    ok = ok && rv_linux_json_append_raw(out, cap, &pos, "},\"keychain_in_memory\":")
            && rv_linux_json_append_raw(out, cap, &pos, keychain_in_memory ? "true" : "false")
            && rv_linux_json_append_raw(out, cap, &pos, ",\"log_path\":");
    if (ok) {
        ok = (log_path && log_path[0] != '\0')
           ? rv_linux_json_append_str(out, cap, &pos, log_path, strlen(log_path))
           : rv_linux_json_append_raw(out, cap, &pos, "null");
    }
    ok = ok && rv_linux_json_append_raw(out, cap, &pos, "}");
    return ok ? pos : 0;
}

/* An engine this process started. Its reaper thread owns it and frees it; g_launched_engine points at
 * it only while it has not answered, and is read and cleared under g_engine_lock alone. The reaper is
 * started before the engine is: `pid` is 0 until the engine runs, and -1 when it could not be started. */
typedef struct {
    pid_t pid;
    bool  reaped;
} EngineChild;

static pthread_mutex_t g_engine_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_engine_told = PTHREAD_COND_INITIALIZER;
static EngineChild    *g_launched_engine = NULL;

/* With g_engine_lock held: true once `box` is waited for, false while its process still runs. The PID
 * is waited for once, here, so that nothing signals or waits for a process that took it over. */
static bool reap_engine_child_locked(EngineChild *box) {
    if (!box || box->reaped || box->pid <= 0) return true;
    pid_t rc;
    do {
        rc = waitpid(box->pid, NULL, WNOHANG);
    } while (rc < 0 && errno == EINTR);
    if (rc == 0) return false;
    if (rc > 0 || errno == ECHILD) {
        box->reaped = true;
        if (g_launched_engine == box) g_launched_engine = NULL;
        return true;
    }
    return false;
}

static void *engine_reaper(void *arg) {
    sigset_t all;
    sigfillset(&all);
    (void)pthread_sigmask(SIG_BLOCK, &all, NULL);

    EngineChild *box = (EngineChild *)arg;
    /* Told which engine it waits for, or that none was started. */
    (void)pthread_mutex_lock(&g_engine_lock);
    while (box->pid == 0) (void)pthread_cond_wait(&g_engine_told, &g_engine_lock);
    pid_t pid = box->pid;
    (void)pthread_mutex_unlock(&g_engine_lock);
    if (pid < 0) {
        free(box);
        return NULL;
    }
    /* Waits for its end and leaves it unwaited for: the PID stays its own until the lock is held. */
    for (;;) {
        siginfo_t info;
        memset(&info, 0, sizeof info);
        if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) == 0 || errno != EINTR) break;
    }
    /* It has ended by now. Where waitid could not say so, its end is looked for until it comes. */
    for (;;) {
        (void)pthread_mutex_lock(&g_engine_lock);
        bool gone = reap_engine_child_locked(box);
        (void)pthread_mutex_unlock(&g_engine_lock);
        if (gone) break;
        rv_linux_sleep_ms(50);
    }
    free(box);
    return NULL;
}

/* Starts the thread that will wait for an engine, before there is one. An engine is started only once
 * this has answered, so that none runs that nothing waits for: one would stay a zombie when it ends,
 * and no stop could reach it. NULL when the thread could not be started. */
static EngineChild *start_engine_reaper(void) {
    EngineChild *box = calloc(1, sizeof *box);
    if (!box) return NULL;
    if (rv_linux_start_detached(engine_reaper, box) != 0) {
        free(box);
        return NULL;
    }
    return box;
}

/* Tells the reaper which engine was started, and remembers that engine as the unconnected one. A `pid`
 * that is not above 0 says that none was started, and the reaper ends. The reaper frees `box` either
 * way: the caller does not use it after this. */
static void tell_engine_reaper(EngineChild *box, pid_t pid) {
    (void)pthread_mutex_lock(&g_engine_lock);
    box->pid = pid > 0 ? pid : -1;
    if (pid > 0) g_launched_engine = box;
    (void)pthread_cond_broadcast(&g_engine_told);
    (void)pthread_mutex_unlock(&g_engine_lock);
}

void ravine_linux_engine_answered(void) {
    (void)pthread_mutex_lock(&g_engine_lock);
    g_launched_engine = NULL;
    (void)pthread_mutex_unlock(&g_engine_lock);
}

uint32_t ravine_linux_stop_unconnected_engine(void) {
    bool sent = false;
    (void)pthread_mutex_lock(&g_engine_lock);
    EngineChild *box = g_launched_engine;
    g_launched_engine = NULL;
    if (box && !reap_engine_child_locked(box)) {
        /* The lock is still held, so the reaper cannot wait for it and free its PID meanwhile. */
        sent = (kill(box->pid, SIGTERM) == 0);
    }
    (void)pthread_mutex_unlock(&g_engine_lock);
    return sent ? 1u : 0u;
}

#ifdef RAVINE_LINUX_WITH_CLIENT
static void json_skip_ws(const char *s, size_t len, size_t *pos) {
    while (*pos < len && (s[*pos] == ' ' || s[*pos] == '\t' || s[*pos] == '\r' || s[*pos] == '\n')) {
        (*pos)++;
    }
}

static bool json_skip_string(const char *s, size_t len, size_t *pos) {
    if (*pos >= len || s[*pos] != '"') return false;
    (*pos)++;
    while (*pos < len) {
        char c = s[(*pos)++];
        if (c == '\\') {
            if (*pos >= len) return false;
            (*pos)++;
        } else if (c == '"') {
            return true;
        }
    }
    return false;
}

static bool json_skip_value(const char *s, size_t len, size_t *pos) {
    json_skip_ws(s, len, pos);
    if (*pos >= len) return false;
    char c = s[*pos];
    if (c == '"') return json_skip_string(s, len, pos);
    if (c == '{' || c == '[') {
        int depth = 0;
        while (*pos < len) {
            char ch = s[*pos];
            if (ch == '"') {
                if (!json_skip_string(s, len, pos)) return false;
                continue;
            }
            if (ch == '{' || ch == '[') depth++;
            else if (ch == '}' || ch == ']') {
                depth--;
                (*pos)++;
                if (depth == 0) return true;
                continue;
            }
            (*pos)++;
        }
        return false;
    }
    size_t start = *pos;
    while (*pos < len && s[*pos] != ',' && s[*pos] != '}' && s[*pos] != ']' &&
           s[*pos] != ' ' && s[*pos] != '\t' && s[*pos] != '\r' && s[*pos] != '\n') {
        (*pos)++;
    }
    return *pos > start;
}

/* Extracts a top-level member value slice from a JSON object respecting quotes and nesting. */
static bool json_extract_member(
    const char *json, size_t len, const char *key, const char **out_val, size_t *out_len) {
    size_t pos = 0;
    size_t klen = strlen(key);
    json_skip_ws(json, len, &pos);
    if (pos >= len || json[pos] != '{') return false;
    pos++;
    for (;;) {
        json_skip_ws(json, len, &pos);
        if (pos >= len || json[pos] == '}') return false;
        size_t kstart = pos;
        if (!json_skip_string(json, len, &pos)) return false;
        size_t kend = pos;
        bool match = (kend >= kstart + 2u && (kend - kstart - 2u) == klen &&
                      memcmp(json + kstart + 1u, key, klen) == 0);
        json_skip_ws(json, len, &pos);
        if (pos >= len || json[pos] != ':') return false;
        pos++;
        json_skip_ws(json, len, &pos);
        size_t vstart = pos;
        if (!json_skip_value(json, len, &pos)) return false;
        if (match) {
            *out_val = json + vstart;
            *out_len = pos - vstart;
            return true;
        }
        json_skip_ws(json, len, &pos);
        if (pos < len && json[pos] == ',') {
            pos++;
            continue;
        }
        break;
    }
    return false;
}

static bool hex4_parse(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        char c = p[i];
        uint32_t d = 0;
        if (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = 10u + (uint32_t)(c - 'a');
        else if (c >= 'A' && c <= 'F') d = 10u + (uint32_t)(c - 'A');
        else return false;
        v = (v << 4) | d;
    }
    *out = v;
    return true;
}

static bool json_unescape_string(const char *raw, size_t len, char *out, size_t cap, size_t *out_len) {
    if (!raw || len < 2u || raw[0] != '"' || raw[len - 1u] != '"' || !out || cap == 0) return false;
    size_t pos = 0;
    for (size_t i = 1; i + 1 < len; i++) {
        char c = raw[i];
        if (c == '\\') {
            if (i + 2 >= len) return false;
            char e = raw[++i];
            if (e == '"' || e == '\\' || e == '/') {
                c = e;
            } else if (e == 'b') {
                c = '\b';
            } else if (e == 'f') {
                c = '\f';
            } else if (e == 'n') {
                c = '\n';
            } else if (e == 'r') {
                c = '\r';
            } else if (e == 't') {
                c = '\t';
            } else if (e == 'u') {
                if (i + 5 >= len) return false;
                uint32_t cp = 0;
                if (!hex4_parse(raw + i + 1, &cp)) return false;
                i += 4;
                if (cp >= 0xD800u && cp <= 0xDBFFu) {
                    if (i + 7 >= len || raw[i + 1] != '\\' || raw[i + 2] != 'u') return false;
                    uint32_t low = 0;
                    if (!hex4_parse(raw + i + 3, &low) || low < 0xDC00u || low > 0xDFFFu) return false;
                    i += 6;
                    cp = 0x10000u + (((cp - 0xD800u) << 10) | (low - 0xDC00u));
                } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
                    return false;
                }
                if (cp == 0u) return false;
                if (cp < 0x80u) {
                    if (pos + 1u >= cap) return false;
                    out[pos++] = (char)cp;
                } else if (cp < 0x800u) {
                    if (pos + 2u >= cap) return false;
                    out[pos++] = (char)(0xC0u | (cp >> 6));
                    out[pos++] = (char)(0x80u | (cp & 0x3Fu));
                } else if (cp < 0x10000u) {
                    if (pos + 3u >= cap) return false;
                    out[pos++] = (char)(0xE0u | (cp >> 12));
                    out[pos++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
                    out[pos++] = (char)(0x80u | (cp & 0x3Fu));
                } else {
                    if (pos + 4u >= cap) return false;
                    out[pos++] = (char)(0xF0u | (cp >> 18));
                    out[pos++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
                    out[pos++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
                    out[pos++] = (char)(0x80u | (cp & 0x3Fu));
                }
                continue;
            } else {
                return false;
            }
        }
        if (pos + 1u >= cap) return false;
        out[pos++] = c;
    }
    out[pos] = '\0';
    if (out_len) *out_len = pos;
    return true;
}
#else
static bool engine_lock_is_free(const char *data_dir) {
    char trimmed[PATH_MAX];
    size_t len = strlen(data_dir);
    while (len > 0 && data_dir[len - 1] == '/') len--;
    if (len == 0 || len >= sizeof trimmed) return false;
    memcpy(trimmed, data_dir, len);
    trimmed[len] = '\0';

    int fd = open(trimmed, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno == ENOENT;
    bool free_now = (flock(fd, LOCK_EX | LOCK_NB) == 0);
    close(fd);
    return free_now;
}

/* Normalizes an absolute POSIX path lexically (collapsing //, ., ..) and resolves the deepest
 * existing prefix via realpath() so symlink and .. tricks cannot escape containment checks. */
static bool resolve_canonical_path(const char *input, char out[PATH_MAX]) {
    if (!input || input[0] != '/') return false;
    char norm[PATH_MAX];
    size_t nlen = 0;
    const char *p = input;
    norm[nlen++] = '/';
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *seg = p;
        while (*p && *p != '/') p++;
        size_t slen = (size_t)(p - seg);
        if (slen == 1 && seg[0] == '.') continue;
        if (slen == 2 && seg[0] == '.' && seg[1] == '.') {
            if (nlen > 1) {
                nlen--;
                while (nlen > 1 && norm[nlen - 1] != '/') nlen--;
                if (nlen > 1) nlen--;
            }
            continue;
        }
        if (nlen > 1) {
            if (nlen + 1 >= sizeof norm) return false;
            norm[nlen++] = '/';
        }
        if (nlen + slen >= sizeof norm) return false;
        memcpy(norm + nlen, seg, slen);
        nlen += slen;
    }
    if (nlen > 1 && norm[nlen - 1] == '/') nlen--;
    norm[nlen] = '\0';

    char probe[PATH_MAX];
    memcpy(probe, norm, nlen + 1);
    size_t cut = nlen;
    for (;;) {
        char real[PATH_MAX];
        if (realpath(probe, real) != NULL) {
            if (cut == nlen) {
                int w = snprintf(out, PATH_MAX, "%s", real);
                return w > 0 && (size_t)w < PATH_MAX;
            }
            const char *tail = norm + cut;
            if (strcmp(real, "/") == 0) {
                int w = snprintf(out, PATH_MAX, "%s", tail);
                return w > 0 && (size_t)w < PATH_MAX;
            }
            int w = snprintf(out, PATH_MAX, "%s%s", real, tail);
            return w > 0 && (size_t)w < PATH_MAX;
        }
        if (cut <= 1) break;
        while (cut > 1 && probe[cut - 1] != '/') cut--;
        if (cut > 1) cut--;
        probe[cut] = '\0';
        if (cut == 0) {
            probe[0] = '/';
            probe[1] = '\0';
            cut = 1;
        }
    }
    memcpy(out, norm, nlen + 1);
    return true;
}

static bool path_is_within_dir(const char *path, const char *dir) {
    char cpath[PATH_MAX], cdir[PATH_MAX];
    if (!resolve_canonical_path(path, cpath) || !resolve_canonical_path(dir, cdir)) {
        return true; /* fail closed: do not open log if canonicalization fails */
    }
    size_t plen = strlen(cpath);
    size_t dlen = strlen(cdir);
    if (dlen == 1 && cdir[0] == '/') return true;
    return plen >= dlen && memcmp(cpath, cdir, dlen) == 0 &&
           (plen == dlen || cpath[dlen] == '/');
}

static bool valid_opt_path(const char *p) {
    return p && p[0] != '\0' && strncmp(p, "--", 2) != 0;
}

static int open_private_log(const char *log_path) {
    if (!log_path || log_path[0] != '/') return -1;
    mkdir_parent_private(log_path);
    int fd = open(log_path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 0077) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}
#endif

uint32_t ravine_linux_start_engine(const uint8_t *data_dir, size_t data_dir_len) {
    if (!data_dir || data_dir_len == 0 || data_dir_len >= PATH_MAX ||
        memchr(data_dir, '\0', data_dir_len) != NULL) {
        return 0;
    }
    if (env_is_yes(getenv("RAVINE_NO_AUTOSTART_ENGINE"))) return 0;

    (void)pthread_mutex_lock(&g_engine_lock);
    bool already_running = g_launched_engine != NULL && !reap_engine_child_locked(g_launched_engine);
    (void)pthread_mutex_unlock(&g_engine_lock);
    if (already_running) return 0;

    char data[PATH_MAX];
    memcpy(data, data_dir, data_dir_len);
    data[data_dir_len] = '\0';
    if (strncmp(data, "--", 2) == 0) return 0;

    char prog_dir[PATH_MAX];
    prog_dir[0] = '\0';
    (void)rv_linux_resolve_programs_dir(prog_dir, sizeof prog_dir);
    char log_path[PATH_MAX];
    log_path[0] = '\0';
    (void)resolve_engine_log_path(log_path, sizeof log_path);

#ifdef RAVINE_LINUX_WITH_CLIENT
    bool is_free = false;
    RavineStatus lock_st = ravine_launcher_lock_free(
        (RavineStr){ .ptr = data, .len = data_dir_len }, &is_free);
    ravine_buf_free(&lock_st.message);
    if (lock_st.code != RAVINE_OK || !is_free) return 0;

    char req[8192];
    size_t req_len = ravine_linux_launcher_resolve_request(
        data, prog_dir[0] ? prog_dir : NULL, log_path[0] ? log_path : NULL, false, req, sizeof req);
    if (req_len == 0) return 0;

    RavineBuf plan_buf = { 0 };
    RavineStatus res_st = ravine_launcher_resolve((RavineStr){ .ptr = req, .len = req_len }, &plan_buf);
    ravine_buf_free(&res_st.message);
    if (res_st.code != RAVINE_OK || !plan_buf.ptr || plan_buf.len == 0) {
        ravine_buf_free(&plan_buf);
        return 0;
    }

    const char *plan_obj = NULL;
    size_t plan_len = 0;
    if (!json_extract_member((const char *)plan_buf.ptr, plan_buf.len, "plan", &plan_obj, &plan_len) ||
        plan_len < 2u || plan_obj[0] != '{') {
        ravine_buf_free(&plan_buf);
        return 0;
    }

    /* Extract plan.log_path (null/omitted -> pass empty RavineStr, matching shell_shim.m:925-933). */
    char resolved_log[PATH_MAX];
    size_t resolved_log_len = 0;
    const char *lp_val = NULL;
    size_t lp_len = 0;
    if (json_extract_member(plan_obj, plan_len, "log_path", &lp_val, &lp_len) &&
        lp_len >= 2u && lp_val[0] == '"') {
        (void)json_unescape_string(lp_val, lp_len, resolved_log, sizeof resolved_log, &resolved_log_len);
    }

    char env_json[4096];
    size_t epos = 0;
    env_json[0] = '\0';
    bool eok = rv_linux_json_append_raw(env_json, sizeof env_json, &epos, "{");
    bool efirst = true;
    for (size_t i = 0; eok && i < sizeof LAUNCHER_ENV_KEYS / sizeof *LAUNCHER_ENV_KEYS; i++) {
        const char *k = LAUNCHER_ENV_KEYS[i];
        const char *v = getenv(k);
        if (!v || v[0] == '\0') continue;
        if (!efirst) eok = rv_linux_json_append_raw(env_json, sizeof env_json, &epos, ",");
        efirst = false;
        eok = eok && rv_linux_json_append_str(env_json, sizeof env_json, &epos, k, strlen(k))
                  && rv_linux_json_append_raw(env_json, sizeof env_json, &epos, ":")
                  && rv_linux_json_append_str(env_json, sizeof env_json, &epos, v, strlen(v));
    }
    eok = eok && rv_linux_json_append_raw(env_json, sizeof env_json, &epos, "}");

    int32_t pid = 0;
    RavineStatus sp_st = { .code = RAVINE_INVALID_ARGUMENT, .message = { NULL, 0 } };
    EngineChild *reaper = eok ? start_engine_reaper() : NULL;
    if (reaper) {
        sp_st = ravine_launcher_spawn(
            (RavineStr){ .ptr = plan_obj, .len = plan_len },
            resolved_log_len > 0
                ? (RavineStr){ .ptr = resolved_log, .len = resolved_log_len }
                : (RavineStr){ NULL, 0 },
            (RavineStr){ .ptr = env_json, .len = epos },
            &pid);
    }
    ravine_buf_free(&plan_buf);
    ravine_buf_free(&sp_st.message);
    bool started = (sp_st.code == RAVINE_OK && pid > 0);
    if (reaper) tell_engine_reaper(reaper, started ? (pid_t)pid : -1);
    return started ? 1u : 0u;
#else
    if (!engine_lock_is_free(data)) return 0;

    char exe[PATH_MAX];
    exe[0] = '\0';
    const char *env_bin = getenv("RAVINE_ENGINE_BIN");
    if (valid_opt_path(env_bin) && access(env_bin, X_OK) == 0) {
        snprintf(exe, sizeof exe, "%s", env_bin);
    } else if (prog_dir[0] != '\0') {
        char cand[PATH_MAX];
        int n = snprintf(cand, sizeof cand, "%s/ravine-engine", prog_dir);
        if (n > 0 && (size_t)n < sizeof cand && access(cand, X_OK) == 0) {
            snprintf(exe, sizeof exe, "%s", cand);
        }
    }
    if (exe[0] == '\0') return 0;

    /* Resolve optional helper + runtime paths matching engine/src/appcore/launch.zig. */
    char engine_dir[PATH_MAX];
    snprintf(engine_dir, sizeof engine_dir, "%s", exe);
    char *eslash = strrchr(engine_dir, '/');
    if (eslash) {
        if (eslash == engine_dir) eslash[1] = '\0';
        else *eslash = '\0';
    } else {
        snprintf(engine_dir, sizeof engine_dir, ".");
    }

    char helper_buf[PATH_MAX] = { 0 }, kernel_buf[PATH_MAX] = { 0 };
    char libkrun_buf[PATH_MAX] = { 0 }, gvproxy_buf[PATH_MAX] = { 0 }, disk_buf[PATH_MAX] = { 0 };

    const char *e_helper = getenv("RAVINE_HELPER_BIN");
    if (valid_opt_path(e_helper) && access(e_helper, X_OK) == 0) {
        snprintf(helper_buf, sizeof helper_buf, "%s", e_helper);
    } else {
        char c[PATH_MAX];
        if (snprintf(c, sizeof c, "%s/ravine-helper", engine_dir) < (int)sizeof c && access(c, X_OK) == 0) {
            snprintf(helper_buf, sizeof helper_buf, "%s", c);
        }
    }

    const char *e_kernel = getenv("RAVINE_KERNEL");
    if (valid_opt_path(e_kernel) && access(e_kernel, F_OK) == 0) {
        snprintf(kernel_buf, sizeof kernel_buf, "%s", e_kernel);
    } else {
        char c[PATH_MAX];
        if (snprintf(c, sizeof c, "%s/base/Image", data) < (int)sizeof c && access(c, F_OK) == 0) {
            snprintf(kernel_buf, sizeof kernel_buf, "%s", c);
        }
    }

    const char *e_libkrun = getenv("RAVINE_LIBKRUN");
    if (valid_opt_path(e_libkrun) && access(e_libkrun, F_OK) == 0) {
        snprintf(libkrun_buf, sizeof libkrun_buf, "%s", e_libkrun);
    } else {
        char c[PATH_MAX];
        if (snprintf(c, sizeof c, "%s/base/libkrun.so", data) < (int)sizeof c && access(c, F_OK) == 0) {
            snprintf(libkrun_buf, sizeof libkrun_buf, "%s", c);
        }
    }

    const char *e_gvproxy = getenv("RAVINE_GVPROXY");
    if (valid_opt_path(e_gvproxy) && access(e_gvproxy, X_OK) == 0) {
        snprintf(gvproxy_buf, sizeof gvproxy_buf, "%s", e_gvproxy);
    } else {
        char c[PATH_MAX];
        if (snprintf(c, sizeof c, "%s/gvproxy", engine_dir) < (int)sizeof c && access(c, X_OK) == 0) {
            snprintf(gvproxy_buf, sizeof gvproxy_buf, "%s", c);
        } else if (snprintf(c, sizeof c, "%s/base/gvproxy", data) < (int)sizeof c && access(c, X_OK) == 0) {
            snprintf(gvproxy_buf, sizeof gvproxy_buf, "%s", c);
        }
    }

    const char *e_disk = getenv("RAVINE_BASE_DISK");
    char made_disk[PATH_MAX];
    snprintf(made_disk, sizeof made_disk, "%s/base/disk.raw", data);
    if (valid_opt_path(e_disk) && access(e_disk, F_OK) == 0) {
        snprintf(disk_buf, sizeof disk_buf, "%s", e_disk);
    } else if (access(made_disk, F_OK) == 0) {
        snprintf(disk_buf, sizeof disk_buf, "%s", made_disk);
    } else if (kernel_buf[0] && libkrun_buf[0] && gvproxy_buf[0]) {
        const char *to_make = valid_opt_path(e_disk) ? e_disk : made_disk;
        snprintf(disk_buf, sizeof disk_buf, "%s", to_make);
    }

    char *argv[20];
    size_t argc = 0;
    argv[argc++] = exe;
    argv[argc++] = (char *)"--data";
    argv[argc++] = data;
    argv[argc++] = (char *)"--managed-by-app";
    if (helper_buf[0] && disk_buf[0]) {
        argv[argc++] = (char *)"--driver";
        argv[argc++] = (char *)"helper";
        argv[argc++] = (char *)"--helper";
        argv[argc++] = helper_buf;
        argv[argc++] = (char *)"--base-disk";
        argv[argc++] = disk_buf;
        if (kernel_buf[0]) { argv[argc++] = (char *)"--kernel"; argv[argc++] = kernel_buf; }
        if (libkrun_buf[0]) { argv[argc++] = (char *)"--libkrun"; argv[argc++] = libkrun_buf; }
        if (gvproxy_buf[0]) { argv[argc++] = (char *)"--gvproxy"; argv[argc++] = gvproxy_buf; }
    }
    argv[argc] = NULL;

    /* Curated envp restricted strictly to SPAWN_INHERITED_KEYS (never full environ). */
    enum { MAX_SPAWN_ENV = sizeof(SPAWN_INHERITED_KEYS) / sizeof(*SPAWN_INHERITED_KEYS) };
    char *envp[MAX_SPAWN_ENV + 1];
    size_t envc = 0;
    for (size_t i = 0; i < MAX_SPAWN_ENV; i++) {
        const char *k = SPAWN_INHERITED_KEYS[i];
        const char *v = getenv(k);
        if (!v || v[0] == '\0') continue;
        size_t need = strlen(k) + 1u + strlen(v) + 1u;
        char *pair = malloc(need);
        if (!pair) continue;
        snprintf(pair, need, "%s=%s", k, v);
        envp[envc++] = pair;
    }
    envp[envc] = NULL;

    int exec_pipe[2] = { -1, -1 };
    if (rv_linux_pipe_cloexec(exec_pipe) != 0) {
        for (size_t i = 0; i < envc; i++) free(envp[i]);
        return 0;
    }

    int log_fd = (log_path[0] != '\0' && !path_is_within_dir(log_path, data))
               ? open_private_log(log_path)
               : -1;

    EngineChild *reaper = start_engine_reaper();
    pid_t pid = reaper ? fork() : -1;
    if (pid < 0) {
        if (reaper) tell_engine_reaper(reaper, -1);
        close(exec_pipe[0]);
        close(exec_pipe[1]);
        if (log_fd >= 0) close(log_fd);
        for (size_t i = 0; i < envc; i++) free(envp[i]);
        return 0;
    }
    if (pid == 0) {
        /* Detached session so the engine continues running after the UI process exits. */
        (void)setsid();
        close(exec_pipe[0]);
        /* Relocate helper FDs above STDERR_FILENO so redirecting 0/1/2 never clobbers them. */
        if (exec_pipe[1] >= 0 && exec_pipe[1] <= STDERR_FILENO) {
            int moved = fcntl(exec_pipe[1], F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (moved >= 0) {
                close(exec_pipe[1]);
                exec_pipe[1] = moved;
            }
        }
        if (log_fd >= 0 && log_fd <= STDERR_FILENO) {
            int moved = fcntl(log_fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (moved >= 0) {
                close(log_fd);
                log_fd = moved;
            } else {
                close(log_fd);
                log_fd = -1;
            }
        }
        int null_fd = open("/dev/null", O_RDWR);
        if (null_fd >= 0) {
            if (null_fd <= STDERR_FILENO) {
                int moved = fcntl(null_fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
                if (moved >= 0) {
                    close(null_fd);
                    null_fd = moved;
                }
            }
            if (null_fd != STDIN_FILENO) (void)dup2(null_fd, STDIN_FILENO);
            if (null_fd != STDOUT_FILENO) (void)dup2(null_fd, STDOUT_FILENO);
            (void)fcntl(STDIN_FILENO, F_SETFD, 0);
            (void)fcntl(STDOUT_FILENO, F_SETFD, 0);
        } else {
            close(STDIN_FILENO);
            close(STDOUT_FILENO);
        }
        if (log_fd >= 0) {
            (void)dup2(log_fd, STDERR_FILENO);
            (void)fcntl(STDERR_FILENO, F_SETFD, 0);
            close(log_fd);
        } else if (null_fd >= 0) {
            if (null_fd != STDERR_FILENO) (void)dup2(null_fd, STDERR_FILENO);
            (void)fcntl(STDERR_FILENO, F_SETFD, 0);
        } else {
            close(STDERR_FILENO);
        }
        if (null_fd > STDERR_FILENO) close(null_fd);
        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        (void)sigprocmask(SIG_SETMASK, &empty_mask, NULL);
        signal(SIGUSR1, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        execve(exe, argv, envp);
        int err = errno;
        ssize_t wr = write(exec_pipe[1], &err, sizeof err);
        (void)wr;
        close(exec_pipe[1]);
        _exit(127);
    }

    close(exec_pipe[1]);
    if (log_fd >= 0) close(log_fd);
    for (size_t i = 0; i < envc; i++) free(envp[i]);

    int child_err = 0;
    size_t got_err = 0;
    while (got_err < sizeof child_err) {
        ssize_t rn = read(exec_pipe[0], ((uint8_t *)&child_err) + got_err, sizeof child_err - got_err);
        if (rn > 0) got_err += (size_t)rn;
        else if (rn < 0 && errno == EINTR) continue;
        else break;
    }
    close(exec_pipe[0]);
    if (got_err > 0) {
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        tell_engine_reaper(reaper, -1);
        return 0;
    }
    tell_engine_reaper(reaper, pid);
    return 1;
#endif
}

/* --------------------------------------------------------------------------
 * Stateless libravine_client wrappers (no engine, no ravine_client_init, any thread)
 * -------------------------------------------------------------------------- */

#ifdef RAVINE_LINUX_WITH_CLIENT
static uint64_t copy_buf(const RavineBuf *buf, uint8_t *out, size_t cap) {
    if (!out || !buf->ptr || buf->len == 0 || buf->len > cap) return 0;
    memcpy(out, buf->ptr, buf->len);
    return (uint64_t)buf->len;
}

/* What a check answered: 0, the length of the refusal it wrote or would write, or UINT64_MAX. */
static uint64_t refusal_of(RavineStatus st, uint8_t *out, size_t cap) {
    uint64_t result = UINT64_MAX;
    if (st.code == RAVINE_OK) {
        result = 0;
    } else if (st.code == (int32_t)RAVINE_INVALID_INPUT && st.message.ptr && st.message.len > 0) {
        if (out && st.message.len <= cap) memcpy(out, st.message.ptr, st.message.len);
        result = (uint64_t)st.message.len;
    }
    ravine_buf_free(&st.message);
    return result;
}
#endif

uint64_t ravine_linux_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap) {
    if (kind > (uint32_t)INT32_MAX || (!text && len > 0) || (!out && cap > 0)) return UINT64_MAX;
#ifdef RAVINE_LINUX_WITH_CLIENT
    return refusal_of(
        ravine_text_check((int32_t)kind, (RavineStr){ .ptr = (const char *)text, .len = len }), out, cap);
#else
    return UINT64_MAX;
#endif
}

uint64_t ravine_linux_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap) {
    if ((!target && len > 0) || !out || cap == 0) return 0;
#ifdef RAVINE_LINUX_WITH_CLIENT
    RavineBuf name = { 0 };
    RavineStatus st = ravine_hosts_infer_name((RavineStr){ .ptr = (const char *)target, .len = len }, &name);
    uint64_t written = st.code == RAVINE_OK ? copy_buf(&name, out, cap) : 0;
    ravine_buf_free(&name);
    ravine_buf_free(&st.message);
    return written;
#else
    return 0;
#endif
}

uint64_t ravine_linux_version_info(uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
#ifdef RAVINE_LINUX_WITH_CLIENT
    RavineBuf info = { 0 };
    RavineStatus st = ravine_version_info(&info);
    uint64_t written = st.code == RAVINE_OK ? copy_buf(&info, out, cap) : 0;
    ravine_buf_free(&info);
    ravine_buf_free(&st.message);
    return written;
#else
    return 0;
#endif
}

uint64_t ravine_linux_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap) {
    if ((!manifest_path && path_len > 0) || (!manifest_json && json_len > 0) || (!out && cap > 0)) {
        return UINT64_MAX;
    }
#ifdef RAVINE_LINUX_WITH_CLIENT
    return refusal_of(
        ravine_extension_files_check(
            (RavineStr){ .ptr = (const char *)manifest_path, .len = path_len },
            (RavineStr){ .ptr = (const char *)manifest_json, .len = json_len }),
        out, cap);
#else
    return UINT64_MAX;
#endif
}

uint64_t ravine_linux_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap) {
    if ((!manifest_path && path_len > 0) || (!manifest_json && json_len > 0) ||
        (!reason && reason_len > 0) || (!field && field_len > 0) || !out || cap == 0) {
        return 0;
    }
#ifdef RAVINE_LINUX_WITH_CLIENT
    RavineBuf about = { 0 };
    RavineStatus st = ravine_extension_refusal_about(
        (RavineStr){ .ptr = (const char *)manifest_path, .len = path_len },
        (RavineStr){ .ptr = (const char *)manifest_json, .len = json_len },
        (RavineStr){ .ptr = (const char *)reason, .len = reason_len },
        (RavineStr){ .ptr = (const char *)field, .len = field_len },
        &about);
    uint64_t written = st.code == RAVINE_OK ? copy_buf(&about, out, cap) : 0;
    ravine_buf_free(&about);
    ravine_buf_free(&st.message);
    return written;
#else
    return 0;
#endif
}

/* --------------------------------------------------------------------------
 * Platform-neutral ravine_host_* forwarders
 * -------------------------------------------------------------------------- */

uint32_t ravine_host_poll_event(uint64_t *arg) { return ravine_linux_poll_event(arg); }
int32_t  ravine_host_open_events(void) { return ravine_linux_open_events(); }
uint32_t ravine_host_register_fonts(const uint8_t *dir, size_t dir_len) { return ravine_linux_register_fonts(dir, dir_len); }
uint32_t ravine_host_register_materials(uint64_t host) { return ravine_linux_register_materials(host); }
uint32_t ravine_host_configure_main_window(uint64_t host) { return ravine_linux_configure_main_window(host); }
uint32_t ravine_host_install_menus(int32_t wake_fd) { return ravine_linux_install_menus(wake_fd); }
void     ravine_host_set_menus(const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state) {
    ravine_linux_set_menus(ids, count, names, names_len, state);
}
void     ravine_host_set_appearance(uint32_t look) { ravine_linux_set_appearance(look); }
uint32_t ravine_host_answer_quit(bool quit) { return ravine_linux_answer_quit(quit); }
void     ravine_host_set_status_item(uint32_t waiting_count, bool connected) { ravine_linux_set_status_item(waiting_count, connected); }
uint32_t ravine_host_configure_deck(uint64_t host) { return ravine_linux_configure_deck(host); }
int64_t  ravine_host_clock(int64_t *utc_offset_s) { return ravine_linux_clock(utc_offset_s); }
int64_t  ravine_host_utc_offset_at(int64_t epoch_s) { return ravine_linux_utc_offset_at(epoch_s); }
uint32_t ravine_host_key_char(uint32_t code) { return ravine_linux_key_char(code); }
uint64_t ravine_host_folder(uint32_t which, uint8_t *out, size_t cap) { return ravine_linux_folder(which, out, cap); }
uint32_t ravine_host_quit_choice(void) { return ravine_linux_quit_choice(); }
void     ravine_host_keep_quit_choice(uint32_t choice) { ravine_linux_keep_quit_choice(choice); }
float    ravine_host_history_height(float fallback) { return ravine_linux_history_height(fallback); }
void     ravine_host_set_history_height(float h) { ravine_linux_set_history_height(h); }
uint32_t ravine_host_start_engine(const uint8_t *data_dir, size_t data_dir_len) { return ravine_linux_start_engine(data_dir, data_dir_len); }
void     ravine_host_engine_answered(void) { ravine_linux_engine_answered(); }
uint32_t ravine_host_stop_unconnected_engine(void) { return ravine_linux_stop_unconnected_engine(); }
uint64_t ravine_host_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap) {
    return ravine_linux_text_check(kind, text, len, out, cap);
}
uint64_t ravine_host_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap) {
    return ravine_linux_hosts_infer_name(target, len, out, cap);
}
uint64_t ravine_host_version_info(uint8_t *out, size_t cap) { return ravine_linux_version_info(out, cap); }
uint64_t ravine_host_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap) {
    return ravine_linux_extension_files_check(manifest_path, path_len, manifest_json, json_len, out, cap);
}
uint64_t ravine_host_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap) {
    return ravine_linux_extension_refusal_about(
        manifest_path, path_len, manifest_json, json_len, reason, reason_len, field, field_len, out, cap);
}
uint32_t ravine_host_trace_mask(void) { return ravine_linux_trace_mask(); }
void     ravine_host_trace_event(uint32_t kind, const uint8_t *event, size_t event_len) {
    ravine_linux_trace_event(kind, event, event_len);
}
void     ravine_host_trace_state(const uint8_t *state, size_t state_len, uint32_t natives) {
    ravine_linux_trace_state(state, state_len, natives);
}
