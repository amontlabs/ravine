// Dev-only macOS hot-reload host controller.
//
// Owns resident handles across dylib swaps (`RavinePresenter`, detached `NSWindow` handles +
// encoded `MorphSnapshot` blobs, `BUI1` UI state snapshot, live Metal material readiness) and
// runs the `dlopen` / `dlsym("ravine_mac_hot_run")` reload loop.
//
// NEVER listed in production `ui-blood/package.blood` `c_sources`.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#include "hot_host.h"
#include "ravine_mac.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <os/lock.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

typedef struct {
    uint32_t win_id;
    uint64_t handle;
    uint32_t visible;
    float width;
    float height;
    uint32_t focused;
    uint8_t *morph;
    size_t morph_len;
} HotDetachedWindow;

static os_unfair_lock g_hot_lock = OS_UNFAIR_LOCK_INIT;

// Control channel state (guarded by g_hot_lock).
static int g_ctl_fd = -1;
static bool g_ctl_init_attempted = false;
static char g_line_buf[RAVINE_HOT_MAX_CMD_LINE + 1];
static size_t g_line_len = 0;
static bool g_line_overflow = false;
static bool g_line_has_nul = false;

// Coalesced FIFO pending command queue (at most one slot per command kind 1..5).
enum { HOT_CMD_KINDS = RAVINE_HOT_CMD_QUERY };
static uint32_t g_cmd_order[HOT_CMD_KINDS];
static size_t g_cmd_order_len = 0;

static char g_loaded_dylib[PATH_MAX];
static char g_pending_dylib[PATH_MAX];
static char g_active_dylib[PATH_MAX];
static char g_pending_materials[PATH_MAX];
static char g_active_materials[PATH_MAX];
static char g_pending_checkpoint[PATH_MAX];
static char g_active_checkpoint[PATH_MAX];
static char g_pending_toast[RAVINE_HOT_MAX_TOAST_BYTES + 1];
static size_t g_pending_toast_len = 0;
static char g_active_toast[RAVINE_HOT_MAX_TOAST_BYTES + 1];
static size_t g_active_toast_len = 0;

// Queries oldest first, each `<req_id> <verb>`, and the one Blood was last told of.
enum { HOT_QUERY_CAP = RAVINE_HOT_MAX_REQ_BYTES + 16 };
static char g_pending_queries[RAVINE_HOT_MAX_QUERIES][HOT_QUERY_CAP];
static size_t g_pending_query_count = 0;
static char g_active_query[HOT_QUERY_CAP];

// The newest generation that said it is on screen, and the generation currently loaded by host_main.
static bool g_frame_said = false;
static uint32_t g_frame_gen = 0;
static uint32_t g_active_gen = 0;

// Resident application state across dylib generations (guarded by g_hot_lock).
static uint64_t g_hot_presenter = 0;
static uint32_t g_hot_materials_ready = 0;
static uint8_t *g_handoff_buf = NULL;
static size_t g_handoff_len = 0;
static bool g_disk_handoff_checked = false;
static uint64_t g_checkpoint_seq = 0;

static HotDetachedWindow g_detached[RAVINE_HOT_MAX_DETACHED];
static uint32_t g_detached_count = 0;

// MARK: Helpers

static bool env_is_one(const char *name) {
    const char *val = getenv(name);
    return val && strcmp(val, "1") == 0;
}

static uint32_t load_u32_le(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static size_t trim_utf8_bound(const uint8_t *buf, size_t len) {
    if (!buf || len == 0) return 0;
    size_t end = len;
    while (end > 0) {
        size_t i = end - 1u;
        while (i > 0 && (buf[i] & 0xC0u) == 0x80u) i--;
        uint8_t lead = buf[i];
        size_t want = (lead < 0x80u) ? 1u
                    : (lead >= 0xC2u && lead <= 0xDFu) ? 2u
                    : (lead >= 0xE0u && lead <= 0xEFu) ? 3u
                    : (lead >= 0xF0u && lead <= 0xF4u) ? 4u : 0u;
        size_t avail = end - i;
        if (want == 0u || avail < want) {
            end = i;
            continue;
        }
        if ((want == 3u && ((lead == 0xE0u && buf[i + 1] < 0xA0u) || (lead == 0xEDu && buf[i + 1] > 0x9Fu))) ||
            (want == 4u && ((lead == 0xF0u && buf[i + 1] < 0x90u) || (lead == 0xF4u && buf[i + 1] > 0x8Fu)))) {
            end = i;
            continue;
        }
        return i + want;
    }
    return 0;
}

static bool has_suffix(const char *path, const char *suffix) {
    size_t plen = strlen(path), slen = strlen(suffix);
    return plen >= slen && memcmp(path + (plen - slen), suffix, slen) == 0;
}

static uint64_t parse_gen_number(const char *path, uint64_t fallback_gen) {
    if (!path || path[0] == '\0') return fallback_gen;
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (strncmp(base, "ui_gen", 6) != 0) return fallback_gen;
    const char *p = base + 6;
    if (*p < '0' || *p > '9') return fallback_gen;
    uint64_t val = 0;
    while (*p >= '0' && *p <= '9') {
        uint64_t digit = (uint64_t)(*p - '0');
        if (val > (UINT64_MAX - digit) / 10uLL) return fallback_gen;
        val = val * 10uLL + digit;
        p++;
    }
    if (strcmp(p, ".dylib") != 0 || val == 0) return fallback_gen;
    return val;
}

static bool has_dotdot_segment(const char *path) {
    const char *p = path;
    while (*p) {
        while (*p == '/') p++;
        const char *seg = p;
        while (*p && *p != '/') p++;
        size_t len = (size_t)(p - seg);
        if (len == 2 && seg[0] == '.' && seg[1] == '.') return true;
    }
    return false;
}

static bool is_within_dir(const char *resolved_path, const char *resolved_dir) {
    size_t dlen = strlen(resolved_dir);
    if (dlen == 0 || (dlen == 1 && resolved_dir[0] == '/')) return false;
    while (dlen > 1 && resolved_dir[dlen - 1] == '/') dlen--;
    if (strncmp(resolved_path, resolved_dir, dlen) != 0) return false;
    return resolved_path[dlen] == '/';
}

static void unlink_if_in_gen_dir(const char *path) {
    if (!path || path[0] != '/') return;
    const char *gen_dir = getenv("RAVINE_HOT_GEN_DIR");
    if (!gen_dir || gen_dir[0] == '\0') return;
    char canon_dir[PATH_MAX], canon_path[PATH_MAX];
    if (!realpath(gen_dir, canon_dir) || !realpath(path, canon_path)) return;
    if (is_within_dir(canon_path, canon_dir)) {
        (void)unlink(canon_path);
    }
}

static bool dir_is_private_owned(const char *canon_dir) {
    struct stat st;
    return stat(canon_dir, &st) == 0
        && S_ISDIR(st.st_mode)
        && st.st_uid == geteuid()
        && (st.st_mode & 0022) == 0;
}

// Validates that `raw` is a clean absolute path to an existing single-link regular file owned by
// this user (not group/world-writable), with the required `suffix` (when non-NULL), and confined
// strictly inside a user-owned, non-group/world-writable `RAVINE_HOT_GEN_DIR` (failing closed
// whenever `RAVINE_HOT_GEN_DIR` is unset or empty). Writes canonical path to `resolved_out`.
static bool validate_gen_artifact_path(const char *raw, const char *suffix, char resolved_out[PATH_MAX]) {
    if (!raw || raw[0] != '/' || has_dotdot_segment(raw)) return false;
    if (suffix && !has_suffix(raw, suffix)) return false;

    const char *gen_dir = getenv("RAVINE_HOT_GEN_DIR");
    if (!gen_dir || gen_dir[0] != '/' || has_dotdot_segment(gen_dir)) return false;
    char canon_dir[PATH_MAX];
    if (!realpath(gen_dir, canon_dir) || !dir_is_private_owned(canon_dir)) return false;

    char canon[PATH_MAX];
    if (!realpath(raw, canon)) return false;
    if (suffix && !has_suffix(canon, suffix)) return false;
    if (!is_within_dir(canon, canon_dir)) return false;

    const char *slash = strrchr(canon, '/');
    if (!slash || slash == canon) return false;
    size_t parent_len = (size_t)(slash - canon);
    if (parent_len >= PATH_MAX) return false;
    char parent[PATH_MAX];
    memcpy(parent, canon, parent_len);
    parent[parent_len] = '\0';
    if (!dir_is_private_owned(parent)) return false;

    struct stat st;
    if (stat(canon, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()
        || (st.st_mode & 0022) != 0 || st.st_nlink != 1 || st.st_size <= 0) {
        return false;
    }

    if (strlcpy(resolved_out, canon, PATH_MAX) >= PATH_MAX) return false;
    return true;
}

// Validates an explicit checkpoint path argument from the control socket: must match the
// configured `RAVINE_HOT_STATE_FILE` or lie inside `RAVINE_HOT_GEN_DIR` (non-symlink parent).
static bool validate_checkpoint_path(const char *raw, char out[PATH_MAX]) {
    if (!raw || raw[0] != '/' || has_dotdot_segment(raw)) return false;
    if (strlen(raw) >= PATH_MAX) return false;

    const char *state_env = getenv("RAVINE_HOT_STATE_FILE");
    if (state_env && state_env[0] != '\0' && strcmp(raw, state_env) == 0) {
        strlcpy(out, raw, PATH_MAX);
        return true;
    }

    const char *gen_dir = getenv("RAVINE_HOT_GEN_DIR");
    if (!gen_dir || gen_dir[0] == '\0') return false;

    const char *slash = strrchr(raw, '/');
    if (!slash || slash[1] == '\0') return false;
    size_t parent_len = (size_t)(slash - raw);
    if (parent_len == 0 || parent_len >= PATH_MAX) return false;
    char parent[PATH_MAX];
    memcpy(parent, raw, parent_len);
    parent[parent_len] = '\0';

    char canon_parent[PATH_MAX], canon_gen[PATH_MAX];
    if (!realpath(parent, canon_parent) || !realpath(gen_dir, canon_gen)) return false;
    if (strcmp(canon_parent, canon_gen) != 0 && !is_within_dir(canon_parent, canon_gen)) return false;

    int n = snprintf(out, PATH_MAX, "%s/%s", canon_parent, slash + 1);
    return n > 0 && (size_t)n < PATH_MAX;
}

static bool write_all_fd(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

static bool write_atomic_state_file(const char *path, const uint8_t *data, size_t len) {
    if (!path || path[0] != '/' || has_dotdot_segment(path) || !data || len == 0) return false;
    const char *slash = strrchr(path, '/');
    if (!slash || slash[1] == '\0') return false;

    // Refuse replacing a symlink at destination.
    struct stat existing;
    if (lstat(path, &existing) == 0 && S_ISLNK(existing.st_mode)) return false;

    size_t dir_len = (size_t)(slash - path);
    if (dir_len >= PATH_MAX - 64) return false;

    os_unfair_lock_lock(&g_hot_lock);
    uint64_t seq = ++g_checkpoint_seq;
    os_unfair_lock_unlock(&g_hot_lock);

    char tmp_path[PATH_MAX];
    int n = snprintf(tmp_path, sizeof tmp_path, "%.*s/.ravine_hot_state.%d.%llu.tmp",
        (int)(dir_len == 0 ? 1 : dir_len), dir_len == 0 ? "/" : path, (int)getpid(), (unsigned long long)seq);
    if (n <= 0 || (size_t)n >= sizeof tmp_path) return false;

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return false;
    (void)fchmod(fd, 0600);

    bool ok = write_all_fd(fd, data, len) && fsync(fd) == 0;
    if (close(fd) != 0) ok = false;
    if (!ok) {
        (void)unlink(tmp_path);
        return false;
    }
    if (rename(tmp_path, path) != 0) {
        (void)unlink(tmp_path);
        return false;
    }
    return true;
}

// Validates the 12-byte BUI1 envelope header matching `pkg/ui/handoff/handoff.blood`:
//   [0..4]  = "BUI1"
//   [4..8]  = schema_ver (u32 LE, != 0)
//   [8..12] = payload_len (u32 LE, total == 12 + payload_len)
static bool bui1_envelope_valid(const uint8_t *buf, size_t len) {
    if (!buf || len < 12) return false;
    if (memcmp(buf, "BUI1", 4) != 0) return false;
    uint32_t schema_ver = load_u32_le(buf + 4);
    if (schema_ver == 0) return false;
    uint64_t declared = (uint64_t)load_u32_le(buf + 8);
    return (uint64_t)(len - 12) == declared;
}

static void maybe_load_disk_handoff(void) {
    os_unfair_lock_lock(&g_hot_lock);
    bool should_load = !g_disk_handoff_checked && g_handoff_len == 0;
    g_disk_handoff_checked = true;
    os_unfair_lock_unlock(&g_hot_lock);
    if (!should_load) return;

    const char *state_path = getenv("RAVINE_HOT_STATE_FILE");
    if (!state_path || state_path[0] != '/' || has_dotdot_segment(state_path)) return;

    // O_NONBLOCK ensures a FIFO standing at `state_path` never blocks startup.
    int fd = open(state_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return;

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()
        || (st.st_mode & 0077) != 0 || st.st_nlink != 1
        || st.st_size < 12 || (uint64_t)st.st_size > (uint64_t)RAVINE_HOT_MAX_HANDOFF_BYTES) {
        close(fd);
        return;
    }

    size_t want = (size_t)st.st_size;
    uint8_t *buf = malloc(want);
    if (!buf) {
        close(fd);
        return;
    }

    size_t got = 0;
    bool ok = true;
    while (got < want) {
        ssize_t r = read(fd, buf + got, want - got);
        if (r > 0) {
            got += (size_t)r;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            ok = false;
            break;
        }
    }
    close(fd);

    if (!ok || got != want || !bui1_envelope_valid(buf, got)) {
        free(buf);
        return;
    }

    os_unfair_lock_lock(&g_hot_lock);
    if (g_handoff_len == 0) {
        free(g_handoff_buf);
        g_handoff_buf = buf;
        g_handoff_len = got;
        buf = NULL;
    }
    os_unfair_lock_unlock(&g_hot_lock);
    free(buf);
}

// MARK: Control channel

static bool set_nonblock_cloexec(int fd) {
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) return false;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return false;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static int open_ctl_channel(void) {
    const char *fd_env = getenv("RAVINE_HOT_CTL_FD");
    if (fd_env && fd_env[0] != '\0') {
        char *end = NULL;
        errno = 0;
        long parsed = strtol(fd_env, &end, 10);
        if (errno == 0 && end != fd_env && *end == '\0' && parsed >= 0 && parsed <= INT_MAX) {
            int dup_fd = fcntl((int)parsed, F_DUPFD_CLOEXEC, 0);
            if (dup_fd >= 0) {
                if (set_nonblock_cloexec(dup_fd)) return dup_fd;
                close(dup_fd);
            }
        }
    }

    const char *sock_path = getenv("RAVINE_HOT_CTL_SOCK");
    if (sock_path && sock_path[0] != '\0') {
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof addr);
        addr.sun_family = AF_UNIX;
        size_t slen = strlen(sock_path);
        if (slen == 0 || slen >= sizeof addr.sun_path) {
            fprintf(stderr, "ravine hot host: control socket path too long (%zu bytes)\n", slen);
            return -1;
        }
        memcpy(addr.sun_path, sock_path, slen + 1);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        int one = 1;
        (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        int rc;
        do { rc = connect(fd, (const struct sockaddr *)&addr, sizeof addr); } while (rc < 0 && errno == EINTR);
        if (rc != 0) {
            close(fd);
            return -1;
        }
        uid_t peer_uid = (uid_t)-1;
        gid_t peer_gid = (gid_t)-1;
        if (getpeereid(fd, &peer_uid, &peer_gid) != 0 || peer_uid != geteuid() || !set_nonblock_cloexec(fd)) {
            close(fd);
            return -1;
        }
        return fd;
    }

    return -1;
}

static int ensure_ctl_fd_open(void) {
    os_unfair_lock_lock(&g_hot_lock);
    int fd = g_ctl_fd;
    bool need_init = (fd < 0 && !g_ctl_init_attempted);
    if (need_init) g_ctl_init_attempted = true;
    os_unfair_lock_unlock(&g_hot_lock);

    if (!need_init) return fd;

    int opened = open_ctl_channel();
    os_unfair_lock_lock(&g_hot_lock);
    if (g_ctl_fd < 0) {
        g_ctl_fd = opened;
        opened = -1;
    }
    fd = g_ctl_fd;
    os_unfair_lock_unlock(&g_hot_lock);
    if (opened >= 0) close(opened);
    return fd;
}

static void enqueue_cmd_locked(uint32_t kind) {
    for (size_t i = 0; i < g_cmd_order_len; i++) {
        if (g_cmd_order[i] == kind) return;
    }
    if (g_cmd_order_len < HOT_CMD_KINDS) {
        g_cmd_order[g_cmd_order_len++] = kind;
    }
}

static void remove_cmd_locked(uint32_t kind) {
    for (size_t i = 0; i < g_cmd_order_len; i++) {
        if (g_cmd_order[i] == kind) {
            for (size_t j = i + 1; j < g_cmd_order_len; j++) {
                g_cmd_order[j - 1] = g_cmd_order[j];
            }
            g_cmd_order_len--;
            return;
        }
    }
}

// The length of the request id `text` starts with, or 0 when what is there is none.
static size_t req_id_len(const char *text) {
    size_t len = strspn(text, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-");
    return len <= RAVINE_HOT_MAX_REQ_BYTES && (text[len] == '\0' || text[len] == ' ') ? len : 0;
}

static bool is_query_verb(const char *verb) {
    static const char *const verbs[] = { "lint", "a11y", "metrics", "dump" };
    for (size_t i = 0; i < sizeof verbs / sizeof *verbs; i++) {
        if (strcmp(verb, verbs[i]) == 0) return true;
    }
    return false;
}

static void handle_ctl_line(const char *line, size_t len) {
    while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == '\n')) len--;
    if (len == 0) return;

    char copy[RAVINE_HOT_MAX_CMD_LINE + 1];
    if (len > RAVINE_HOT_MAX_CMD_LINE) return;
    memcpy(copy, line, len);
    copy[len] = '\0';

    if (strncmp(copy, "reload ", 7) == 0) {
        char resolved[PATH_MAX];
        if (!validate_gen_artifact_path(copy + 7, ".dylib", resolved)) {
            fprintf(stderr, "ravine hot host: rejected reload path: %s\n", copy + 7);
            return;
        }
        char superseded[PATH_MAX];
        superseded[0] = '\0';
        os_unfair_lock_lock(&g_hot_lock);
        if (g_pending_dylib[0] != '\0'
            && strcmp(g_pending_dylib, resolved) != 0
            && strcmp(g_pending_dylib, g_loaded_dylib) != 0
            && strcmp(g_pending_dylib, g_active_dylib) != 0) {
            strlcpy(superseded, g_pending_dylib, sizeof superseded);
        }
        strlcpy(g_pending_dylib, resolved, sizeof g_pending_dylib);
        enqueue_cmd_locked(RAVINE_HOT_CMD_RELOAD);
        os_unfair_lock_unlock(&g_hot_lock);

        if (superseded[0] != '\0') {
            unlink_if_in_gen_dir(superseded);
        }
    } else if (strncmp(copy, "materials ", 10) == 0) {
        char resolved[PATH_MAX];
        if (!validate_gen_artifact_path(copy + 10, ".metallib", resolved)) {
            fprintf(stderr, "ravine hot host: rejected materials path: %s\n", copy + 10);
            return;
        }
        os_unfair_lock_lock(&g_hot_lock);
        strlcpy(g_pending_materials, resolved, sizeof g_pending_materials);
        enqueue_cmd_locked(RAVINE_HOT_CMD_MATERIALS);
        os_unfair_lock_unlock(&g_hot_lock);
    } else if (strcmp(copy, "checkpoint") == 0) {
        os_unfair_lock_lock(&g_hot_lock);
        g_pending_checkpoint[0] = '\0';
        enqueue_cmd_locked(RAVINE_HOT_CMD_CHECKPOINT);
        os_unfair_lock_unlock(&g_hot_lock);
    } else if (strncmp(copy, "checkpoint ", 11) == 0) {
        char target[PATH_MAX];
        if (!validate_checkpoint_path(copy + 11, target)) {
            fprintf(stderr, "ravine hot host: rejected checkpoint path: %s\n", copy + 11);
            return;
        }
        os_unfair_lock_lock(&g_hot_lock);
        strlcpy(g_pending_checkpoint, target, sizeof g_pending_checkpoint);
        enqueue_cmd_locked(RAVINE_HOT_CMD_CHECKPOINT);
        os_unfair_lock_unlock(&g_hot_lock);
    } else if (strncmp(copy, "toast ", 6) == 0) {
        const uint8_t *msg = (const uint8_t *)(copy + 6);
        size_t mlen = len - 6;
        if (mlen > RAVINE_HOT_MAX_TOAST_BYTES) {
            mlen = trim_utf8_bound(msg, RAVINE_HOT_MAX_TOAST_BYTES);
        }
        os_unfair_lock_lock(&g_hot_lock);
        if (mlen > 0) memcpy(g_pending_toast, msg, mlen);
        g_pending_toast[mlen] = '\0';
        g_pending_toast_len = mlen;
        enqueue_cmd_locked(RAVINE_HOT_CMD_TOAST);
        os_unfair_lock_unlock(&g_hot_lock);
    } else if (strncmp(copy, "dump ", 5) == 0) {
        const char *req = copy + 5;
        size_t req_len = req_id_len(req);
        if (req_len == 0 || req[req_len] != '\0') {
            fprintf(stderr, "ravine hot host: rejected dump request\n");
            return;
        }
        bool written = rv_trace_dump_req(req, "ctl");
        fprintf(stderr, "[ravine-hot] dump_%s req=%s\n", written ? "confirmed" : "failed", req);
        fflush(stderr);
    } else if (strncmp(copy, "query ", 6) == 0) {
        const char *query = copy + 6;
        size_t req_len = req_id_len(query);
        if (req_len == 0 || query[req_len] != ' ' || !is_query_verb(query + req_len + 1)) {
            fprintf(stderr, "ravine hot host: rejected query\n");
            return;
        }
        os_unfair_lock_lock(&g_hot_lock);
        bool full = g_pending_query_count == RAVINE_HOT_MAX_QUERIES;
        if (!full) {
            strlcpy(g_pending_queries[g_pending_query_count++], query, HOT_QUERY_CAP);
            enqueue_cmd_locked(RAVINE_HOT_CMD_QUERY);
        }
        os_unfair_lock_unlock(&g_hot_lock);
        if (full) fprintf(stderr, "ravine hot host: rejected query: %d wait already\n", RAVINE_HOT_MAX_QUERIES);
    }
}

static void drain_ctl_channel(void) {
    int fd = ensure_ctl_fd_open();
    if (fd < 0) return;

    uint8_t chunk[2048];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            os_unfair_lock_lock(&g_hot_lock);
            if (g_ctl_fd == fd) {
                close(g_ctl_fd);
                g_ctl_fd = -1;
            }
            os_unfair_lock_unlock(&g_hot_lock);
            break;
        }
        if (n == 0) {
            os_unfair_lock_lock(&g_hot_lock);
            if (g_ctl_fd == fd) {
                close(g_ctl_fd);
                g_ctl_fd = -1;
            }
            os_unfair_lock_unlock(&g_hot_lock);
            break;
        }

        os_unfair_lock_lock(&g_hot_lock);
        for (ssize_t i = 0; i < n; i++) {
            uint8_t c = chunk[i];
            if (c == '\n') {
                char completed[RAVINE_HOT_MAX_CMD_LINE + 1];
                size_t clen = 0;
                bool valid = false;
                bool overflowed = false;

                if (!g_line_overflow && !g_line_has_nul && g_line_len > 0) {
                    memcpy(completed, g_line_buf, g_line_len);
                    completed[g_line_len] = '\0';
                    clen = g_line_len;
                    valid = true;
                } else if (g_line_overflow) {
                    overflowed = true;
                }
                g_line_len = 0;
                g_line_overflow = false;
                g_line_has_nul = false;

                if (valid || overflowed) {
                    os_unfair_lock_unlock(&g_hot_lock);
                    if (overflowed) {
                        fprintf(stderr, "ravine hot host: dropped oversized control command (>%d bytes)\n",
                            RAVINE_HOT_MAX_CMD_LINE);
                    } else {
                        handle_ctl_line(completed, clen);
                    }
                    os_unfair_lock_lock(&g_hot_lock);
                }
            } else {
                if (c == '\0') {
                    g_line_has_nul = true;
                } else if (!g_line_overflow) {
                    if (g_line_len < RAVINE_HOT_MAX_CMD_LINE) {
                        g_line_buf[g_line_len++] = (char)c;
                    } else {
                        g_line_overflow = true;
                        g_line_len = 0;
                    }
                }
            }
        }
        os_unfair_lock_unlock(&g_hot_lock);
    }
}

int32_t ravine_mac_hot_fd(void) {
    @autoreleasepool {
        return (int32_t)ensure_ctl_fd_open();
    }
}

uint32_t ravine_mac_hot_poll_cmd(void) {
    @autoreleasepool {
        drain_ctl_channel();

        os_unfair_lock_lock(&g_hot_lock);
        if (g_cmd_order_len == 0) {
            os_unfair_lock_unlock(&g_hot_lock);
            return RAVINE_HOT_CMD_NONE;
        }
        uint32_t cmd = g_cmd_order[0];
        for (size_t i = 1; i < g_cmd_order_len; i++) {
            g_cmd_order[i - 1] = g_cmd_order[i];
        }
        g_cmd_order_len--;

        if (cmd == RAVINE_HOT_CMD_RELOAD) {
            strlcpy(g_active_dylib, g_pending_dylib, sizeof g_active_dylib);
        } else if (cmd == RAVINE_HOT_CMD_MATERIALS) {
            strlcpy(g_active_materials, g_pending_materials, sizeof g_active_materials);
        } else if (cmd == RAVINE_HOT_CMD_CHECKPOINT) {
            strlcpy(g_active_checkpoint, g_pending_checkpoint, sizeof g_active_checkpoint);
        } else if (cmd == RAVINE_HOT_CMD_TOAST) {
            if (g_pending_toast_len > 0) memcpy(g_active_toast, g_pending_toast, g_pending_toast_len);
            g_active_toast[g_pending_toast_len] = '\0';
            g_active_toast_len = g_pending_toast_len;
        } else if (cmd == RAVINE_HOT_CMD_QUERY && g_pending_query_count > 0) {
            memcpy(g_active_query, g_pending_queries[0], HOT_QUERY_CAP);
            g_pending_query_count--;
            memmove(g_pending_queries[0], g_pending_queries[1], g_pending_query_count * HOT_QUERY_CAP);
            // Each query is a command of its own: Blood answers one before it is told of the next.
            if (g_pending_query_count > 0) enqueue_cmd_locked(RAVINE_HOT_CMD_QUERY);
        }
        os_unfair_lock_unlock(&g_hot_lock);
        return cmd;
    }
}

uint64_t ravine_mac_hot_query(uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!out) return 0;
        os_unfair_lock_lock(&g_hot_lock);
        size_t len = strlen(g_active_query);
        if (len > cap) len = 0;
        if (len > 0) memcpy(out, g_active_query, len);
        os_unfair_lock_unlock(&g_hot_lock);
        return (uint64_t)len;
    }
}

// Writes a whole line to stderr, which may be a pipe much shorter than it. A reader that takes nothing for five
// seconds is given up on.
static bool write_stderr_line(const char *line, size_t len) {
    size_t wrote = 0;
    fflush(stderr);
    flockfile(stderr);
    while (wrote < len) {
        ssize_t n = write(STDERR_FILENO, line + wrote, len - wrote);
        if (n > 0) {
            wrote += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd room = { .fd = STDERR_FILENO, .events = POLLOUT };
            if (poll(&room, 1, 5000) <= 0 && errno != EINTR) break;
        } else if (n == 0 || errno != EINTR) {
            break;
        }
    }
    funlockfile(stderr);
    return wrote == len;
}

uint32_t ravine_mac_hot_reply(const uint8_t *json, size_t len) {
    @autoreleasepool {
        static const char head[] = "[ravine-hot] query_reply ";
        if (!json || len == 0 || len > RAVINE_HOT_MAX_REPLY_BYTES) return 0;
        char *line = malloc(sizeof head + 2 * len + 1);
        if (!line) return 0;
        size_t used = sizeof head - 1;
        memcpy(line, head, used);
        for (size_t i = 0; i < len; i++) {
            // JSON has these bytes between two values only, where they mean nothing.
            if (json[i] < 0x20) continue;
            // U+2028 and U+2029 may be in a string, and are ends of line to some readers.
            if (len - i >= 3 && json[i] == 0xE2 && json[i + 1] == 0x80 && (json[i + 2] == 0xA8 || json[i + 2] == 0xA9)) {
                memcpy(line + used, json[i + 2] == 0xA8 ? "\\u2028" : "\\u2029", 6);
                used += 6;
                i += 2;
                continue;
            }
            line[used++] = (char)json[i];
        }
        line[used++] = '\n';
        bool written = write_stderr_line(line, used);
        free(line);
        return written;
    }
}

uint32_t ravine_mac_hot_generation(void) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t gen = g_active_gen;
    os_unfair_lock_unlock(&g_hot_lock);
    return gen;
}

void ravine_mac_hot_frame_ready(uint32_t gen) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_hot_lock);
        if (gen == 0 && g_active_gen > 0) gen = g_active_gen;
        bool told = g_frame_said && gen <= g_frame_gen;
        if (!told) {
            g_frame_said = true;
            g_frame_gen = gen;
        }
        os_unfair_lock_unlock(&g_hot_lock);
        if (told) return;
        fprintf(stderr, "[ravine-hot] frame_ready gen=%u\n", gen);
        fflush(stderr);
    }
}

uint64_t ravine_mac_hot_toast(uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!out || cap == 0) return 0;
        os_unfair_lock_lock(&g_hot_lock);
        size_t len = g_active_toast_len;
        if (len > cap) len = trim_utf8_bound((const uint8_t *)g_active_toast, cap);
        if (len > 0) memcpy(out, g_active_toast, len);
        os_unfair_lock_unlock(&g_hot_lock);
        return (uint64_t)len;
    }
}

// MARK: Resident presenter & materials

uint64_t ravine_mac_hot_presenter_get(void) {
    os_unfair_lock_lock(&g_hot_lock);
    uint64_t p = g_hot_presenter;
    os_unfair_lock_unlock(&g_hot_lock);
    return p;
}

void ravine_mac_hot_presenter_set(uint64_t presenter) {
    os_unfair_lock_lock(&g_hot_lock);
    g_hot_presenter = presenter;
    os_unfair_lock_unlock(&g_hot_lock);
}

uint32_t ravine_mac_hot_materials_ready(void) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t r = g_hot_materials_ready;
    os_unfair_lock_unlock(&g_hot_lock);
    return r;
}

void ravine_mac_hot_set_materials_ready(uint32_t ready) {
    os_unfair_lock_lock(&g_hot_lock);
    g_hot_materials_ready = ready ? 1u : 0u;
    os_unfair_lock_unlock(&g_hot_lock);
}

uint32_t ravine_mac_hot_reload_materials(uint64_t host) {
    @autoreleasepool {
        if (host == 0) return 0;

        char path[PATH_MAX];
        os_unfair_lock_lock(&g_hot_lock);
        const char *src = g_active_materials[0] != '\0' ? g_active_materials : g_pending_materials;
        strlcpy(path, src, sizeof path);
        os_unfair_lock_unlock(&g_hot_lock);

        char resolved[PATH_MAX];
        if (!validate_gen_artifact_path(path, ".metallib", resolved)) {
            fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", path[0] != '\0' ? path : "<empty>");
            fflush(stderr);
            return 0;
        }

        int fd = open(resolved, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        if (fd < 0) {
            fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", resolved);
            fflush(stderr);
            return 0;
        }

        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()
            || (st.st_mode & 0022) != 0 || st.st_nlink != 1
            || st.st_size <= 0 || (uint64_t)st.st_size > (uint64_t)RAVINE_HOT_MAX_METALLIB_BYTES) {
            close(fd);
            fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", resolved);
            fflush(stderr);
            return 0;
        }

        size_t want = (size_t)st.st_size;
        uint8_t *buf = malloc(want);
        if (!buf) {
            close(fd);
            fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", resolved);
            fflush(stderr);
            return 0;
        }

        size_t got = 0;
        bool ok = true;
        while (got < want) {
            ssize_t r = read(fd, buf + got, want - got);
            if (r > 0) {
                got += (size_t)r;
            } else if (r < 0 && errno == EINTR) {
                continue;
            } else {
                ok = false;
                break;
            }
        }
        close(fd);

        if (!ok || got != want) {
            free(buf);
            fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", resolved);
            fflush(stderr);
            return 0;
        }

        uint32_t registered = rv_register_materials_metallib(host, buf, got);
        free(buf);

        if (registered != 0) {
            os_unfair_lock_lock(&g_hot_lock);
            g_hot_materials_ready = 1u;
            os_unfair_lock_unlock(&g_hot_lock);
            fprintf(stderr, "[ravine-hot] materials_confirmed path=%s\n", resolved);
            fflush(stderr);
            return 1u;
        }
        fprintf(stderr, "[ravine-hot] materials_failed path=%s\n", resolved);
        fflush(stderr);
        return 0u;
    }
}

// MARK: BUI1 handoff state buffer

uint64_t ravine_mac_hot_handoff_len(void) {
    @autoreleasepool {
        maybe_load_disk_handoff();
        os_unfair_lock_lock(&g_hot_lock);
        uint64_t len = (uint64_t)g_handoff_len;
        os_unfair_lock_unlock(&g_hot_lock);
        return len;
    }
}

uint64_t ravine_mac_hot_take_handoff(uint8_t *out, size_t cap) {
    @autoreleasepool {
        maybe_load_disk_handoff();
        if (!out || cap == 0) return 0;

        os_unfair_lock_lock(&g_hot_lock);
        if (!g_handoff_buf || g_handoff_len == 0 || cap < g_handoff_len) {
            os_unfair_lock_unlock(&g_hot_lock);
            return 0;
        }
        size_t len = g_handoff_len;
        memcpy(out, g_handoff_buf, len);
        free(g_handoff_buf);
        g_handoff_buf = NULL;
        g_handoff_len = 0;
        os_unfair_lock_unlock(&g_hot_lock);
        return (uint64_t)len;
    }
}

uint32_t ravine_mac_hot_put_handoff(const uint8_t *data, size_t len) {
    @autoreleasepool {
        if (len > RAVINE_HOT_MAX_HANDOFF_BYTES) return 0;
        if (len > 0 && !data) return 0;

        uint8_t *copy = NULL;
        if (len > 0) {
            copy = malloc(len);
            if (!copy) return 0;
            memcpy(copy, data, len);
        }

        char checkpoint_path[PATH_MAX];
        os_unfair_lock_lock(&g_hot_lock);
        strlcpy(checkpoint_path, g_active_checkpoint, sizeof checkpoint_path);
        os_unfair_lock_unlock(&g_hot_lock);

        if (len > 0) {
            const char *target = checkpoint_path[0] != '\0' ? checkpoint_path : getenv("RAVINE_HOT_STATE_FILE");
            if (target && target[0] != '\0') {
                if (!write_atomic_state_file(target, data, len)) {
                    free(copy);
                    fprintf(stderr, "ravine hot host: failed to checkpoint state to %s\n", target);
                    return 0u;
                }
            }
        }

        os_unfair_lock_lock(&g_hot_lock);
        free(g_handoff_buf);
        g_handoff_buf = copy;
        g_handoff_len = len;
        g_disk_handoff_checked = true;
        // Consume one-shot explicit checkpoint override only after persisting cleanly.
        if (checkpoint_path[0] != '\0' && strcmp(g_active_checkpoint, checkpoint_path) == 0) {
            g_active_checkpoint[0] = '\0';
        }
        os_unfair_lock_unlock(&g_hot_lock);
        return 1u;
    }
}

// MARK: Detached live windows

static void free_detached_locked(void) {
    for (uint32_t i = 0; i < g_detached_count; i++) {
        free(g_detached[i].morph);
        g_detached[i].morph = NULL;
        g_detached[i].morph_len = 0;
    }
    memset(g_detached, 0, sizeof g_detached);
    g_detached_count = 0;
}

void ravine_mac_hot_detached_clear(void) {
    os_unfair_lock_lock(&g_hot_lock);
    free_detached_locked();
    os_unfair_lock_unlock(&g_hot_lock);
}

uint32_t ravine_mac_hot_detached_put(
    uint32_t win_id, uint64_t handle, uint32_t visible, float width, float height, uint32_t focused,
    const uint8_t *morph, size_t morph_len) {
    @autoreleasepool {
        if (handle == 0) return 0;
        if (morph_len > RAVINE_HOT_MAX_MORPH_BYTES) return 0;
        if (morph_len > 0 && !morph) return 0;

        uint8_t *morph_copy = NULL;
        if (morph_len > 0) {
            morph_copy = malloc(morph_len);
            if (!morph_copy) return 0;
            memcpy(morph_copy, morph, morph_len);
        }

        float safe_w = (isfinite(width) && width >= 0.0f) ? width : 0.0f;
        float safe_h = (isfinite(height) && height >= 0.0f) ? height : 0.0f;

        os_unfair_lock_lock(&g_hot_lock);
        int32_t slot = -1;
        for (uint32_t i = 0; i < g_detached_count; i++) {
            if (g_detached[i].win_id == win_id) {
                slot = (int32_t)i;
                break;
            }
        }
        if (slot < 0) {
            if (g_detached_count >= RAVINE_HOT_MAX_DETACHED) {
                os_unfair_lock_unlock(&g_hot_lock);
                free(morph_copy);
                return 0;
            }
            slot = (int32_t)g_detached_count++;
        } else {
            free(g_detached[slot].morph);
        }
        g_detached[slot] = (HotDetachedWindow){
            .win_id = win_id,
            .handle = handle,
            .visible = visible ? 1u : 0u,
            .width = safe_w,
            .height = safe_h,
            .focused = focused ? 1u : 0u,
            .morph = morph_copy,
            .morph_len = morph_len,
        };
        os_unfair_lock_unlock(&g_hot_lock);
        return 1u;
    }
}

uint32_t ravine_mac_hot_detached_count(void) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t count = g_detached_count;
    os_unfair_lock_unlock(&g_hot_lock);
    return count;
}

uint32_t ravine_mac_hot_detached_win_id(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t v = idx < g_detached_count ? g_detached[idx].win_id : 0u;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

uint64_t ravine_mac_hot_detached_handle(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    uint64_t v = idx < g_detached_count ? g_detached[idx].handle : 0uLL;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

uint32_t ravine_mac_hot_detached_visible(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t v = idx < g_detached_count ? g_detached[idx].visible : 0u;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

float ravine_mac_hot_detached_width(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    float v = idx < g_detached_count ? g_detached[idx].width : 0.0f;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

float ravine_mac_hot_detached_height(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    float v = idx < g_detached_count ? g_detached[idx].height : 0.0f;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

uint32_t ravine_mac_hot_detached_focused(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    uint32_t v = idx < g_detached_count ? g_detached[idx].focused : 0u;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

uint64_t ravine_mac_hot_detached_morph_len(uint32_t idx) {
    os_unfair_lock_lock(&g_hot_lock);
    uint64_t v = idx < g_detached_count ? (uint64_t)g_detached[idx].morph_len : 0uLL;
    os_unfair_lock_unlock(&g_hot_lock);
    return v;
}

uint64_t ravine_mac_hot_detached_morph_copy(uint32_t idx, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!out || cap == 0) return 0;
        os_unfair_lock_lock(&g_hot_lock);
        if (idx >= g_detached_count || !g_detached[idx].morph || g_detached[idx].morph_len == 0
            || cap < g_detached[idx].morph_len) {
            os_unfair_lock_unlock(&g_hot_lock);
            return 0;
        }
        size_t len = g_detached[idx].morph_len;
        memcpy(out, g_detached[idx].morph, len);
        os_unfair_lock_unlock(&g_hot_lock);
        return (uint64_t)len;
    }
}

// MARK: Host reload loop

static void close_presenter_safety_net(void) {
    os_unfair_lock_lock(&g_hot_lock);
    uint64_t p = g_hot_presenter;
    g_hot_presenter = 0;
    os_unfair_lock_unlock(&g_hot_lock);

    if (p != 0) {
        (void)ravine_presenter_close(p, RAVINE_QUIT_DETACH, 2000u);
    }
}

static void set_fallback_toast(const char *msg) {
    size_t len = strlen(msg);
    if (len > RAVINE_HOT_MAX_TOAST_BYTES) {
        len = trim_utf8_bound((const uint8_t *)msg, RAVINE_HOT_MAX_TOAST_BYTES);
    }
    os_unfair_lock_lock(&g_hot_lock);
    memcpy(g_pending_toast, msg, len);
    g_pending_toast[len] = '\0';
    g_pending_toast_len = len;
    memcpy(g_active_toast, msg, len);
    g_active_toast[len] = '\0';
    g_active_toast_len = len;
    enqueue_cmd_locked(RAVINE_HOT_CMD_TOAST);
    os_unfair_lock_unlock(&g_hot_lock);
}

int32_t ravine_mac_hot_host_main(void) {
    typedef int32_t (*HotRunFn)(void);

    const char *initial_env = getenv("RAVINE_HOT_INITIAL_DYLIB");
    char current_path[PATH_MAX];
    if (!validate_gen_artifact_path(initial_env, ".dylib", current_path)) {
        fprintf(stderr, "ravine hot host: invalid or missing RAVINE_HOT_INITIAL_DYLIB (%s)\n",
            initial_env ? initial_env : "<unset>");
        close_presenter_safety_net();
        return 1;
    }

    (void)ensure_ctl_fd_open();
    bool do_dlclose = env_is_one("RAVINE_HOT_DLCLOSE");

    void *active_img = NULL;
    HotRunFn active_fn = NULL;
    uint64_t loaded_gen_seq = 0;
    uint64_t active_gen = 0;
    char active_path[PATH_MAX];
    active_path[0] = '\0';
    char last_failed_path[PATH_MAX];
    last_failed_path[0] = '\0';
    bool skip_dlopen = false;
    bool last_attempt_missing = false;

    int32_t exit_code = 1;
    for (;;) {
        if (!skip_dlopen) {
            void *next_img = NULL;
            HotRunFn next_fn = NULL;

            @autoreleasepool {
                char rechecked[PATH_MAX];
                if (!validate_gen_artifact_path(current_path, ".dylib", rechecked)
                    || strcmp(rechecked, current_path) != 0) {
                    fprintf(stderr, "ravine hot host: rejected dylib before dlopen: %s\n", current_path);
                } else {
                    next_img = dlopen(current_path, RTLD_NOW | RTLD_LOCAL);
                    if (!next_img) {
                        fprintf(stderr, "ravine hot host: dlopen failed for %s: %s\n",
                            current_path, dlerror() ?: "unknown error");
                    } else {
                        next_fn = (HotRunFn)dlsym(next_img, "ravine_mac_hot_run");
                        if (!next_fn) {
                            fprintf(stderr, "ravine hot host: dlsym(ravine_mac_hot_run) failed for %s: %s\n",
                                current_path, dlerror() ?: "missing symbol");
                            dlclose(next_img);
                            next_img = NULL;
                        }
                    }
                }
            }

            if (next_fn) {
                bool was_swap = (active_fn != NULL);
                loaded_gen_seq++;
                uint64_t next_gen = parse_gen_number(current_path, loaded_gen_seq);
                if (active_img && active_img != next_img) {
                    if (do_dlclose) (void)dlclose(active_img);
                    if (active_path[0] != '\0' && strcmp(active_path, current_path) != 0) {
                        unlink_if_in_gen_dir(active_path);
                    }
                }
                active_img = next_img;
                active_fn = next_fn;
                active_gen = next_gen;
                strlcpy(active_path, current_path, sizeof active_path);
                os_unfair_lock_lock(&g_hot_lock);
                strlcpy(g_loaded_dylib, active_path, sizeof g_loaded_dylib);
                g_active_gen = active_gen > UINT32_MAX ? UINT32_MAX : (uint32_t)active_gen;
                os_unfair_lock_unlock(&g_hot_lock);
                last_failed_path[0] = '\0';
                last_attempt_missing = false;
                if (was_swap) {
                    fprintf(stderr, "[ravine-hot] swap_confirmed gen=%llu path=%s\n",
                        (unsigned long long)active_gen, active_path);
                } else {
                    fprintf(stderr, "[ravine-hot] started gen=%llu path=%s\n",
                        (unsigned long long)active_gen, active_path);
                }
                fflush(stderr);
            } else if (active_fn && strcmp(current_path, last_failed_path) != 0) {
                // `active_img` is only `dlclose`d after a replacement loads, so fallback works
                // regardless of `RAVINE_HOT_DLCLOSE` and across distinct consecutive bad builds.
                strlcpy(last_failed_path, current_path, sizeof last_failed_path);
                last_attempt_missing = false;
                set_fallback_toast("Hot reload failed to load dylib; restored previous generation");
                fprintf(stderr, "[ravine-hot] swap_failed path=%s fallback_gen=%llu\n",
                    current_path, (unsigned long long)active_gen);
                fprintf(stderr, "ravine hot host: falling back to previous generation %s\n", active_path);
                fflush(stderr);
            } else {
                exit_code = 1;
                break;
            }
        }
        skip_dlopen = false;

        int32_t rc = -1;
        @autoreleasepool {
            rc = active_fn();
        }

        if (rc == RAVINE_HOT_EXIT_RELOAD) {
            char pending_raw[PATH_MAX];
            char skipped_raw[PATH_MAX];
            skipped_raw[0] = '\0';
            os_unfair_lock_lock(&g_hot_lock);
            // Prefer g_pending_dylib (newest coalesced generation) over g_active_dylib so an
            // already-drained newer build is loaded directly and no stale RELOAD stays queued.
            const char *src = g_pending_dylib[0] != '\0' ? g_pending_dylib : g_active_dylib;
            strlcpy(pending_raw, src, sizeof pending_raw);
            if (g_active_dylib[0] != '\0' && strcmp(g_active_dylib, pending_raw) != 0) {
                strlcpy(skipped_raw, g_active_dylib, sizeof skipped_raw);
            }
            g_active_dylib[0] = '\0';
            g_pending_dylib[0] = '\0';
            remove_cmd_locked(RAVINE_HOT_CMD_RELOAD);
            os_unfair_lock_unlock(&g_hot_lock);

            char validated_next[PATH_MAX];
            if (!validate_gen_artifact_path(pending_raw, ".dylib", validated_next)) {
                fprintf(stderr, "ravine hot host: reload requested with invalid or missing dylib (%s)\n",
                    pending_raw[0] != '\0' ? pending_raw : "<empty>");
                if (active_fn && !last_attempt_missing) {
                    last_attempt_missing = true;
                    skip_dlopen = true;
                    set_fallback_toast("Hot reload dylib missing or invalid; restored previous generation");
                    fprintf(stderr, "[ravine-hot] swap_failed path=%s fallback_gen=%llu\n",
                        pending_raw[0] != '\0' ? pending_raw : "<empty>", (unsigned long long)active_gen);
                    fprintf(stderr, "ravine hot host: falling back to previous generation %s\n", active_path);
                    fflush(stderr);
                    continue;
                }
                exit_code = 1;
                break;
            }
            if (skipped_raw[0] != '\0' && strcmp(skipped_raw, active_path) != 0 && strcmp(skipped_raw, validated_next) != 0) {
                unlink_if_in_gen_dir(skipped_raw);
            }
            if (last_failed_path[0] != '\0' && strcmp(validated_next, last_failed_path) == 0) {
                fprintf(stderr, "ravine hot host: aborting repeated fallback on %s\n", validated_next);
                exit_code = 1;
                break;
            }
            last_attempt_missing = false;
            strlcpy(current_path, validated_next, sizeof current_path);
            continue;
        }

        if (rc == RAVINE_HOT_EXIT_QUIT) {
            const char *state_file = getenv("RAVINE_HOT_STATE_FILE");
            if (state_file && state_file[0] == '/' && !has_dotdot_segment(state_file)) {
                struct stat st;
                if (lstat(state_file, &st) == 0 && S_ISREG(st.st_mode)) {
                    (void)unlink(state_file);
                }
            }
            exit_code = 0;
            break;
        }

        if (rc == RAVINE_HOT_EXIT_CHECKPOINT) {
            // Keep RAVINE_HOT_STATE_FILE on disk so the rebuilt host restores it.
            exit_code = 0;
            break;
        }

        fprintf(stderr, "ravine hot host: dylib exited unexpectedly with code %d\n", rc);
        exit_code = rc > 0 ? rc : 1;
        break;
    }

    if (do_dlclose && active_img) {
        (void)dlclose(active_img);
    }

    close_presenter_safety_net();

    os_unfair_lock_lock(&g_hot_lock);
    g_loaded_dylib[0] = '\0';
    if (g_ctl_fd >= 0) {
        close(g_ctl_fd);
        g_ctl_fd = -1;
    }
    free(g_handoff_buf);
    g_handoff_buf = NULL;
    g_handoff_len = 0;
    free_detached_locked();
    os_unfair_lock_unlock(&g_hot_lock);

    return exit_code;
}

void ravine_mac_hot_reset(void) {
    os_unfair_lock_lock(&g_hot_lock);
    if (g_ctl_fd >= 0) {
        close(g_ctl_fd);
        g_ctl_fd = -1;
    }
    g_ctl_init_attempted = false;
    g_line_len = 0;
    g_line_overflow = false;
    g_line_has_nul = false;
    g_cmd_order_len = 0;
    g_loaded_dylib[0] = '\0';
    g_pending_dylib[0] = '\0';
    g_active_dylib[0] = '\0';
    g_pending_materials[0] = '\0';
    g_active_materials[0] = '\0';
    g_pending_checkpoint[0] = '\0';
    g_active_checkpoint[0] = '\0';
    g_pending_toast[0] = '\0';
    g_pending_toast_len = 0;
    g_active_toast[0] = '\0';
    g_active_toast_len = 0;
    g_pending_query_count = 0;
    g_active_query[0] = '\0';
    g_frame_said = false;
    g_frame_gen = 0;
    g_active_gen = 0;
    g_hot_presenter = 0;
    g_hot_materials_ready = 0;
    free(g_handoff_buf);
    g_handoff_buf = NULL;
    g_handoff_len = 0;
    g_disk_handoff_checked = false;
    free_detached_locked();
    os_unfair_lock_unlock(&g_hot_lock);
}
