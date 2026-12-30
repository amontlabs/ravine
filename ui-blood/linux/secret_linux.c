/*
 * secret_linux.c: Locked, zero-malloc secret input buffer for Linux (ui-blood/linux/).
 *
 * Security invariants matching ui-blood/mac/secret_field.m and ui-blood/src/secret.blood:
 *   - Secret bytes live ONLY in a dedicated anonymous mmap page (never malloc/realloc'd).
 *   - The page is locked against swap (mlock) and, on Linux, left out of core dumps
 *     (MADV_DONTDUMP) and of forked children (MADV_WIPEONFORK). When any of these fails the page
 *     is unmapped, the field takes no input, and ravine_linux_secret_refusal says
 *     "memory_not_locked".
 *   - Every deletion (backspace, delete, take, clear, hide, window close, app hide) performs
 *     an explicit volatile zeroize + compiler barrier before releasing or shrinking.
 *   - Clipboard copy / cut is disabled by design (no copy API exists on the secret buffer).
 *   - Single trailing line ending (\n, \r, \r\n) is stripped; any multi-line input (including
 *     \v, \f, U+0085, U+2028, U+2029) is rejected whole and posts RAVINE_LINUX_SECRET_LINES.
 *   - UTF-8 byte-cursor editing keeps cursor strictly on UTF-8 codepoint boundaries.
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

#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* The kernel's numbers, for a libc whose headers are older: a kernel that lacks one answers EINVAL. */
#if defined(__linux__) && !defined(MADV_DONTDUMP)
#  define MADV_DONTDUMP 16
#endif
#if defined(__linux__) && !defined(MADV_WIPEONFORK)
#  define MADV_WIPEONFORK 18
#endif

enum {
    SECRET_MAX_SLOTS = 16,
    SECRET_MIN_CAP = 8192
};

typedef struct {
    uint64_t host;
    bool     in_use;
    bool     visible;
    bool     focused;
    bool     dark;
    float    x, y, w, h;
    uint8_t *buf;
    size_t   buf_cap;
    bool     refused; /* the last buffer asked for could not be protected */
    size_t   len;
    size_t   cursor;
} SecretSlot;

static SecretSlot g_secrets[SECRET_MAX_SLOTS];

static size_t secret_page_size(void) {
    long ps = sysconf(_SC_PAGESIZE);
    size_t page = (ps > 0) ? (size_t)ps : 4096u;
    size_t want = SECRET_MIN_CAP;
    if (want < page) return page;
    return ((want + page - 1u) / page) * page;
}

/* Keeps `mem` out of swap, core dumps and forked children. False when any of them cannot be had. */
static bool protect_page(void *mem, size_t cap) {
    if (mlock(mem, cap) != 0) return false;
#if defined(__linux__)
    if (madvise(mem, cap, MADV_DONTDUMP) != 0) return false;
    if (madvise(mem, cap, MADV_WIPEONFORK) != 0) return false;
#endif
    return true;
}

static bool slot_alloc_buffer(SecretSlot *s) {
    if (s->buf) return true;
    size_t cap = secret_page_size();
    void *mem = mmap(NULL, cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem != MAP_FAILED && !protect_page(mem, cap)) {
        rv_linux_secure_zero(mem, cap);
        (void)munmap(mem, cap); /* also unlocks it */
        mem = MAP_FAILED;
    }
    s->refused = (mem == MAP_FAILED);
    if (s->refused) return false;
    s->buf = (uint8_t *)mem;
    s->buf_cap = cap;
    s->len = 0;
    s->cursor = 0;
    rv_linux_secure_zero(s->buf, s->buf_cap);
    return true;
}

static void slot_wipe_contents(SecretSlot *s) {
    if (!s) return;
    if (s->buf && s->buf_cap > 0) {
        rv_linux_secure_zero(s->buf, s->buf_cap);
    }
    s->len = 0;
    s->cursor = 0;
}

static void slot_release_buffer(SecretSlot *s) {
    if (!s || !s->buf) return;
    rv_linux_secure_zero(s->buf, s->buf_cap);
    (void)munlock(s->buf, s->buf_cap);
    (void)munmap(s->buf, s->buf_cap);
    s->buf = NULL;
    s->buf_cap = 0;
    s->len = 0;
    s->cursor = 0;
}

static SecretSlot *find_slot(uint64_t host) {
    if (host == 0) return NULL;
    for (size_t i = 0; i < SECRET_MAX_SLOTS; i++) {
        if (g_secrets[i].in_use && g_secrets[i].host == host) return &g_secrets[i];
    }
    return NULL;
}

static SecretSlot *find_or_create_slot(uint64_t host) {
    if (host == 0) return NULL;
    SecretSlot *existing = find_slot(host);
    if (existing) return existing;
    for (size_t i = 0; i < SECRET_MAX_SLOTS; i++) {
        if (!g_secrets[i].in_use) {
            memset(&g_secrets[i], 0, sizeof g_secrets[i]);
            g_secrets[i].in_use = true;
            g_secrets[i].host = host;
            return &g_secrets[i];
        }
    }
    return NULL;
}

/* Checks whether bytes at p[0..left-1] start a newline (ASCII \n, \r, \v, \f or
 * Unicode NEL U+0085, LS U+2028, PS U+2029). Returns newline byte length, or 0. */
static size_t newline_len_at(const uint8_t *p, size_t left, bool *is_ascii_eol) {
    *is_ascii_eol = false;
    if (left == 0) return 0;
    if (p[0] == '\r') {
        *is_ascii_eol = true;
        return (left >= 2 && p[1] == '\n') ? 2u : 1u;
    }
    if (p[0] == '\n') {
        *is_ascii_eol = true;
        return 1u;
    }
    if (p[0] == '\v' || p[0] == '\f') {
        return 1u;
    }
    if (left >= 2 && p[0] == 0xC2u && p[1] == 0x85u) {
        return 2u; /* U+0085 NEXT LINE */
    }
    if (left >= 3 && p[0] == 0xE2u && p[1] == 0x80u && (p[2] == 0xA8u || p[2] == 0xA9u)) {
        return 3u; /* U+2028 LINE SEPARATOR / U+2029 PARAGRAPH SEPARATOR */
    }
    return 0;
}

static size_t valid_utf8_step(const uint8_t *p, size_t left) {
    if (left == 0) return 0;
    uint8_t lead = p[0];
    if ((lead < 0x20u && lead != '\t') || lead == 0x7Fu) return 0; /* reject NUL and control chars */
    if (lead < 0x80u) return 1u;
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

/* Validates UTF-8 and enforces single-line policy in-place without copying any secret bytes:
 * strips one trailing \n, \r, or \r\n; rejects multi-line text with *rejected = true. */
static bool sanitize_secret_slice(
    const uint8_t *utf8, size_t len, size_t *out_clean_len, bool *rejected) {
    *rejected = false;
    *out_clean_len = 0;
    if (len == 0) return true;
    if (!utf8) return false;

    size_t i = 0;
    while (i < len) {
        bool is_ascii_eol = false;
        size_t nl = newline_len_at(utf8 + i, len - i, &is_ascii_eol);
        if (nl > 0) {
            if (is_ascii_eol && i + nl == len) {
                /* Single trailing \n, \r, or \r\n stripped cleanly. */
                *out_clean_len = i;
                return true;
            }
            /* Interior newline, multiple trailing newlines, or non-ASCII line separator. */
            *rejected = true;
            return false;
        }
        size_t step = valid_utf8_step(utf8 + i, len - i);
        if (step == 0) return false;
        i += step;
    }
    *out_clean_len = len;
    return true;
}

void ravine_linux_secret_show(uint64_t host, float x, float y, float w, float h, bool dark) {
    SecretSlot *s = find_or_create_slot(host);
    if (!s) return;
    /* A refused field stays hidden, which every input call checks. It is tried again the next time it is
     * shown, and forgotten when it is hidden. */
    if (!slot_alloc_buffer(s)) return;
    s->x = x;
    s->y = y;
    s->w = w;
    s->h = h;
    s->dark = dark;
    s->visible = true;
}

void ravine_linux_secret_focus(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf) return;
    if (!s->focused) {
        rv_linux_text_pane_resign(host);
        s->focused = true;
        ravine_linux_push_event(RAVINE_LINUX_SECRET_FOCUS, 1u);
    }
}

void ravine_linux_secret_resign(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (s && s->focused) {
        s->focused = false;
        ravine_linux_push_event(RAVINE_LINUX_SECRET_FOCUS, 0u);
    }
    rv_linux_text_pane_resign(host);
}

void ravine_linux_secret_hide(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s) return;
    if (s->focused) {
        s->focused = false;
        ravine_linux_push_event(RAVINE_LINUX_SECRET_FOCUS, 0u);
    }
    slot_release_buffer(s);
    s->visible = false;
    s->in_use = false;
    s->host = 0;
}

uint32_t ravine_linux_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len) {
    SecretSlot *s = find_slot(host);
    size_t copied = 0;
    bool whole = (s != NULL && s->buf != NULL && out != NULL && cap > 0 &&
                  s->len > 0 && s->len <= cap);
    if (whole) {
        memcpy(out, s->buf, s->len);
        copied = s->len;
    }
    if (s) {
        slot_wipe_contents(s);
    }
    if (!whole && out && cap > 0) {
        rv_linux_secure_zero(out, cap);
    }
    if (out_len) {
        *out_len = whole ? (uint64_t)copied : 0u;
    }
    return whole ? 1u : 0u;
}

bool ravine_linux_secret_insert(uint64_t host, const uint8_t *utf8, size_t len) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf) return false;
    if (len == 0) return true;

    size_t clean_len = 0;
    bool rejected = false;
    if (!sanitize_secret_slice(utf8, len, &clean_len, &rejected)) {
        if (rejected) {
            ravine_linux_push_event(RAVINE_LINUX_SECRET_LINES, 0u);
        }
        return false;
    }
    if (clean_len == 0) return true;
    if (clean_len > s->buf_cap || s->len > s->buf_cap - clean_len) {
        return false;
    }
    if (s->cursor < s->len) {
        memmove(s->buf + s->cursor + clean_len, s->buf + s->cursor, s->len - s->cursor);
    }
    memcpy(s->buf + s->cursor, utf8, clean_len);
    s->cursor += clean_len;
    s->len += clean_len;
    return true;
}

bool ravine_linux_secret_backspace(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf || s->cursor == 0) return false;
    size_t prev = s->cursor - 1;
    while (prev > 0 && (s->buf[prev] & 0xC0u) == 0x80u) {
        prev--;
    }
    size_t del = s->cursor - prev;
    if (s->cursor < s->len) {
        memmove(s->buf + prev, s->buf + s->cursor, s->len - s->cursor);
    }
    /* Immediately zero the vacated tail bytes so backspaced bytes never linger. */
    rv_linux_secure_zero(s->buf + (s->len - del), del);
    s->len -= del;
    s->cursor = prev;
    return true;
}

bool ravine_linux_secret_delete_forward(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf || s->cursor >= s->len) return false;
    size_t next = s->cursor + 1;
    while (next < s->len && (s->buf[next] & 0xC0u) == 0x80u) {
        next++;
    }
    size_t del = next - s->cursor;
    if (next < s->len) {
        memmove(s->buf + s->cursor, s->buf + next, s->len - next);
    }
    rv_linux_secure_zero(s->buf + (s->len - del), del);
    s->len -= del;
    return true;
}

bool ravine_linux_secret_move_cursor(uint64_t host, int32_t delta_codepoints) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf) return false;
    if (delta_codepoints < 0) {
        uint32_t steps = 0u - (uint32_t)delta_codepoints;
        while (steps > 0u && s->cursor > 0) {
            steps--;
            s->cursor--;
            while (s->cursor > 0 && (s->buf[s->cursor] & 0xC0u) == 0x80u) {
                s->cursor--;
            }
        }
    } else if (delta_codepoints > 0) {
        uint32_t steps = (uint32_t)delta_codepoints;
        while (steps > 0u && s->cursor < s->len) {
            steps--;
            s->cursor++;
            while (s->cursor < s->len && (s->buf[s->cursor] & 0xC0u) == 0x80u) {
                s->cursor++;
            }
        }
    }
    return true;
}

bool ravine_linux_secret_cursor_home(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf) return false;
    s->cursor = 0;
    return true;
}

bool ravine_linux_secret_cursor_end(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->buf) return false;
    s->cursor = s->len;
    return true;
}

bool ravine_linux_secret_key(uint64_t host, uint32_t key_code, bool shift_mod) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->visible || !s->focused) return false;

    if (key_code == RAVINE_HOST_KEY_RETURN) {
        ravine_linux_push_event(RAVINE_LINUX_SECRET_KEY, RAVINE_HOST_KEY_RETURN);
        return true;
    }
    if (key_code == RAVINE_HOST_KEY_ESCAPE) {
        ravine_linux_push_event(RAVINE_LINUX_SECRET_KEY, RAVINE_HOST_KEY_ESCAPE);
        return true;
    }
    if (key_code == RAVINE_HOST_KEY_TAB || key_code == RAVINE_HOST_KEY_BACKTAB) {
        uint32_t out_key = (key_code == RAVINE_HOST_KEY_BACKTAB || shift_mod)
                         ? RAVINE_HOST_KEY_BACKTAB
                         : RAVINE_HOST_KEY_TAB;
        ravine_linux_secret_resign(host);
        ravine_linux_push_event(RAVINE_LINUX_SECRET_KEY, out_key);
        return true;
    }
    /* Copy/cut and all other control keys are rejected so secrets cannot leave the field. */
    return false;
}

bool ravine_linux_secret_clear(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s) return false;
    slot_wipe_contents(s);
    return true;
}

void ravine_linux_secret_on_window_close(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s) return;
    s->focused = false;
    slot_release_buffer(s);
    s->visible = false;
    s->in_use = false;
    s->host = 0;
}

void ravine_linux_secret_on_app_hide(void) {
    for (size_t i = 0; i < SECRET_MAX_SLOTS; i++) {
        if (g_secrets[i].in_use) {
            slot_wipe_contents(&g_secrets[i]);
        }
    }
}

bool ravine_linux_secret_is_visible(uint64_t host) {
    SecretSlot *s = find_slot(host);
    return s != NULL && s->visible;
}

/* Why the field of `host` takes no input, or NULL. Declared here because ravine_linux.h holds only what
 * ravine_mac.h also has. */
const char *ravine_linux_secret_refusal(uint64_t host);
const char *ravine_linux_secret_refusal(uint64_t host) {
    SecretSlot *s = find_slot(host);
    return s != NULL && s->refused ? "memory_not_locked" : NULL;
}

bool ravine_linux_secret_is_focused(uint64_t host) {
    SecretSlot *s = find_slot(host);
    return s != NULL && s->focused;
}

static size_t count_utf8_codepoints(const uint8_t *buf, size_t n) {
    size_t count = 0;
    for (size_t i = 0; i < n; i++) {
        if ((buf[i] & 0xC0u) != 0x80u) count++;
    }
    return count;
}

size_t ravine_linux_secret_glyph_count(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->buf) return 0;
    return count_utf8_codepoints(s->buf, s->len);
}

size_t ravine_linux_secret_cursor_glyph(uint64_t host) {
    SecretSlot *s = find_slot(host);
    if (!s || !s->buf) return 0;
    return count_utf8_codepoints(s->buf, s->cursor);
}

/* Platform-neutral ravine_host_* forwarders. */
void ravine_host_secret_show(uint64_t host, float x, float y, float w, float h, bool dark) {
    ravine_linux_secret_show(host, x, y, w, h, dark);
}

void ravine_host_secret_focus(uint64_t host) {
    ravine_linux_secret_focus(host);
}

void ravine_host_secret_resign(uint64_t host) {
    ravine_linux_secret_resign(host);
}

void ravine_host_secret_hide(uint64_t host) {
    ravine_linux_secret_hide(host);
}

uint32_t ravine_host_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len) {
    return ravine_linux_secret_take(host, out, cap, out_len);
}
