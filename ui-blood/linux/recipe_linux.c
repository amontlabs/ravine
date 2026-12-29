/*
 * recipe_linux.c: POSIX bounded recipe runner for Linux (ui-blood/linux/).
 *
 * Runs `ravine computers setup --recipe ...` off the main thread in its own process group
 * (pipe2 + fork + setpgid(0, 0) + PR_SET_PDEATHSIG(SIGKILL) + execve + poll + kill(-pgid, ...)):
 *   - 200-minute default policy (RAVINE_RECIPE_TIMEOUT_MS override, 1..INT_MAX)
 *   - Exact singular/non-scientific timeout wording matching ui-blood/mac/shell_shim.m
 *   - Rolling 4096-byte valid-UTF-8 error tail (trim_utf8_tail + utf8_char)
 *   - EMFILE/ENFILE pipe-exhaustion safety (all fds initialized to -1; fd 0 never touched)
 *   - Deadline-landing exit check via waitid(P_PID, ..., WEXITED | WNOHANG | WNOWAIT)
 *   - Repeated kill(-pgid, SIGKILL) loop for fork-racing child process groups
 *   - stop_recipe: a flag and a wake pipe the worker polls, so that every process-group signal is
 *     sent by the worker alone, and recipe_is_running for a caller that waits for the cleanup
 *   - PR_SET_PDEATHSIG(SIGKILL) on Linux with getppid() race check so children never orphan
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

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__linux__)
#  include <sys/prctl.h>
#  include <sys/syscall.h>
#endif

extern char **environ;

enum {
    RECIPE_ERROR_CAP = 4096,
    /* Policy: 30m local commit check + 2 * 80m server steps + 10m margin = 200 minutes. */
    RECIPE_TIMEOUT_MS = (30 + 2 * 80 + 10) * 60 * 1000,
    RECIPE_STOP_MS = 10 * 1000,
    RECIPE_DRAIN_MS = 250,
    RECIPE_POLL_SLICE_MS = 25
};

typedef enum {
    RECIPE_ENDED = 0,
    RECIPE_TIMED_OUT = 1,
    RECIPE_NOT_STARTED = 2,
    RECIPE_STOPPED = 3
} RecipeEnd;

typedef struct {
    uint8_t bytes[RECIPE_ERROR_CAP];
    size_t  len;
} Tail;

typedef struct {
    char *exe;
    char *data_dir;
    char *recipe;
    char *server;
    char *name;
    char *mode;
    int   limit_ms;
} RecipeJob;

/* All under rv_linux_lock. The wake descriptor is the write end of the running recipe's stop pipe,
 * -1 while it has none. */
static bool    g_recipe_running = false;
static bool    g_recipe_stop_requested = false;
static int     g_recipe_wake_fd = -1;
static uint8_t g_recipe_error[RECIPE_ERROR_CAP];
static size_t  g_recipe_error_len = 0;

typedef uint64_t (*AwakeClockFn)(void);
static _Atomic(uintptr_t) g_test_clock_fn = 0;

void ravine_linux_recipe_set_test_clock(uint64_t (*awake_ms_fn)(void)) {
    atomic_store_explicit(&g_test_clock_fn, (uintptr_t)awake_ms_fn, memory_order_release);
}

static uint64_t recipe_awake_ms(void) {
    uintptr_t fn_addr = atomic_load_explicit(&g_test_clock_fn, memory_order_acquire);
    if (fn_addr != 0) {
        AwakeClockFn fn = (AwakeClockFn)fn_addr;
        return fn();
    }
    return rv_linux_awake_ms();
}

static bool has_test_clock(void) {
    return atomic_load_explicit(&g_test_clock_fn, memory_order_acquire) != 0;
}

static size_t trim_utf8_tail(const uint8_t *buf, size_t len) {
    if (len == 0) return 0;
    size_t i = len - 1;
    while (i > 0 && (buf[i] & 0xC0u) == 0x80u && len - i < 4) {
        i--;
    }
    uint8_t lead = buf[i];
    size_t want = (lead & 0x80u) == 0u ? 1u
                : (lead & 0xE0u) == 0xC0u ? 2u
                : (lead & 0xF0u) == 0xE0u ? 3u
                : (lead & 0xF8u) == 0xF0u ? 4u
                : 0u;
    return (want == 0 || len - i < want) ? i : len;
}

static bool is_ascii_space(uint8_t c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

/* Number of bytes in the UTF-8 character at `p` out of `left` bytes, or 0 if invalid. */
static size_t utf8_char(const uint8_t *p, size_t left) {
    if (left == 0) return 0;
    uint8_t lead = p[0];
    if (lead < 0x80u) return 1;
    size_t want = (lead >= 0xC2u && lead <= 0xDFu) ? 2u
                : (lead >= 0xE0u && lead <= 0xEFu) ? 3u
                : (lead >= 0xF0u && lead <= 0xF4u) ? 4u
                : 0u;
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

/* Appends up to RECIPE_ERROR_CAP bytes, discarding oldest bytes when full. */
static void tail_add(Tail *tail, const uint8_t *bytes, size_t len) {
    if (len == 0) return;
    if (len >= sizeof tail->bytes) {
        memcpy(tail->bytes, bytes + (len - sizeof tail->bytes), sizeof tail->bytes);
        tail->len = sizeof tail->bytes;
        return;
    }
    size_t room = sizeof tail->bytes - len;
    size_t kept = tail->len < room ? tail->len : room;
    if (kept > 0) {
        memmove(tail->bytes, tail->bytes + tail->len - kept, kept);
    }
    memcpy(tail->bytes + kept, bytes, len);
    tail->len = kept + len;
}

/* Extracts up to `most` trailing valid UTF-8 bytes into `out`, trimming surrounding ASCII
 * whitespace and replacing invalid interior bytes with '?'. */
static size_t tail_text(Tail *tail, size_t most, uint8_t *out) {
    size_t end = trim_utf8_tail(tail->bytes, tail->len);
    size_t start = end > most ? end - most : 0;
    while (start < end && (is_ascii_space(tail->bytes[start]) || (tail->bytes[start] & 0xC0u) == 0x80u)) {
        start++;
    }
    while (end > start && is_ascii_space(tail->bytes[end - 1])) {
        end--;
    }
    for (size_t at = start; at < end;) {
        size_t clen = utf8_char(tail->bytes + at, end - at);
        if (clen == 0) {
            tail->bytes[at] = '?';
            at++;
        } else {
            at += clen;
        }
    }
    size_t n = end - start;
    if (n > 0) memcpy(out, tail->bytes + start, n);
    return n;
}

static int recipe_limit_ms(void) {
    const char *raw = getenv("RAVINE_RECIPE_TIMEOUT_MS");
    if (!raw || raw[0] == '\0') return RECIPE_TIMEOUT_MS;
    if (raw[0] < '0' || raw[0] > '9') return RECIPE_TIMEOUT_MS;
    errno = 0;
    char *end = NULL;
    long long val = strtoll(raw, &end, 10);
    if (errno != 0 || !end || *end != '\0' || val < 1 || val > INT_MAX) {
        return RECIPE_TIMEOUT_MS;
    }
    return (int)val;
}

/* Formats the timeout message plus trailing output into `out` (at most RECIPE_ERROR_CAP bytes,
 * always valid UTF-8, singular/plural exact, never scientific notation). */
static size_t timed_out_text(int limit_ms, Tail *tail, uint8_t *out) {
    enum { MINUTE_MS = 60 * 1000, SECOND_MS = 1000 };
    char limit[64];
    if (limit_ms % MINUTE_MS == 0) {
        int minutes = limit_ms / MINUTE_MS;
        if (minutes == 1) {
            snprintf(limit, sizeof limit, "1 minute");
        } else {
            snprintf(limit, sizeof limit, "%d minutes", minutes);
        }
    } else if (limit_ms % SECOND_MS == 0) {
        int seconds = limit_ms / SECOND_MS;
        if (seconds == 1) {
            snprintf(limit, sizeof limit, "1 second");
        } else {
            snprintf(limit, sizeof limit, "%d seconds", seconds);
        }
    } else {
        int whole = limit_ms / SECOND_MS;
        int frac = limit_ms % SECOND_MS;
        char frac_buf[4];
        snprintf(frac_buf, sizeof frac_buf, "%03d", frac);
        size_t flen = 3;
        while (flen > 1 && frac_buf[flen - 1] == '0') {
            frac_buf[--flen] = '\0';
        }
        snprintf(limit, sizeof limit, "%d.%s seconds", whole, frac_buf);
    }

    char stopped[160];
    int stopped_n = snprintf(stopped, sizeof stopped,
                             "ravine had not finished after %s, and was stopped.", limit);
    if (stopped_n < 0) return 0;
    size_t stopped_len = (size_t)stopped_n;
    if (stopped_len >= sizeof stopped) stopped_len = sizeof stopped - 1;

    static const char suffix[] = " It last said:\n";
    size_t suffix_len = sizeof(suffix) - 1;
    size_t header_len = stopped_len + suffix_len;

    uint8_t said[RECIPE_ERROR_CAP];
    size_t room = header_len < RECIPE_ERROR_CAP ? RECIPE_ERROR_CAP - header_len : 0;
    size_t said_len = tail_text(tail, room, said);
    if (said_len == 0) {
        memcpy(out, stopped, stopped_len);
        return stopped_len;
    }
    memcpy(out, stopped, stopped_len);
    memcpy(out + stopped_len, suffix, suffix_len);
    memcpy(out + header_len, said, said_len);
    return header_len + said_len;
}

/* Non-destructive check whether child `pid` has exited, keeping it as a zombie (WNOWAIT) so its
 * PID/PGID cannot be reused while the process group is still being swept. */
static bool has_exited_info(pid_t pid, siginfo_t *out_info, bool *out_lost) {
    siginfo_t info;
    memset(&info, 0, sizeof info);
    int rc = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT);
    if (out_info) *out_info = info;
    if (out_lost) *out_lost = (rc < 0 && errno == ECHILD);
    if (rc == 0) return info.si_pid == pid;
    return errno == ECHILD;
}

static void close_fd_if_open(int *fd) {
    if (fd && *fd >= 0) {
        close(*fd);
        *fd = -1;
    }
}

static bool recipe_stop_pending(void) {
    rv_linux_lock();
    bool stop = g_recipe_stop_requested;
    rv_linux_unlock();
    return stop;
}

static void set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static RecipeEnd run_bounded(
    const char *exe, char *const argv[], int limit_ms, Tail *tail, int *out_wstatus, int *out_launch_errno) {
    int out_pipe[2] = { -1, -1 };
    int exec_pipe[2] = { -1, -1 };
    /* ravine_linux_stop_recipe writes a byte here, so that a wait of any length ends at once. */
    int stop_pipe[2] = { -1, -1 };
    int pidfd = -1;
    *out_wstatus = 0;
    *out_launch_errno = 0;

    /* EMFILE/ENFILE safety: every fd starts at -1, and only fds >= 0 are ever closed. */
    if (rv_linux_pipe_cloexec(out_pipe) != 0 || rv_linux_pipe_cloexec(exec_pipe) != 0 ||
        rv_linux_pipe_cloexec(stop_pipe) != 0) {
        *out_launch_errno = errno;
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&exec_pipe[0]);
        close_fd_if_open(&exec_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }
    if (recipe_stop_pending()) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&exec_pipe[0]);
        close_fd_if_open(&exec_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_STOPPED;
    }

    set_nonblocking(out_pipe[0]);
    set_nonblocking(stop_pipe[0]);
    set_nonblocking(stop_pipe[1]);

    pid_t parent_pid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        *out_launch_errno = errno;
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&exec_pipe[0]);
        close_fd_if_open(&exec_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }

    if (pid == 0) {
        /* Child process: establish process group and death signal before execve. */
        if (setpgid(0, 0) != 0) {
            int err = errno;
            ssize_t wr = write(exec_pipe[1], &err, sizeof err);
            (void)wr;
            close(exec_pipe[1]);
            _exit(127);
        }
#if defined(__linux__) && defined(PR_SET_PDEATHSIG)
        (void)prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent_pid) {
            _exit(127);
        }
#else
        (void)parent_pid;
#endif
        close(out_pipe[0]);
        close(exec_pipe[0]);

        int null_fd = open("/dev/null", O_RDONLY);
        if (null_fd >= 0) {
            if (null_fd != STDIN_FILENO) {
                (void)dup2(null_fd, STDIN_FILENO);
                close(null_fd);
            }
            (void)fcntl(STDIN_FILENO, F_SETFD, 0);
        } else {
            close(STDIN_FILENO);
        }

        if (dup2(out_pipe[1], STDOUT_FILENO) < 0 || dup2(out_pipe[1], STDERR_FILENO) < 0) {
            int err = errno;
            ssize_t wr = write(exec_pipe[1], &err, sizeof err);
            (void)wr;
            close(exec_pipe[1]);
            _exit(127);
        }
        (void)fcntl(STDOUT_FILENO, F_SETFD, 0);
        (void)fcntl(STDERR_FILENO, F_SETFD, 0);
        if (out_pipe[1] > STDERR_FILENO) {
            close(out_pipe[1]);
        }

        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        (void)sigprocmask(SIG_SETMASK, &empty_mask, NULL);
        signal(SIGPIPE, SIG_DFL);
        signal(SIGUSR1, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);

        execve(exe, argv, environ);
        int err = errno;
        ssize_t wr = write(exec_pipe[1], &err, sizeof err);
        (void)wr;
        close(exec_pipe[1]);
        _exit(127);
    }

    /* Parent: exec_pipe handshake guarantees child's setpgid(0, 0) + execve complete
     * before we ever signal -pid (and avoids the concurrent parent/child setpgid EPERM race on XNU). */
    close_fd_if_open(&out_pipe[1]);
    close_fd_if_open(&exec_pipe[1]);

    int child_errno = 0;
    size_t got_err = 0;
    while (got_err < sizeof child_errno) {
        ssize_t n = read(exec_pipe[0], ((uint8_t *)&child_errno) + got_err, sizeof child_errno - got_err);
        if (n > 0) {
            got_err += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close_fd_if_open(&exec_pipe[0]);

    if (got_err > 0) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        *out_launch_errno = child_errno;
        return RECIPE_NOT_STARTED;
    }

#if defined(__linux__) && defined(SYS_pidfd_open)
    long pfd = syscall(SYS_pidfd_open, pid, 0);
    if (pfd >= 0) {
        pidfd = (int)pfd;
        (void)fcntl(pidfd, F_SETFD, FD_CLOEXEC);
    }
#endif

    int stop_ms = limit_ms < RECIPE_STOP_MS ? limit_ms : RECIPE_STOP_MS;
    uint64_t deadline = recipe_awake_ms() + (uint64_t)limit_ms;
    uint64_t kill_at = 0;
    enum { RUNNING = 0, ASKED_TO_END = 1, KILLED = 2 } stage = RUNNING;
    bool has_ended = false;
    bool ended_before_stop = false;
    bool leader_exit_zero = false;
    bool is_ending = false;
    bool stopped_by_app = false;
    bool timed_out = false;
    bool reaped = false;
    bool child_lost = false;
    int wstatus = 0;

    /* From here on a stop finds the pipe. One asked for while the program started is seen now. */
    rv_linux_lock();
    g_recipe_wake_fd = stop_pipe[1];
    bool early_stop = g_recipe_stop_requested;
    rv_linux_unlock();
    if (early_stop) {
        stopped_by_app = true;
        stage = ASKED_TO_END;
        kill_at = recipe_awake_ms() + (uint64_t)stop_ms;
        deadline = kill_at;
        (void)kill(-pid, SIGTERM);
    }

    while (!has_ended || (out_pipe[0] >= 0 && stage == RUNNING)) {
        if (!has_ended) {
            siginfo_t si;
            if (has_exited_info(pid, &si, &child_lost)) {
                has_ended = true;
                leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                if (stage == RUNNING) {
                    ended_before_stop = true;
                    /* A recipe that naturally exited 0 will never have -pid signaled, so reap
                     * immediately while draining any remaining output; otherwise keep it as a
                     * zombie (WNOWAIT) to pin PGID == pid throughout the group sweep. */
                    if (leader_exit_zero && !reaped) {
                        while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
                        reaped = true;
                    }
                    deadline = recipe_awake_ms() + RECIPE_DRAIN_MS;
                }
                if (out_pipe[0] < 0 || stage != RUNNING) break;
            }
        }

        uint64_t now = recipe_awake_ms();
        if (stage == RUNNING && recipe_stop_pending()) {
            if (ended_before_stop && leader_exit_zero) break;
            stopped_by_app = true;
            stage = ASKED_TO_END;
            kill_at = now + (uint64_t)stop_ms;
            deadline = kill_at;
            if (!reaped && !child_lost) (void)kill(-pid, SIGTERM);
            continue;
        }
        if (now >= deadline) {
            if (has_ended || stage == KILLED) break;
            if (stage == RUNNING && !is_ending) {
                siginfo_t si;
                bool is_gone = has_exited_info(pid, &si, &child_lost);
                if (is_gone) {
                    has_ended = true;
                    leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                    ended_before_stop = true;
                    if (leader_exit_zero && !reaped) {
                        while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
                        reaped = true;
                    }
                    deadline = now + RECIPE_DRAIN_MS;
                    is_ending = true;
                    continue;
                }
                is_ending = out_pipe[0] < 0;
                deadline = now + RECIPE_DRAIN_MS;
                if (is_ending) continue;
            }
            if (stage == RUNNING) {
                timed_out = true;
                (void)kill(-pid, SIGTERM);
                kill_at = now + (uint64_t)stop_ms;
                stage = ASKED_TO_END;
                deadline = kill_at;
            } else {
                (void)kill(-pid, SIGKILL);
                kill_at = now;
                stage = KILLED;
                deadline = now + (uint64_t)stop_ms;
            }
            continue;
        }

        uint64_t rem = deadline - now;
        int wait_ms = rem > (uint64_t)INT_MAX ? INT_MAX : (int)rem;
        if ((pidfd < 0 || has_test_clock()) && wait_ms > RECIPE_POLL_SLICE_MS) {
            wait_ms = RECIPE_POLL_SLICE_MS;
        }
        if (wait_ms < 1) wait_ms = 1;

        struct pollfd pfds[3];
        nfds_t nfds = 0;
        int out_idx = -1;
        int pid_idx = -1;
        int stop_idx = (int)nfds;
        pfds[nfds].fd = stop_pipe[0];
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;
        if (out_pipe[0] >= 0) {
            out_idx = (int)nfds;
            pfds[nfds].fd = out_pipe[0];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (pidfd >= 0 && !has_ended) {
            pid_idx = (int)nfds;
            pfds[nfds].fd = pidfd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }

        int pr = poll(pfds, nfds, wait_ms);
        if (pr <= 0) continue;

        if (pfds[stop_idx].revents != 0) {
            /* The byte only wakes this: what it asks for is read from the flag, at the top. */
            uint8_t woke[16];
            while (read(stop_pipe[0], woke, sizeof woke) > 0) {}
        }
        if (out_idx >= 0 && pfds[out_idx].revents != 0) {
            uint8_t chunk[RECIPE_ERROR_CAP];
            ssize_t n = read(out_pipe[0], chunk, sizeof chunk);
            if (n > 0) {
                tail_add(tail, chunk, (size_t)n);
            } else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) {
                close_fd_if_open(&out_pipe[0]);
            }
        }
        if (pid_idx >= 0 && pfds[pid_idx].revents != 0) {
            siginfo_t si;
            if (has_exited_info(pid, &si, &child_lost)) {
                has_ended = true;
                leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                close_fd_if_open(&pidfd);
                if (stage == RUNNING) {
                    ended_before_stop = true;
                    if (leader_exit_zero && !reaped) {
                        while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
                        reaped = true;
                    }
                    deadline = recipe_awake_ms() + RECIPE_DRAIN_MS;
                }
            }
        }
    }

    /* Drain any already-buffered bytes (e.g., final output flushed on SIGTERM) before closing. */
    if (out_pipe[0] >= 0) {
        for (int tries = 0; tries < 64; tries++) {
            uint8_t chunk[RECIPE_ERROR_CAP];
            ssize_t n = read(out_pipe[0], chunk, sizeof chunk);
            if (n > 0) {
                tail_add(tail, chunk, (size_t)n);
            } else if (n < 0 && errno == EINTR) {
                continue;
            } else {
                break;
            }
        }
    }
    close_fd_if_open(&out_pipe[0]);
    close_fd_if_open(&pidfd);

    /* No stop writes to the pipe once it is forgotten under the lock, so it can be closed. */
    rv_linux_lock();
    if (g_recipe_wake_fd == stop_pipe[1]) g_recipe_wake_fd = -1;
    bool stop_was_asked = g_recipe_stop_requested;
    rv_linux_unlock();
    close_fd_if_open(&stop_pipe[0]);
    close_fd_if_open(&stop_pipe[1]);

    if (!has_ended) {
        siginfo_t si;
        if (has_exited_info(pid, &si, &child_lost)) {
            has_ended = true;
            leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
            if (stage == RUNNING) ended_before_stop = true;
        }
    }
    /* A recipe that ended well before it was asked to stop succeeded, whatever it left running. */
    bool natural_exit_zero = ended_before_stop && leader_exit_zero;
    /* A stop that came as the leader ended was not seen in the loop: the group is still swept. */
    if (stage == RUNNING && stop_was_asked && !natural_exit_zero) {
        stopped_by_app = true;
        stage = ASKED_TO_END;
        kill_at = recipe_awake_ms() + (uint64_t)stop_ms;
    }

    if (stage == RUNNING) {
        if (!reaped && !child_lost) {
            while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
        }
        *out_wstatus = child_lost ? (1 << 8) : wstatus;
        return RECIPE_ENDED;
    }

    /* Leader is still unwaited-for (running or zombie via WNOWAIT), pinning PGID == pid against
     * PID reuse for the entire process-group signal sweep. Only reap via waitpid() at the very end. */
    if (!reaped && !child_lost) {
        (void)kill(-pid, SIGTERM);
        uint64_t kill_end = 0;
        for (;;) {
            if (!has_ended && has_exited_info(pid, NULL, &child_lost)) {
                has_ended = true;
                if (child_lost) break;
            }
            if (has_ended && !rv_linux_pgrp_has_live_members(pid, pid)) break;

            uint64_t now = recipe_awake_ms();
            if (now >= kill_at) {
                (void)kill(-pid, SIGKILL);
                if (!has_ended && has_exited_info(pid, NULL, &child_lost)) {
                    has_ended = true;
                    if (child_lost) break;
                }
                if (has_ended && !rv_linux_pgrp_has_live_members(pid, pid)) break;
                if (kill_end == 0) {
                    kill_end = now + RECIPE_DRAIN_MS;
                } else if (now >= kill_end) {
                    break;
                }
            }
            rv_linux_sleep_ms(20);
        }

        if (!has_ended && !child_lost) {
            (void)kill(-pid, SIGKILL);
            (void)kill(pid, SIGKILL);
        }
        if (!child_lost) {
            while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
        }
    }
    *out_wstatus = wstatus;
    if (natural_exit_zero) return RECIPE_ENDED;
    if (timed_out) return RECIPE_TIMED_OUT;
    return stopped_by_app ? RECIPE_STOPPED : RECIPE_TIMED_OUT;
}

static void free_job(RecipeJob *job) {
    if (!job) return;
    free(job->exe);
    free(job->data_dir);
    free(job->recipe);
    free(job->server);
    free(job->name);
    free(job->mode);
    free(job);
}

static void *recipe_worker(void *arg) {
    sigset_t usr1_set;
    sigemptyset(&usr1_set);
    sigaddset(&usr1_set, SIGUSR1);
    (void)pthread_sigmask(SIG_BLOCK, &usr1_set, NULL);

    RecipeJob *job = (RecipeJob *)arg;
    char *argv[13];
    size_t argc = 0;
    argv[argc++] = job->exe;
    argv[argc++] = (char *)"computers";
    argv[argc++] = (char *)"setup";
    argv[argc++] = (char *)"--recipe";
    argv[argc++] = job->recipe;
    argv[argc++] = (char *)"--data";
    argv[argc++] = job->data_dir;
    if (job->server && job->server[0] != '\0') {
        argv[argc++] = (char *)"--host";
        argv[argc++] = job->server;
    }
    argv[argc++] = (char *)"--";
    argv[argc++] = job->name;
    argv[argc++] = job->mode;
    argv[argc] = NULL;

    Tail tail;
    tail.len = 0;
    int wstatus = 0;
    int launch_errno = 0;
    RecipeEnd end = run_bounded(job->exe, argv, job->limit_ms, &tail, &wstatus, &launch_errno);
    bool ok = (end == RECIPE_ENDED) && WIFEXITED(wstatus) && WEXITSTATUS(wstatus) == 0;

    uint8_t why[RECIPE_ERROR_CAP];
    size_t why_len = 0;
    if (!ok) {
        if (end == RECIPE_TIMED_OUT) {
            why_len = timed_out_text(job->limit_ms, &tail, why);
        } else if (end == RECIPE_STOPPED) {
            static const char msg[] = "The recipe was stopped.";
            why_len = sizeof(msg) - 1;
            memcpy(why, msg, why_len);
        } else if (end == RECIPE_NOT_STARTED) {
            static const char msg[] = "The ravine command could not be started.";
            why_len = sizeof(msg) - 1;
            memcpy(why, msg, why_len);
        } else {
            why_len = tail_text(&tail, RECIPE_ERROR_CAP, why);
            if (why_len == 0) {
                int code = WIFEXITED(wstatus) ? WEXITSTATUS(wstatus)
                         : WIFSIGNALED(wstatus) ? (128 + WTERMSIG(wstatus))
                         : 1;
                int n = snprintf((char *)why, sizeof why, "ravine exited with %d", code);
                why_len = (n > 0) ? ((size_t)n < sizeof why ? (size_t)n : sizeof why - 1) : 0;
            }
        }
    }
    if (why_len > RECIPE_ERROR_CAP) {
        why_len = trim_utf8_tail(why, RECIPE_ERROR_CAP);
    }

    rv_linux_lock();
    if (why_len > 0) memcpy(g_recipe_error, why, why_len);
    g_recipe_error_len = why_len;
    g_recipe_wake_fd = -1;
    g_recipe_stop_requested = false;
    g_recipe_running = false;
    rv_linux_push_locked(RAVINE_LINUX_RECIPE_DONE, ok ? 1u : 0u);
    rv_linux_unlock();

    free_job(job);
    return NULL;
}

static char *dup_clean_arg(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) return NULL;
    if (memchr(bytes, '\0', len) != NULL) return NULL;
    char *s = malloc(len + 1);
    if (!s) return NULL;
    memcpy(s, bytes, len);
    s[len] = '\0';
    return s;
}

uint32_t ravine_linux_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len) {
    const char *override = getenv("RAVINE_CLI_BIN");
    const uint8_t *exe_ptr = (override && override[0] != '\0') ? (const uint8_t *)override : ravine_path;
    size_t exe_len = (override && override[0] != '\0') ? strlen(override) : ravine_path_len;

    if (!exe_ptr || exe_len == 0 || !data_dir || data_dir_len == 0 ||
        !recipe || recipe_len == 0 || !name || name_len == 0 || !mode || mode_len == 0) {
        return 0;
    }
    if (server_len > 0 && (!server || memchr(server, '\0', server_len) != NULL)) {
        return 0;
    }

    RecipeJob *job = calloc(1, sizeof *job);
    if (!job) return 0;
    job->exe = dup_clean_arg(exe_ptr, exe_len);
    job->data_dir = dup_clean_arg(data_dir, data_dir_len);
    job->recipe = dup_clean_arg(recipe, recipe_len);
    job->name = dup_clean_arg(name, name_len);
    job->mode = dup_clean_arg(mode, mode_len);
    if (server_len > 0) {
        job->server = dup_clean_arg(server, server_len);
    }
    if (!job->exe || !job->data_dir || !job->recipe || !job->name || !job->mode ||
        (server_len > 0 && !job->server)) {
        free_job(job);
        return 0;
    }
    job->limit_ms = recipe_limit_ms();

    rv_linux_lock();
    if (g_recipe_running) {
        rv_linux_unlock();
        free_job(job);
        return 0;
    }
    g_recipe_running = true;
    g_recipe_stop_requested = false;
    g_recipe_wake_fd = -1;
    g_recipe_error_len = 0;
    rv_linux_unlock();

    pthread_t thr;
    pthread_attr_t attr;
    bool started = false;
    if (pthread_attr_init(&attr) == 0) {
        (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        sigset_t usr1_set, old_set;
        sigemptyset(&usr1_set);
        sigaddset(&usr1_set, SIGUSR1);
        bool blocked = (pthread_sigmask(SIG_BLOCK, &usr1_set, &old_set) == 0);
        started = (pthread_create(&thr, &attr, recipe_worker, job) == 0);
        if (blocked) (void)pthread_sigmask(SIG_SETMASK, &old_set, NULL);
        pthread_attr_destroy(&attr);
    }
    if (!started) {
        rv_linux_lock();
        g_recipe_stop_requested = false;
        g_recipe_running = false;
        rv_linux_unlock();
        free_job(job);
        return 0;
    }
    return 1;
}

uint32_t ravine_linux_recipe_is_running(void) {
    rv_linux_lock();
    bool running = g_recipe_running;
    rv_linux_unlock();
    return running ? 1u : 0u;
}

void ravine_linux_stop_recipe(void) {
    rv_linux_lock();
    if (g_recipe_running && !g_recipe_stop_requested) {
        g_recipe_stop_requested = true;
        if (g_recipe_wake_fd >= 0) {
            /* Its read end is open for as long as it is named here, and it does not block. */
            uint8_t byte = 2;
            while (write(g_recipe_wake_fd, &byte, 1) < 0 && errno == EINTR) {}
        }
    }
    rv_linux_unlock();
}

uint64_t ravine_linux_recipe_error(uint8_t *out, size_t cap) {
    rv_linux_lock();
    size_t len = g_recipe_error_len;
    bool fits = out != NULL && len > 0 && len <= cap;
    if (fits) memcpy(out, g_recipe_error, len);
    rv_linux_unlock();
    return fits ? (uint64_t)len : 0;
}

uint32_t ravine_host_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len) {
    return ravine_linux_run_recipe(
        ravine_path, ravine_path_len, data_dir, data_dir_len,
        recipe, recipe_len, server, server_len, name, name_len, mode, mode_len);
}

uint32_t ravine_host_recipe_is_running(void) {
    return ravine_linux_recipe_is_running();
}

void ravine_host_stop_recipe(void) {
    ravine_linux_stop_recipe();
}

uint64_t ravine_host_recipe_error(uint8_t *out, size_t cap) {
    return ravine_linux_recipe_error(out, cap);
}
