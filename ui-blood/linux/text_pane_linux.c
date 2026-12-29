/*
 * text_pane_linux.c: Read-only selectable UTF-8 text pane state and clipboard hook (ui-blood/linux/).
 *
 * Mirrors ui-blood/mac/text_pane.m:
 *   - Lossy UTF-8 sanitization (truncated or invalid bytes replaced with U+FFFD)
 *   - WRAP / MONO / JSON styles, with the JSON token colors of the Mac's palette up to 16 KiB
 *   - Preserves selection when the pane is shown again with unchanged text, whatever else changed
 *   - Escape / Tab / Shift-Tab resign focus and push RAVINE_LINUX_PANE_KEY (Return ignored)
 *   - UTF-8 codepoint-boundary selection clamping, clipboard copy hook, and Find Next/Prev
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

#include <stdlib.h>
#include <string.h>

enum {
    PANE_MAX_SLOTS = 16,
    /* JSON longer than this, in the bytes given, is shown in plain mono. */
    JSON_HIGHLIGHT_MAX = 16384
};

typedef struct {
    uint64_t host;
    bool     in_use;
    bool     visible;
    bool     focused;
    bool     mono;
    bool     dark;
    bool     high_contrast;
    bool     highlighted;
    uint32_t style;
    float    x, y, w, h;
    uint8_t *text;
    size_t   len;
    size_t   anchor;
    size_t   focus;
} TextPaneSlot;

static TextPaneSlot           g_panes[PANE_MAX_SLOTS];
static RavineLinuxClipboardFn g_clip_fn = NULL;
static void                  *g_clip_ctx = NULL;

static TextPaneSlot *find_pane(uint64_t host) {
    if (host == 0) return NULL;
    for (size_t i = 0; i < PANE_MAX_SLOTS; i++) {
        if (g_panes[i].in_use && g_panes[i].host == host) return &g_panes[i];
    }
    return NULL;
}

static TextPaneSlot *find_or_create_pane(uint64_t host) {
    if (host == 0) return NULL;
    TextPaneSlot *existing = find_pane(host);
    if (existing) return existing;
    for (size_t i = 0; i < PANE_MAX_SLOTS; i++) {
        if (!g_panes[i].in_use) {
            memset(&g_panes[i], 0, sizeof g_panes[i]);
            g_panes[i].in_use = true;
            g_panes[i].host = host;
            return &g_panes[i];
        }
    }
    return NULL;
}

static size_t utf8_valid_len(const uint8_t *p, size_t left) {
    if (left == 0) return 0;
    uint8_t lead = p[0];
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

/* Converts arbitrary bytes (such as a log cut mid-character) to valid UTF-8, replacing
 * invalid/truncated byte sequences with U+FFFD (EF BF BD). */
static uint8_t *sanitize_utf8_alloc(const uint8_t *src, size_t len, size_t *out_len) {
    *out_len = 0;
    if (!src || len == 0) {
        uint8_t *empty = malloc(1);
        if (empty) empty[0] = '\0';
        return empty;
    }

    size_t needed = 0;
    for (size_t i = 0; i < len;) {
        size_t step = utf8_valid_len(src + i, len - i);
        size_t add = (step > 0) ? step : 3u;
        if (needed > SIZE_MAX - 4u - add) return NULL;
        needed += add;
        i += (step > 0) ? step : 1u;
    }

    uint8_t *dst = malloc(needed + 1u);
    if (!dst) return NULL;
    size_t pos = 0;
    for (size_t i = 0; i < len;) {
        size_t step = utf8_valid_len(src + i, len - i);
        if (step > 0) {
            memcpy(dst + pos, src + i, step);
            pos += step;
            i += step;
        } else {
            dst[pos++] = 0xEFu;
            dst[pos++] = 0xBFu;
            dst[pos++] = 0xBDu;
            i++;
        }
    }
    dst[pos] = '\0';
    *out_len = pos;
    return dst;
}

static size_t clamp_utf8_boundary(const uint8_t *text, size_t len, size_t off) {
    if (off >= len) return len;
    while (off > 0 && (text[off] & 0xC0u) == 0x80u) {
        off--;
    }
    return off;
}

void ravine_linux_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style) {
    if (handle == 0) return;

    size_t clean_len = 0;
    uint8_t *clean = sanitize_utf8_alloc(text, len, &clean_len);
    if (!clean) return;

    TextPaneSlot *p = find_or_create_pane(handle);
    if (!p) {
        free(clean);
        return;
    }

    uint32_t norm_style = style <= RAVINE_LINUX_PANE_JSON ? style : RAVINE_LINUX_PANE_WRAP;
    p->x = x;
    p->y = y;
    p->w = w;
    p->h = h;
    p->style = norm_style;
    p->mono = (norm_style == RAVINE_LINUX_PANE_MONO || norm_style == RAVINE_LINUX_PANE_JSON);
    p->dark = dark != 0;
    p->high_contrast = rv_linux_more_contrast();
    p->highlighted = (norm_style == RAVINE_LINUX_PANE_JSON && text && len > 0 && len <= JSON_HIGHLIGHT_MAX);
    p->visible = true;

    /* Unchanged text preserves selection and scroll state (matching text_pane.m). */
    if (p->text && p->len == clean_len && (clean_len == 0 || memcmp(p->text, clean, clean_len) == 0)) {
        free(clean);
        return;
    }

    free(p->text);
    p->text = clean;
    p->len = clean_len;
    p->anchor = 0;
    p->focus = 0;
}

void ravine_linux_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark) {
    ravine_linux_text_pane_show_styled(
        host, x, y, w, h, text, text_len,
        dark ? 1u : 0u, mono ? RAVINE_LINUX_PANE_MONO : RAVINE_LINUX_PANE_WRAP);
}

void ravine_linux_text_pane_hide(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    if (!p) return;
    free(p->text);
    p->text = NULL;
    p->len = 0;
    p->anchor = 0;
    p->focus = 0;
    p->visible = false;
    p->focused = false;
    p->in_use = false;
    p->host = 0;
}

void rv_linux_text_pane_resign(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    if (p) p->focused = false;
}

void rv_linux_text_pane_on_window_close(uint64_t host) {
    ravine_linux_text_pane_hide(host);
}

void ravine_linux_text_pane_set_clipboard_hook(RavineLinuxClipboardFn fn, void *ctx) {
    g_clip_fn = fn;
    g_clip_ctx = ctx;
}

bool ravine_linux_text_pane_is_visible(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    return p != NULL && p->visible;
}

bool ravine_linux_text_pane_is_mono(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    return p != NULL && p->visible && p->mono;
}

uint32_t ravine_linux_text_pane_style(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    return (p != NULL && p->visible) ? p->style : (uint32_t)RAVINE_LINUX_PANE_WRAP;
}

bool ravine_linux_text_pane_is_highlighted(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    return p != NULL && p->visible && p->highlighted;
}

static bool is_json_letter(uint8_t c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
}

static bool is_json_digit(uint8_t c) {
    return c >= '0' && c <= '9';
}

static bool is_json_word(const uint8_t *t, size_t start, size_t end) {
    size_t n = end - start;
    return (n == 4 && (memcmp(t + start, "true", 4) == 0 || memcmp(t + start, "null", 4) == 0)) ||
           (n == 5 && memcmp(t + start, "false", 5) == 0);
}

/* The palette of ui-blood/mac/text_pane.m (app/Sources/RavineAppUI/DesignSystem/Palette.swift):
 *   punctuation / base:  light 0x525965 (more contrast 0x3F4654), dark 0xA1A8B5 (more contrast 0xB4BBC8)
 *   key:                 light 0x1A46C4, dark 0x93C5FD
 *   string:              light 0x15603A, dark 0x86EFAC
 *   number:              light 0x9A3412, dark 0xFDBA74
 *   true, false, null:   light 0x9D174D, dark 0xF9A8D4
 * The scan is that file's, over UTF-8 bytes in place of UTF-16 units: every byte it looks for is
 * ASCII, and no byte of a longer character is. */
size_t ravine_linux_text_pane_json_spans(
    uint64_t host, RavineLinuxTextSpan *out, size_t cap, uint32_t *base_rgb) {
    TextPaneSlot *p = find_pane(host);
    bool lit = p != NULL && p->visible && p->highlighted && p->text != NULL;
    bool dark = p != NULL && p->dark;
    if (base_rgb) {
        if (!lit) *base_rgb = dark ? 0xF3F5F8u : 0x111318u;
        else if (p->high_contrast) *base_rgb = dark ? 0xB4BBC8u : 0x3F4654u;
        else *base_rgb = dark ? 0xA1A8B5u : 0x525965u;
    }
    if (!lit) return 0;

    const uint8_t *t = p->text;
    size_t n = p->len;
    size_t count = 0;
    for (size_t i = 0; i < n;) {
        uint8_t c = t[i];
        size_t end = i + 1;
        uint32_t kind = 0;
        if (c == '"') {
            while (end < n && t[end] != '"') {
                end += (t[end] == '\\' && end + 1 < n) ? 2 : 1;
            }
            if (end < n) end++;
            size_t after = end;
            while (after < n && (t[after] == ' ' || t[after] == '\t' || t[after] == '\r' || t[after] == '\n')) {
                after++;
            }
            kind = (after < n && t[after] == ':') ? RAVINE_LINUX_JSON_KEY : RAVINE_LINUX_JSON_STRING;
        } else if (is_json_letter(c)) {
            while (end < n && (is_json_letter(t[end]) || is_json_digit(t[end]))) end++;
            if (is_json_word(t, i, end)) kind = RAVINE_LINUX_JSON_WORD;
        } else if (is_json_digit(c) || (c == '-' && end < n && is_json_digit(t[end]))) {
            while (end < n && (is_json_digit(t[end]) || t[end] == '.' || t[end] == 'e' ||
                               t[end] == 'E' || t[end] == '+' || t[end] == '-')) {
                end++;
            }
            kind = RAVINE_LINUX_JSON_NUMBER;
        }
        if (kind != 0) {
            if (out && count < cap) {
                out[count].start = i;
                out[count].end = end;
                out[count].kind = kind;
                out[count].rgb = kind == RAVINE_LINUX_JSON_KEY ? (dark ? 0x93C5FDu : 0x1A46C4u)
                               : kind == RAVINE_LINUX_JSON_STRING ? (dark ? 0x86EFACu : 0x15603Au)
                               : kind == RAVINE_LINUX_JSON_NUMBER ? (dark ? 0xFDBA74u : 0x9A3412u)
                               : (dark ? 0xF9A8D4u : 0x9D174Du);
            }
            count++;
        }
        i = end;
    }
    return count;
}

bool ravine_linux_text_pane_set_selection(uint64_t host, size_t anchor_byte, size_t focus_byte) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible || !p->text) return false;
    p->anchor = clamp_utf8_boundary(p->text, p->len, anchor_byte);
    p->focus = clamp_utf8_boundary(p->text, p->len, focus_byte);
    p->focused = true;
    return true;
}

bool ravine_linux_text_pane_get_selection(uint64_t host, size_t *out_start, size_t *out_end) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible) return false;
    size_t lo = p->anchor <= p->focus ? p->anchor : p->focus;
    size_t hi = p->anchor <= p->focus ? p->focus : p->anchor;
    if (out_start) *out_start = lo;
    if (out_end) *out_end = hi;
    return true;
}

size_t ravine_linux_text_pane_copy_selection(uint64_t host, uint8_t *out, size_t cap) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible || !p->text) return 0;
    size_t lo = p->anchor <= p->focus ? p->anchor : p->focus;
    size_t hi = p->anchor <= p->focus ? p->focus : p->anchor;
    size_t n = hi - lo;
    if (n == 0 || !out || n > cap) return 0;
    memcpy(out, p->text + lo, n);
    return n;
}

bool ravine_linux_text_pane_copy_to_clipboard(uint64_t host) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible || !p->text || !g_clip_fn) return false;
    size_t lo = p->anchor <= p->focus ? p->anchor : p->focus;
    size_t hi = p->anchor <= p->focus ? p->focus : p->anchor;
    if (hi <= lo) return false;
    g_clip_fn(host, p->text + lo, hi - lo, g_clip_ctx);
    return true;
}

size_t ravine_linux_text_pane_text(uint64_t host, uint8_t *out, size_t cap) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible || !p->text || p->len == 0) return 0;
    if (!out || p->len > cap) return 0;
    memcpy(out, p->text, p->len);
    return p->len;
}

bool ravine_linux_text_pane_key(uint64_t host, uint32_t key_code) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible) return false;
    if (key_code != RAVINE_HOST_KEY_ESCAPE &&
        key_code != RAVINE_HOST_KEY_TAB &&
        key_code != RAVINE_HOST_KEY_BACKTAB) {
        return false;
    }
    p->focused = false;
    ravine_linux_push_event(RAVINE_LINUX_PANE_KEY, key_code);
    return true;
}

static uint8_t ascii_lower(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + ('a' - 'A')) : c;
}

static bool ascii_ieq(const uint8_t *a, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (ascii_lower(a[i]) != ascii_lower(b[i])) return false;
    }
    return true;
}

static bool is_utf8_boundary(const uint8_t *text, size_t len, size_t off) {
    return off == len || (text[off] & 0xC0u) != 0x80u;
}

bool ravine_linux_text_pane_find_next(
    uint64_t host, const uint8_t *needle, size_t needle_len, bool backward,
    size_t *out_start, size_t *out_end) {
    TextPaneSlot *p = find_pane(host);
    if (!p || !p->visible || !p->text || !needle || needle_len == 0 || needle_len > p->len) {
        return false;
    }
    size_t lo = p->anchor <= p->focus ? p->anchor : p->focus;
    size_t hi = p->anchor <= p->focus ? p->focus : p->anchor;
    size_t limit = p->len - needle_len;

    if (!backward) {
        size_t start = hi <= limit ? hi : 0;
        for (size_t pass = 0; pass < 2; pass++) {
            size_t from = (pass == 0) ? start : 0;
            size_t to = (pass == 0) ? limit : (start > 0 ? start - 1 : 0);
            if (pass == 1 && start == 0) break;
            for (size_t i = from; i <= to; i++) {
                if (is_utf8_boundary(p->text, p->len, i) &&
                    is_utf8_boundary(p->text, p->len, i + needle_len) &&
                    ascii_ieq(p->text + i, needle, needle_len)) {
                    p->anchor = i;
                    p->focus = i + needle_len;
                    if (out_start) *out_start = i;
                    if (out_end) *out_end = i + needle_len;
                    return true;
                }
            }
        }
    } else {
        size_t start = lo > 0 ? (lo - 1 < limit ? lo - 1 : limit) : limit;
        for (size_t pass = 0; pass < 2; pass++) {
            size_t from = (pass == 0) ? start : limit;
            size_t stop = (pass == 0) ? 0 : (start < limit ? start + 1 : limit);
            if (pass == 1 && start == limit) break;
            for (size_t i = from;; i--) {
                if (is_utf8_boundary(p->text, p->len, i) &&
                    is_utf8_boundary(p->text, p->len, i + needle_len) &&
                    ascii_ieq(p->text + i, needle, needle_len)) {
                    p->anchor = i;
                    p->focus = i + needle_len;
                    if (out_start) *out_start = i;
                    if (out_end) *out_end = i + needle_len;
                    return true;
                }
                if (i == stop) break;
            }
        }
    }
    return false;
}

void ravine_host_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark) {
    ravine_linux_text_pane_show(host, x, y, w, h, text, text_len, mono, dark);
}

void ravine_host_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style) {
    ravine_linux_text_pane_show_styled(handle, x, y, w, h, text, len, dark, style);
}

void ravine_host_text_pane_hide(uint64_t host) {
    ravine_linux_text_pane_hide(host);
}
