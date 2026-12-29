/*
 * preview_linux.c: Isolated out-of-process Linux preview helper launcher & proxy-lock protocol.
 *
 * Mirrors ui-blood/mac/preview_window.m on Linux using an out-of-process `ravine-preview-linux`
 * WebKitGTK 6.0 helper (so GTK4/GLib never collides with Blood's Wayland/X11+wgpu loop):
 *   - Strict validation of store UUID, proxy port, 64-hex key, and preview URL
 *   - Proxy credentials sent ONLY over a private O_CLOEXEC control pipe (never argv/env) and
 *     volatile-zeroed immediately after write
 *   - WebKitNetworkSession HTTP CONNECT proxy with failover disabled (`WEBKIT_NETWORK_PROXY_MODE_CUSTOM`)
 *   - Exact WebKitUserContentFilterStore loopback rule list matching preview_window.m
 *   - `allowsLinkPreview` equivalent disabled (`disable_link_preview: true`), WebRTC stripped
 *     at document start, downloads/popups/media capture/DNS prefetch/Safe Browsing disabled
 *   - Per-computer partitioned storage under `<data_dir>/preview-stores/<UUID>` with safe
 *     no-symlink recursive sweep
 *   - Process-group isolation (`setpgid(0, 0)` + Linux `PR_SET_PDEATHSIG(SIGKILL)`) and clean
 *     group-kill teardown on close
 *   - One watcher thread per helper that makes the wake descriptor readable when the helper ends by
 *     itself, so that a loop asleep on it posts PREVIEW_CLOSED without waiting for another event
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

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__linux__)
#  include <sys/prctl.h>
#endif

extern char **environ;

enum {
    PREVIEW_MAX_OPEN = 32,
    PREVIEW_STOP_MS = 250,
    PREVIEW_KILL_DRAIN_MS = 250
};

/* What a helper's watcher thread and the main thread share. `quiet` and `holders` are read and written
 * under rv_linux_lock, and the one of the two that lets go of it last frees it. */
typedef struct {
    pid_t pid;
    /* Set by the main thread once it sees to the helper's end itself: no wake is wanted after that. */
    bool  quiet;
    int   holders;
} PreviewWatch;

typedef struct {
    bool          in_use;
    bool          closed_by_app;
    uint64_t      preview;
    uint64_t      computer;
    char          store[37];
    uint16_t      proxy_port;
    bool          has_key;
    uint8_t       key_digest[32];
    pid_t         pid;
    int           ctrl_fd;
    PreviewWatch *watch;
} LinuxPreview;

static LinuxPreview g_previews[PREVIEW_MAX_OPEN];

/* Exact WebRTC removal script from ui-blood/mac/preview_window.m. */
static const char WITHOUT_WEBRTC_JS[] =
    "(() => { const names = ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCIceTransport',"
    "  'RTCRtpSender', 'RTCRtpReceiver', 'RTCIceCandidate', 'RTCSessionDescription'];"
    "const strip = (w) => { if (w) for (const name of names) {"
    "  try { Object.defineProperty(w, name, { value: undefined, writable: false, configurable: false }); } catch (e) {} } };"
    "strip(window);"
    "for (const type of [window.HTMLIFrameElement, window.HTMLFrameElement, window.HTMLObjectElement]) {"
    "  if (type) for (const [prop, toWindow] of [['contentWindow', (v) => v], ['contentDocument', (v) => v && v.defaultView]]) {"
    "    const d = Object.getOwnPropertyDescriptor(type.prototype, prop); if (!d || !d.get) continue;"
    "    Object.defineProperty(type.prototype, prop, { configurable: false, enumerable: d.enumerable,"
    "      get() { const v = d.get.call(this); try { strip(toWindow(v)); } catch (e) {} return v; } }); } } })();";

const char *ravine_linux_preview_without_webrtc_js(size_t *out_len) {
    if (out_len) *out_len = sizeof(WITHOUT_WEBRTC_JS) - 1u;
    return WITHOUT_WEBRTC_JS;
}

/* --------------------------------------------------------------------------
 * Pure-C11 SHA-256 (FIPS 180-4) for RFC 9562 v8 preview dataStoreId
 * (exact parity with engine/src/appcore/validate.zig dataStoreId)
 * -------------------------------------------------------------------------- */

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t  data[64];
    size_t   datalen;
} Sha256Ctx;

static const uint32_t SHA256_K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static uint32_t rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
}

static void sha256_transform(Sha256Ctx *ctx, const uint8_t block[64]) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)block[i * 4] << 24)
             | ((uint32_t)block[i * 4 + 1] << 16)
             | ((uint32_t)block[i * 4 + 2] << 8)
             | ((uint32_t)block[i * 4 + 3]);
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t temp1 = h + S1 + ch + SHA256_K[i] + w[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t temp2 = S0 + maj;
        h = g; g = f; f = e; e = d + temp1;
        d = c; c = b; b = a; a = temp1 + temp2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(Sha256Ctx *ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
}

static void sha256_update(Sha256Ctx *ctx, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        ctx->data[ctx->datalen++] = data[i];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final(Sha256Ctx *ctx, uint8_t hash[32]) {
    size_t i = ctx->datalen;
    ctx->bitlen += (uint64_t)ctx->datalen * 8ULL;
    ctx->data[i++] = 0x80u;
    if (i > 56) {
        while (i < 64) ctx->data[i++] = 0;
        sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0;
    for (int j = 7; j >= 0; j--) {
        ctx->data[56 + (7 - j)] = (uint8_t)((ctx->bitlen >> (j * 8)) & 0xFFu);
    }
    sha256_transform(ctx, ctx->data);
    for (int j = 0; j < 8; j++) {
        hash[j * 4]     = (uint8_t)((ctx->state[j] >> 24) & 0xFFu);
        hash[j * 4 + 1] = (uint8_t)((ctx->state[j] >> 16) & 0xFFu);
        hash[j * 4 + 2] = (uint8_t)((ctx->state[j] >> 8) & 0xFFu);
        hash[j * 4 + 3] = (uint8_t)(ctx->state[j] & 0xFFu);
    }
}

uint64_t ravine_linux_preview_store(
    const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap) {
    if (!out || cap < 36u) return 0;
    if (history_len > 0 && !history) return 0;

    static const uint8_t prefix[] = "ravine.preview";
    uint8_t zero = 0;
    char comp_str[32];
    int clen = snprintf(comp_str, sizeof comp_str, "%llu", (unsigned long long)computer);
    if (clen <= 0 || (size_t)clen >= sizeof comp_str) return 0;

    Sha256Ctx ctx;
    sha256_init(&ctx);
    sha256_update(&ctx, prefix, sizeof(prefix) - 1u);
    sha256_update(&ctx, &zero, 1);
    if (history_len > 0) sha256_update(&ctx, history, history_len);
    sha256_update(&ctx, &zero, 1);
    sha256_update(&ctx, (const uint8_t *)comp_str, (size_t)clen);

    uint8_t id[32];
    sha256_final(&ctx, id);
    id[6] = (uint8_t)((id[6] & 0x0Fu) | 0x80u); /* RFC 9562 version 8 */
    id[8] = (uint8_t)((id[8] & 0x3Fu) | 0x80u); /* RFC 9562 variant */

    char uuid[37];
    int n = snprintf(
        uuid, sizeof uuid,
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7],
        id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]);
    if (n != 36) return 0;
    memcpy(out, uuid, 36);
    return 36;
}

/* --------------------------------------------------------------------------
 * WebKitUserContentFilterStore loopback rule list generator
 * -------------------------------------------------------------------------- */

static bool append_rule(char *out, size_t cap, size_t *pos, bool *first, const char *filter, const char *action) {
    bool ok = true;
    if (!*first) ok = rv_linux_json_append_raw(out, cap, pos, ",");
    *first = false;
    return ok
        && rv_linux_json_append_raw(out, cap, pos, "{\"trigger\":{\"url-filter\":")
        && rv_linux_json_append_str(out, cap, pos, filter, strlen(filter))
        && rv_linux_json_append_raw(out, cap, pos, "},\"action\":{\"type\":")
        && rv_linux_json_append_str(out, cap, pos, action, strlen(action))
        && rv_linux_json_append_raw(out, cap, pos, "}}");
}

/* Generates the exact WebKit content-blocker JSON rule list matching preview_window.m:
 * blocks all loopback/local hosts, permits only the computer's open forwards, and blocks
 * userinfo (@) last so no allow rule can bypass userinfo blocking. */
size_t ravine_linux_preview_content_rules(
    uint64_t computer, const uint32_t *ports, size_t port_count, char *out, size_t cap) {
    if (!out || cap < 3) return 0;
    size_t pos = 0;
    out[0] = '\0';
    bool first = true;
    bool ok = rv_linux_json_append_raw(out, cap, &pos, "[");

    static const char *const LOCAL_BLOCKS[] = {
        "^[^:]+://[^/:]*localhost\\.*[:/]",
        "^[^:]+://[^/:]*\\.local\\.*[:/]",
        "^[^:]+://127\\.",
        "^[^:]+://169\\.254\\.",
        "^[^:]+://0\\.0\\.0\\.0[:/]",
        "^[^:]+://\\["
    };
    for (size_t i = 0; ok && i < sizeof LOCAL_BLOCKS / sizeof *LOCAL_BLOCKS; i++) {
        ok = append_rule(out, cap, &pos, &first, LOCAL_BLOCKS[i], "block");
    }

    if (ports) {
        for (size_t i = 0; ok && i < port_count; i++) {
            unsigned guest = (ports[i] >> 16) & 0xFFFFu;
            unsigned host_port = ports[i] & 0xFFFFu;
            if (guest == 0u || host_port == 0u) continue;
            char filter[160];
            snprintf(filter, sizeof filter, "^[^:]+://%u\\.c%llu\\.localhost\\.?:%u[/?#]",
                     guest, (unsigned long long)computer, host_port);
            ok = append_rule(out, cap, &pos, &first, filter, "ignore-previous-rules");
            if (ok && host_port == 80u) {
                snprintf(filter, sizeof filter, "^http://%u\\.c%llu\\.localhost\\.?[/?#]",
                         guest, (unsigned long long)computer);
                ok = append_rule(out, cap, &pos, &first, filter, "ignore-previous-rules");
                if (ok) {
                    snprintf(filter, sizeof filter, "^ws://%u\\.c%llu\\.localhost\\.?[/?#]",
                             guest, (unsigned long long)computer);
                    ok = append_rule(out, cap, &pos, &first, filter, "ignore-previous-rules");
                }
            } else if (ok && host_port == 443u) {
                snprintf(filter, sizeof filter, "^https://%u\\.c%llu\\.localhost\\.?[/?#]",
                         guest, (unsigned long long)computer);
                ok = append_rule(out, cap, &pos, &first, filter, "ignore-previous-rules");
                if (ok) {
                    snprintf(filter, sizeof filter, "^wss://%u\\.c%llu\\.localhost\\.?[/?#]",
                             guest, (unsigned long long)computer);
                    ok = append_rule(out, cap, &pos, &first, filter, "ignore-previous-rules");
                }
            }
        }
    }

    ok = ok && append_rule(out, cap, &pos, &first, "^[^:]+://[^/?#]*@", "block");
    ok = ok && rv_linux_json_append_raw(out, cap, &pos, "]");
    return ok ? pos : 0;
}

/* --------------------------------------------------------------------------
 * Input validation & storage directory helpers
 * -------------------------------------------------------------------------- */

static bool is_hex_digit(uint8_t c, bool lower_only) {
    if (c >= '0' && c <= '9') return true;
    if (c >= 'a' && c <= 'f') return true;
    if (!lower_only && c >= 'A' && c <= 'F') return true;
    return false;
}

static bool is_valid_uuid(const uint8_t *s, size_t len) {
    if (!s || len != 36u) return false;
    for (size_t i = 0; i < 36u; i++) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (s[i] != '-') return false;
        } else if (!is_hex_digit(s[i], false)) {
            return false;
        }
    }
    return true;
}

static bool is_valid_key(const uint8_t *key, size_t len) {
    if (len == 0) return true;
    if (len != 64u || !key) return false;
    for (size_t i = 0; i < len; i++) {
        if (!is_hex_digit(key[i], true)) return false;
    }
    return true;
}

static uint8_t ascii_lower_u8(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + ('a' - 'A')) : c;
}

static bool ascii_ieq_bytes(const uint8_t *a, size_t alen, const char *b) {
    size_t blen = strlen(b);
    if (alen != blen) return false;
    for (size_t i = 0; i < alen; i++) {
        if (ascii_lower_u8(a[i]) != ascii_lower_u8((uint8_t)b[i])) return false;
    }
    return true;
}

static bool parse_u16_decimal(const uint8_t *s, size_t len, uint16_t *out) {
    if (!s || len == 0 || len > 5u) return false;
    uint32_t acc = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return false;
        acc = acc * 10u + (uint32_t)(s[i] - '0');
    }
    if (acc > 65535u) return false;
    *out = (uint16_t)acc;
    return true;
}

/* Exact port of engine/src/appcore/validate.zig Web.of + Address.of + visible-ASCII check. */
static bool parse_preview_address(
    const uint8_t *url, size_t len, uint64_t computer,
    uint16_t *out_guest, uint16_t *out_host_port) {
    if (!url || len < 8u || len > 4096u) return false;
    for (size_t i = 0; i < len; i++) {
        if (url[i] < 0x21u || url[i] > 0x7Eu) return false;
    }

    bool tls = (len >= 8u && ascii_ieq_bytes(url, 8u, "https://"));
    bool plain = (!tls && len >= 7u && ascii_ieq_bytes(url, 7u, "http://"));
    if (!tls && !plain) return false;

    size_t off = tls ? 8u : 7u;
    size_t auth_end = off;
    while (auth_end < len && url[auth_end] != '/' && url[auth_end] != '?' && url[auth_end] != '#') {
        if (url[auth_end] == '\\' || url[auth_end] == '@') return false;
        auth_end++;
    }
    const uint8_t *auth = url + off;
    size_t auth_len = auth_end - off;
    if (auth_len == 0) return false;

    const uint8_t *colon = memchr(auth, ':', auth_len);
    const uint8_t *host = auth;
    size_t host_len = colon ? (size_t)(colon - auth) : auth_len;
    uint16_t host_port = tls ? 443u : 80u;
    if (colon) {
        const uint8_t *port_s = colon + 1;
        size_t port_len = (size_t)((auth + auth_len) - port_s);
        if (port_len > 0) {
            if (!parse_u16_decimal(port_s, port_len, &host_port)) return false;
        }
    }
    if (host_port == 0u || host_len == 0u) return false;

    /* withoutRoot: strip at most one trailing dot. */
    if (host[host_len - 1u] == '.') host_len--;
    if (host_len == 0u) return false;

    const uint8_t *dot = memchr(host, '.', host_len);
    if (!dot) return false;
    const uint8_t *guest_s = host;
    size_t guest_len = (size_t)(dot - host);
    const uint8_t *rest = dot + 1;
    size_t rest_len = (size_t)((host + host_len) - rest);

    char want_suffix[48];
    int wn = snprintf(want_suffix, sizeof want_suffix, "c%llu.localhost", (unsigned long long)computer);
    if (wn <= 0 || (size_t)wn >= sizeof want_suffix) return false;
    if (!ascii_ieq_bytes(rest, rest_len, want_suffix)) return false;
    if (guest_len == 0u || guest_s[0] == '0') return false;

    uint16_t guest_port = 0;
    if (!parse_u16_decimal(guest_s, guest_len, &guest_port) || guest_port == 0u) return false;

    *out_guest = guest_port;
    *out_host_port = host_port;
    return true;
}

static bool url_allowed_for_ports(
    const uint8_t *url, size_t len, uint64_t computer,
    const uint32_t *ports, size_t port_count) {
    if (!ports || port_count == 0u) return false;
    uint16_t guest = 0, host_port = 0;
    if (!parse_preview_address(url, len, computer, &guest, &host_port)) return false;
    for (size_t i = 0; i < port_count; i++) {
        uint16_t g = (uint16_t)((ports[i] >> 16) & 0xFFFFu);
        uint16_t h = (uint16_t)(ports[i] & 0xFFFFu);
        if (g == 0u || h == 0u) continue;
        if (g == guest && h == host_port) return true;
    }
    return false;
}

static void normalize_uuid_lower(const uint8_t *in, char out[37]) {
    for (size_t i = 0; i < 36u; i++) {
        out[i] = (char)ascii_lower_u8(in[i]);
    }
    out[36] = '\0';
}

static bool preview_stores_root(char *out, size_t cap) {
    char data[PATH_MAX];
    if (rv_linux_resolve_data_dir(data, sizeof data) == 0) return false;
    int n = snprintf(out, cap, "%s/preview-stores", data);
    return n > 0 && (size_t)n < cap;
}

static bool ensure_dir_private(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof tmp) return false;
    memcpy(tmp, path, len + 1);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0700);
            *p = '/';
        }
    }
    if (mkdir(tmp, 0700) != 0 && errno != EEXIST) return false;
    struct stat st;
    if (lstat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    return st.st_uid == geteuid() && (st.st_mode & 0077) == 0;
}

/* --------------------------------------------------------------------------
 * Preview helper process management & control protocol
 * -------------------------------------------------------------------------- */

static LinuxPreview *find_preview(uint64_t preview) {
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (g_previews[i].in_use && g_previews[i].preview == preview) return &g_previews[i];
    }
    return NULL;
}

static LinuxPreview *alloc_preview(void) {
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (!g_previews[i].in_use) {
            memset(&g_previews[i], 0, sizeof g_previews[i]);
            g_previews[i].pid = -1;
            g_previews[i].ctrl_fd = -1;
            return &g_previews[i];
        }
    }
    return NULL;
}

static bool resolve_preview_helper(char *out, size_t cap) {
    const char *env = getenv("RAVINE_PREVIEW_BIN");
    if (env && env[0] != '\0') {
        if (access(env, X_OK) != 0) return false;
        int n = snprintf(out, cap, "%s", env);
        return n > 0 && (size_t)n < cap;
    }
    char prog[PATH_MAX];
    if (rv_linux_resolve_programs_dir(prog, sizeof prog) == 0) return false;
    int n = snprintf(out, cap, "%s/ravine-preview-linux", prog);
    if (n <= 0 || (size_t)n >= cap) return false;
    return access(out, X_OK) == 0;
}

/* Waits for a helper to end and leaves it unwaited for (WNOWAIT): its PID stays the main thread's to
 * wait for. Then it makes the wake descriptor readable, and the main thread finds the helper ended in
 * its next poll_event and posts PREVIEW_CLOSED. A loop asleep on the descriptor would otherwise not
 * learn that the person closed the window until another event woke it. */
static void *preview_exit_watcher(void *arg) {
    PreviewWatch *w = (PreviewWatch *)arg;
    sigset_t all;
    sigfillset(&all);
    (void)pthread_sigmask(SIG_BLOCK, &all, NULL);

    bool ended = false;
    for (;;) {
        siginfo_t info;
        memset(&info, 0, sizeof info);
        if (waitid(P_PID, (id_t)w->pid, &info, WEXITED | WNOWAIT) == 0) {
            ended = (info.si_pid == w->pid);
            break;
        }
        /* ECHILD: the main thread waited for it first, and needs no wake. */
        if (errno != EINTR) break;
    }

    rv_linux_lock();
    if (ended && !w->quiet) rv_linux_wake_locked();
    bool last = (--w->holders == 0);
    rv_linux_unlock();
    if (last) free(w);
    return NULL;
}

/* Has a thread watch for the end of the helper in `p`. False when none could be started. */
static bool watch_preview_exit(LinuxPreview *p) {
    PreviewWatch *w = calloc(1, sizeof *w);
    if (!w) return false;
    w->pid = p->pid;
    w->holders = 2;
    if (rv_linux_start_detached(preview_exit_watcher, w) != 0) {
        free(w);
        return false;
    }
    p->watch = w;
    return true;
}

/* The main thread sees to the end of the helper in `p` from here on: its watcher writes no wake after
 * this returns, whenever it runs. */
static void release_preview_watch(LinuxPreview *p) {
    PreviewWatch *w = p->watch;
    if (!w) return;
    p->watch = NULL;
    rv_linux_lock();
    w->quiet = true;
    bool last = (--w->holders == 0);
    rv_linux_unlock();
    if (last) free(w);
}

static void stop_preview_slot(LinuxPreview *p, bool by_app) {
    if (!p || !p->in_use) return;
    p->closed_by_app = by_app;
    release_preview_watch(p);

    if (p->ctrl_fd >= 0) {
        static const char close_cmd[] = "{\"op\":\"close\"}\n";
        /* Non-blocking best-effort close notification: never block teardown on a stalled child. */
        (void)rv_linux_write_nosigpipe(p->ctrl_fd, (const uint8_t *)close_cmd, sizeof(close_cmd) - 1u);
        close(p->ctrl_fd);
        p->ctrl_fd = -1;
    }

    if (p->pid > 1) {
        pid_t pid = p->pid;
        bool leader_exited = false;
        bool child_lost = false;
        (void)kill(-pid, SIGTERM);
        uint64_t kill_at = rv_linux_awake_ms() + PREVIEW_STOP_MS;
        uint64_t kill_end = 0;
        for (;;) {
            if (!leader_exited) {
                siginfo_t si;
                memset(&si, 0, sizeof si);
                int wr = waitid(P_PID, (id_t)pid, &si, WEXITED | WNOHANG | WNOWAIT);
                if (wr == 0 && si.si_pid == pid) {
                    leader_exited = true;
                } else if (wr < 0 && errno == ECHILD) {
                    leader_exited = true;
                    child_lost = true;
                    break;
                }
            }
            if (leader_exited && !rv_linux_pgrp_has_live_members(pid, pid)) break;
            uint64_t now = rv_linux_awake_ms();
            if (now >= kill_at) {
                (void)kill(-pid, SIGKILL);
                if (!leader_exited) {
                    siginfo_t si;
                    memset(&si, 0, sizeof si);
                    int wr = waitid(P_PID, (id_t)pid, &si, WEXITED | WNOHANG | WNOWAIT);
                    if (wr == 0 && si.si_pid == pid) {
                        leader_exited = true;
                    } else if (wr < 0 && errno == ECHILD) {
                        leader_exited = true;
                        child_lost = true;
                        break;
                    }
                }
                if (leader_exited && !rv_linux_pgrp_has_live_members(pid, pid)) break;
                if (kill_end == 0) kill_end = now + PREVIEW_KILL_DRAIN_MS;
                else if (now >= kill_end) break;
            }
            rv_linux_sleep_ms(15);
        }
        if (!child_lost) {
            if (!leader_exited) {
                (void)kill(-pid, SIGKILL);
                (void)kill(pid, SIGKILL);
            }
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        }
    }

    uint64_t closed_id = p->preview;
    rv_linux_secure_zero(p, sizeof *p);
    p->pid = -1;
    p->ctrl_fd = -1;
    if (!by_app) {
        (void)ravine_linux_push_event(RAVINE_LINUX_PREVIEW_CLOSED, closed_id);
    }
}

void rv_linux_preview_poll_exits(void) {
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        LinuxPreview *p = &g_previews[i];
        if (!p->in_use || p->pid <= 1) continue;
        siginfo_t si;
        memset(&si, 0, sizeof si);
        int wr = waitid(P_PID, (id_t)p->pid, &si, WEXITED | WNOHANG | WNOWAIT);
        bool exited = (wr == 0 && si.si_pid == p->pid);
        bool lost = (wr < 0 && errno == ECHILD);
        if (exited || lost) {
            uint64_t id = p->preview;
            bool by_app = p->closed_by_app;
            pid_t pid = p->pid;
            release_preview_watch(p);
            if (exited) {
                /* Hold leader as zombie (WNOWAIT) so PGID == pid cannot be reused while sweeping survivors. */
                uint64_t end_at = rv_linux_awake_ms() + PREVIEW_KILL_DRAIN_MS;
                while (rv_linux_pgrp_has_live_members(pid, pid)) {
                    (void)kill(-pid, SIGKILL);
                    if (rv_linux_awake_ms() >= end_at) break;
                    rv_linux_sleep_ms(10);
                }
                while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
            }
            if (p->ctrl_fd >= 0) close(p->ctrl_fd);
            rv_linux_secure_zero(p, sizeof *p);
            p->pid = -1;
            p->ctrl_fd = -1;
            if (!by_app) {
                (void)ravine_linux_push_event(RAVINE_LINUX_PREVIEW_CLOSED, id);
            }
        }
    }
}

size_t rv_linux_preview_active_count(void) {
    rv_linux_preview_poll_exits();
    size_t n = 0;
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (g_previews[i].in_use) n++;
    }
    return n;
}

size_t ravine_linux_preview_count(void) {
    return rv_linux_preview_active_count();
}

static bool append_ports_and_schemes(
    char *msg, size_t cap, size_t *pos, const uint32_t *ports, size_t port_count) {
    bool ok = rv_linux_json_append_raw(msg, cap, pos, ",\"ports\":[");
    bool first = true;
    if (ports) {
        for (size_t i = 0; ok && i < port_count; i++) {
            unsigned guest = (ports[i] >> 16) & 0xFFFFu;
            unsigned host_port = ports[i] & 0xFFFFu;
            if (guest == 0u || host_port == 0u) continue;
            if (!first) ok = rv_linux_json_append_raw(msg, cap, pos, ",");
            first = false;
            char pair[32];
            snprintf(pair, sizeof pair, "[%u,%u]", guest, host_port);
            ok = ok && rv_linux_json_append_raw(msg, cap, pos, pair);
        }
    }
    return ok && rv_linux_json_append_raw(
        msg, cap, pos, "],\"subframe_schemes\":[\"http\",\"https\",\"about\",\"data\",\"blob\"]");
}

static bool send_open_or_nav_cmd(
    int ctrl_fd, const char *op, uint64_t preview, uint64_t computer,
    const char *store_uuid, const char *storage_dir,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len) {
    /* Control message buffer is volatile-zeroed before return because it carries the proxy key. */
    size_t cap = 32768;
    char *msg = calloc(1, cap);
    if (!msg) return false;
    char *rules = calloc(1, 16384);
    if (!rules) {
        free(msg);
        return false;
    }

    size_t rlen = ravine_linux_preview_content_rules(computer, ports, port_count, rules, 16384);
    size_t pos = 0;
    char num[128];
    bool ok = (rlen > 0)
           && rv_linux_json_append_raw(msg, cap, &pos, "{\"op\":")
           && rv_linux_json_append_str(msg, cap, &pos, op, strlen(op));

    if (ok && strcmp(op, "open") == 0) {
        snprintf(num, sizeof num, ",\"protocol\":1,\"preview\":%llu,\"computer\":%llu,\"store\":",
                 (unsigned long long)preview, (unsigned long long)computer);
        ok = rv_linux_json_append_raw(msg, cap, &pos, num)
          && rv_linux_json_append_str(msg, cap, &pos, store_uuid, strlen(store_uuid))
          && rv_linux_json_append_raw(msg, cap, &pos, ",\"storage_dir\":")
          && rv_linux_json_append_str(msg, cap, &pos, storage_dir, strlen(storage_dir))
          && rv_linux_json_append_raw(msg, cap, &pos, ",\"ephemeral\":false,\"proxy\":{\"mode\":\"http_connect_only\",\"host\":\"127.0.0.1\",\"port\":");
        if (ok) {
            snprintf(num, sizeof num, "%u", (unsigned)proxy_port);
            ok = rv_linux_json_append_raw(msg, cap, &pos, num)
              && rv_linux_json_append_raw(msg, cap, &pos, ",\"username\":\"ravine\",\"password\":");
            if (ok) {
                if (key_len == 64u) {
                    ok = rv_linux_json_append_str(msg, cap, &pos, (const char *)key, key_len);
                } else {
                    ok = rv_linux_json_append_raw(msg, cap, &pos, "\"none\"");
                }
            }
            ok = ok && rv_linux_json_append_raw(
                msg, cap, &pos,
                ",\"failover_allowed\":false},"
                "\"webkit_hardening\":{"
                "\"network_session_proxy\":\"WEBKIT_NETWORK_PROXY_MODE_CUSTOM\","
                "\"disable_webrtc\":true,"
                "\"disable_dns_prefetch\":true,"
                "\"disable_link_preview\":true,"
                "\"disable_js_open_windows\":true,"
                "\"disable_downloads\":true,"
                "\"disable_media_capture\":true,"
                "\"disable_safe_browsing\":true,"
                "\"inject_without_webrtc_script\":true}");
        }
    }

    ok = ok && rv_linux_json_append_raw(msg, cap, &pos, ",\"title\":")
            && rv_linux_json_append_str(msg, cap, &pos, (const char *)name, name_len)
            && rv_linux_json_append_raw(msg, cap, &pos, ",\"url\":")
            && rv_linux_json_append_str(msg, cap, &pos, (const char *)url, url_len)
            && append_ports_and_schemes(msg, cap, &pos, ports, port_count)
            && rv_linux_json_append_raw(msg, cap, &pos, ",\"content_rules\":")
            && rv_linux_json_append_raw(msg, cap, &pos, rules)
            && rv_linux_json_append_raw(msg, cap, &pos, "}\n");

    if (ok) {
        ok = rv_linux_write_nosigpipe_timed(ctrl_fd, (const uint8_t *)msg, pos, 100);
    }

    rv_linux_secure_zero(msg, cap);
    free(rules);
    free(msg);
    return ok;
}

static void hash_preview_key(const uint8_t *key, size_t key_len, bool *has_key, uint8_t out[32]) {
    memset(out, 0, 32);
    *has_key = (key_len > 0 && key != NULL);
    if (!*has_key) return;
    Sha256Ctx ctx;
    sha256_init(&ctx);
    sha256_update(&ctx, key, key_len);
    sha256_final(&ctx, out);
}

static bool preview_key_matches(const LinuxPreview *it, bool has_key, const uint8_t digest[32]) {
    if (it->has_key != has_key) return false;
    if (!has_key) return true;
    uint8_t diff = 0;
    for (size_t i = 0; i < 32; i++) diff |= (uint8_t)(it->key_digest[i] ^ digest[i]);
    return diff == 0;
}

uint32_t ravine_linux_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len) {
    rv_linux_preview_poll_exits();

    if (proxy_port == 0 || (!name && name_len > 0) || !is_valid_uuid(store, store_len) ||
        !is_valid_key(key, key_len) ||
        !url_allowed_for_ports(url, url_len, computer, ports, port_count)) {
        return 0;
    }

    char uuid[37];
    normalize_uuid_lower(store, uuid);

    bool has_key = false;
    uint8_t key_digest[32];
    hash_preview_key(key, key_len, &has_key, key_digest);

    LinuxPreview *it = find_preview(preview);
    if (it) {
        bool ok_reuse = it->computer == computer && strcmp(it->store, uuid) == 0
            && it->proxy_port == proxy_port && preview_key_matches(it, has_key, key_digest);
        rv_linux_secure_zero(key_digest, sizeof key_digest);
        if (!ok_reuse) {
            return 0;
        }
        if (!send_open_or_nav_cmd(
                it->ctrl_fd, "navigate", preview, it->computer, it->store, "",
                proxy_port, NULL, 0, ports, port_count, name, name_len, url, url_len)) {
            stop_preview_slot(it, false);
            return 0u;
        }
        return 1u;
    }

    /* Close any prior preview for the same computer store (reopened with a rotated proxy key). */
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (g_previews[i].in_use && strcmp(g_previews[i].store, uuid) == 0) {
            stop_preview_slot(&g_previews[i], true);
        }
    }

    char helper[PATH_MAX];
    if (!resolve_preview_helper(helper, sizeof helper)) return 0;

    char root[PATH_MAX], storage_dir[PATH_MAX];
    if (!preview_stores_root(root, sizeof root)) return 0;
    int sn = snprintf(storage_dir, sizeof storage_dir, "%s/%s", root, uuid);
    if (sn <= 0 || (size_t)sn >= sizeof storage_dir) return 0;
    if (!ensure_dir_private(storage_dir)) return 0;

    LinuxPreview *slot = alloc_preview();
    if (!slot) return 0;

    int ctrl_pipe[2] = { -1, -1 };
    int exec_pipe[2] = { -1, -1 };
    if (rv_linux_pipe_cloexec(ctrl_pipe) != 0 || rv_linux_pipe_cloexec(exec_pipe) != 0) {
        if (ctrl_pipe[0] >= 0) close(ctrl_pipe[0]);
        if (ctrl_pipe[1] >= 0) close(ctrl_pipe[1]);
        if (exec_pipe[0] >= 0) close(exec_pipe[0]);
        if (exec_pipe[1] >= 0) close(exec_pipe[1]);
        return 0;
    }

    pid_t parent_pid = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(ctrl_pipe[0]); close(ctrl_pipe[1]);
        close(exec_pipe[0]); close(exec_pipe[1]);
        return 0;
    }

    if (pid == 0) {
        if (setpgid(0, 0) != 0) {
            int err = errno;
            ssize_t wr = write(exec_pipe[1], &err, sizeof err);
            (void)wr;
            close(exec_pipe[1]);
            _exit(127);
        }
#if defined(__linux__) && defined(PR_SET_PDEATHSIG)
        (void)prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent_pid) _exit(127);
#else
        (void)parent_pid;
#endif
        close(ctrl_pipe[1]);
        close(exec_pipe[0]);
        if (dup2(ctrl_pipe[0], STDIN_FILENO) < 0) {
            int err = errno;
            ssize_t wr = write(exec_pipe[1], &err, sizeof err);
            (void)wr;
            close(exec_pipe[1]);
            _exit(127);
        }
        (void)fcntl(STDIN_FILENO, F_SETFD, 0);
        if (ctrl_pipe[0] > STDERR_FILENO) close(ctrl_pipe[0]);
        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        (void)sigprocmask(SIG_SETMASK, &empty_mask, NULL);
        signal(SIGUSR1, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        char *argv[3];
        argv[0] = helper;
        argv[1] = (char *)"--proxy-lock-stdio";
        argv[2] = NULL;
        execve(helper, argv, environ);
        int err = errno;
        ssize_t wr = write(exec_pipe[1], &err, sizeof err);
        (void)wr;
        close(exec_pipe[1]);
        _exit(127);
    }

    /* exec_pipe handshake guarantees child's setpgid(0, 0) + execve complete before -pid is signaled. */
    close(ctrl_pipe[0]);
    close(exec_pipe[1]);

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
        close(ctrl_pipe[1]);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        return 0;
    }

    int cflags = fcntl(ctrl_pipe[1], F_GETFL);
    if (cflags >= 0) {
        (void)fcntl(ctrl_pipe[1], F_SETFL, cflags | O_NONBLOCK);
    }

    slot->in_use = true;
    slot->closed_by_app = false;
    slot->preview = preview;
    slot->computer = computer;
    memcpy(slot->store, uuid, sizeof slot->store);
    slot->proxy_port = proxy_port;
    slot->has_key = has_key;
    memcpy(slot->key_digest, key_digest, sizeof slot->key_digest);
    rv_linux_secure_zero(key_digest, sizeof key_digest);
    slot->pid = pid;
    slot->ctrl_fd = ctrl_pipe[1];

    /* A helper whose end would wake nobody is not kept, and is sent no proxy key. */
    if (!watch_preview_exit(slot)) {
        stop_preview_slot(slot, true);
        return 0;
    }

    if (!send_open_or_nav_cmd(
            slot->ctrl_fd, "open", preview, computer, uuid, storage_dir,
            proxy_port, key, key_len, ports, port_count, name, name_len, url, url_len)) {
        stop_preview_slot(slot, true);
        return 0;
    }
    return 1;
}

void ravine_linux_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count) {
    rv_linux_preview_poll_exits();
    LinuxPreview *p = find_preview(preview);
    if (!p || p->ctrl_fd < 0) return;

    char *rules = calloc(1, 16384);
    char *msg = calloc(1, 20480);
    bool ok = false;
    if (rules && msg) {
        size_t rlen = ravine_linux_preview_content_rules(p->computer, ports, port_count, rules, 16384);
        size_t pos = 0;
        if (rlen > 0 &&
            rv_linux_json_append_raw(msg, 20480, &pos, "{\"op\":\"allow\"") &&
            append_ports_and_schemes(msg, 20480, &pos, ports, port_count) &&
            rv_linux_json_append_raw(msg, 20480, &pos, ",\"content_rules\":") &&
            rv_linux_json_append_raw(msg, 20480, &pos, rules) &&
            rv_linux_json_append_raw(msg, 20480, &pos, "}\n")) {
            ok = rv_linux_write_nosigpipe_timed(p->ctrl_fd, (const uint8_t *)msg, pos, 100);
        }
    }
    free(rules);
    free(msg);
    if (!ok) {
        stop_preview_slot(p, false);
    }
}

void ravine_linux_preview_close(uint64_t preview) {
    LinuxPreview *p = find_preview(preview);
    if (p) stop_preview_slot(p, true);
}

void ravine_linux_preview_close_all(void) {
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (g_previews[i].in_use) {
            stop_preview_slot(&g_previews[i], true);
        }
    }
}

static bool keep_list_contains(const uint8_t *stores, size_t stores_len, const char *uuid) {
    if (!stores || stores_len == 0) return false;
    size_t pos = 0;
    while (pos < stores_len) {
        size_t start = pos;
        while (pos < stores_len && stores[pos] != '\n') pos++;
        size_t len = pos - start;
        if (len > 0 && stores[start + len - 1] == '\r') len--;
        if (len == 36u) {
            bool match = true;
            for (size_t i = 0; i < 36u; i++) {
                if (ascii_lower_u8(stores[start + i]) != ascii_lower_u8((uint8_t)uuid[i])) {
                    match = false;
                    break;
                }
            }
            if (match) return true;
        }
        if (pos < stores_len) pos++;
    }
    return false;
}

static bool is_store_active(const char *uuid) {
    for (size_t i = 0; i < PREVIEW_MAX_OPEN; i++) {
        if (!g_previews[i].in_use) continue;
        if (ascii_ieq_bytes((const uint8_t *)uuid, strlen(uuid), g_previews[i].store)) {
            return true;
        }
    }
    return false;
}

/* Descriptor-pinned recursive removal: never follows symlinks and eliminates path TOCTOU races. */
static bool remove_tree_at(int parent_fd, const char *name, int depth) {
    if (depth > 128) return false;
    int sub_fd = openat(parent_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (sub_fd < 0) {
        if (depth > 0 && (errno == ENOTDIR || errno == ELOOP)) {
            return unlinkat(parent_fd, name, 0) == 0 || errno == ENOENT;
        }
        return errno == ENOENT;
    }
    DIR *d = fdopendir(sub_fd);
    if (!d) {
        close(sub_fd);
        return false;
    }
    bool ok = true;
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (!remove_tree_at(dirfd(d), ent->d_name, depth + 1)) ok = false;
    }
    closedir(d);
    if (unlinkat(parent_fd, name, AT_REMOVEDIR) != 0 && errno != ENOENT) ok = false;
    return ok;
}

void ravine_linux_preview_sweep(const uint8_t *stores, size_t stores_len) {
    rv_linux_preview_poll_exits();

    char root[PATH_MAX];
    if (!preview_stores_root(root, sizeof root)) return;
    int root_fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root_fd < 0) return;

    DIR *d = fdopendir(root_fd);
    if (!d) {
        close(root_fd);
        return;
    }
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        size_t nlen = strlen(ent->d_name);
        if (!is_valid_uuid((const uint8_t *)ent->d_name, nlen)) continue;
        if (is_store_active(ent->d_name)) continue;
        if (keep_list_contains(stores, stores_len, ent->d_name)) continue;
        (void)remove_tree_at(dirfd(d), ent->d_name, 0);
    }
    closedir(d);
}

/* Platform-neutral ravine_host_* forwarders. */
uint32_t ravine_host_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len) {
    return ravine_linux_preview_open(
        preview, computer, store, store_len, proxy_port, key, key_len,
        ports, port_count, name, name_len, url, url_len);
}
void ravine_host_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count) {
    ravine_linux_preview_allow(preview, ports, port_count);
}
void ravine_host_preview_close(uint64_t preview) { ravine_linux_preview_close(preview); }
void ravine_host_preview_close_all(void) { ravine_linux_preview_close_all(); }
void ravine_host_preview_sweep(const uint8_t *stores, size_t stores_len) {
    ravine_linux_preview_sweep(stores, stores_len);
}
uint64_t ravine_host_preview_store(
    const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap) {
    return ravine_linux_preview_store(history, history_len, computer, out, cap);
}
