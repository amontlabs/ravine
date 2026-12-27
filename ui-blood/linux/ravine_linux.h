/*
 * ravine_linux.h: Linux desktop host shim for RavineBlood (ui-blood/linux/).
 *
 * Mirrors every FFI entry point, event tag, and bitfield of ui-blood/mac/ravine_mac.h
 * in portable C11/C23 so Blood's platform-neutral UI core and Zig appcore run on Linux
 * (Wayland/X11 + wgpu Vulkan + HarfBuzz/FreeType) with identical semantics.
 *
 * Threading & ABI rules:
 * - Every public function runs on the main thread unless noted otherwise (run_recipe
 *   spawns an off-thread worker and posts RAVINE_LINUX_RECIPE_DONE when done).
 * - Text is UTF-8 passed as (pointer, length) and copied before the call returns.
 * - `host` is Blood's window handle; 0 or an unknown handle is a safe no-op returning 0.
 * - Both `ravine_linux_*` and platform-neutral `ravine_host_*` symbols are exported with
 *   identical C signatures.
 *
 * ======================================================================================
 * ABI COMPATIBILITY TABLE: ravine_mac.h  <->  ravine_linux.h  <->  ravine_host_*
 * ======================================================================================
 * #  | ravine_mac.h symbol              | ravine_linux.h / ravine_host_* symbol
 * ---+----------------------------------+-----------------------------------------------
 *  1 | ravine_mac_poll_event            | ravine_linux_poll_event / ravine_host_poll_event
 *  2 | ravine_mac_open_events           | ravine_linux_open_events / ravine_host_open_events
 *  3 | ravine_mac_register_fonts        | ravine_linux_register_fonts / ravine_host_register_fonts
 *  4 | ravine_mac_register_materials    | ravine_linux_register_materials / ravine_host_register_materials
 *  5 | ravine_mac_configure_main_window | ravine_linux_configure_main_window / ravine_host_configure_main_window
 *  6 | ravine_mac_install_menus         | ravine_linux_install_menus / ravine_host_install_menus
 *  7 | ravine_mac_set_menus             | ravine_linux_set_menus / ravine_host_set_menus
 *  8 | ravine_mac_set_appearance        | ravine_linux_set_appearance / ravine_host_set_appearance
 *  9 | ravine_mac_answer_quit           | ravine_linux_answer_quit / ravine_host_answer_quit
 * 10 | ravine_mac_set_status_item       | ravine_linux_set_status_item / ravine_host_set_status_item
 * 11 | ravine_mac_configure_deck        | ravine_linux_configure_deck / ravine_host_configure_deck
 * 12 | ravine_mac_secret_show           | ravine_linux_secret_show / ravine_host_secret_show
 * 13 | ravine_mac_secret_focus          | ravine_linux_secret_focus / ravine_host_secret_focus
 * 14 | ravine_mac_secret_resign         | ravine_linux_secret_resign / ravine_host_secret_resign
 * 15 | ravine_mac_secret_hide           | ravine_linux_secret_hide / ravine_host_secret_hide
 * 16 | ravine_mac_secret_take           | ravine_linux_secret_take / ravine_host_secret_take
 * 17 | ravine_mac_text_pane_show        | ravine_linux_text_pane_show / ravine_host_text_pane_show
 * 18 | ravine_mac_text_pane_hide        | ravine_linux_text_pane_hide / ravine_host_text_pane_hide
 * 19 | ravine_mac_preview_open          | ravine_linux_preview_open / ravine_host_preview_open
 * 20 | ravine_mac_preview_allow         | ravine_linux_preview_allow / ravine_host_preview_allow
 * 21 | ravine_mac_preview_close         | ravine_linux_preview_close / ravine_host_preview_close
 * 22 | ravine_mac_preview_close_all     | ravine_linux_preview_close_all / ravine_host_preview_close_all
 * 23 | ravine_mac_preview_sweep         | ravine_linux_preview_sweep / ravine_host_preview_sweep
 * 24 | ravine_mac_preview_store         | ravine_linux_preview_store / ravine_host_preview_store
 * 25 | ravine_mac_clock                 | ravine_linux_clock / ravine_host_clock
 * 26 | ravine_mac_key_char              | ravine_linux_key_char / ravine_host_key_char
 * 27 | ravine_mac_folder                | ravine_linux_folder / ravine_host_folder
 * 28 | ravine_mac_quit_choice           | ravine_linux_quit_choice / ravine_host_quit_choice
 * 29 | ravine_mac_keep_quit_choice      | ravine_linux_keep_quit_choice / ravine_host_keep_quit_choice
 * 30 | ravine_mac_start_engine          | ravine_linux_start_engine / ravine_host_start_engine
 * 31 | ravine_mac_run_recipe            | ravine_linux_run_recipe / ravine_host_run_recipe
 * 32 | ravine_mac_recipe_error          | ravine_linux_recipe_error / ravine_host_recipe_error
 * ======================================================================================
 */
#ifndef RAVINE_LINUX_H
#define RAVINE_LINUX_H
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus)
static_assert(sizeof(size_t) == sizeof(uint64_t), "Blood FFI slice ABI requires 64-bit size_t");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(size_t) == sizeof(uint64_t), "Blood FFI slice ABI requires 64-bit size_t");
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Event tags returned by ravine_linux_poll_event / ravine_host_poll_event (exact match with ravine_mac.h). */
enum {
    RAVINE_HOST_NONE = 0,
    RAVINE_HOST_APPEARANCE = 1,     /* DARK | MORE_CONTRAST | LESS_MOTION | (look << 8) */
    RAVINE_HOST_REOPEN = 2,         /* app activated / dock / desktop launcher reopen */
    RAVINE_HOST_QUIT = 3,           /* 1 on session logout/shutdown; wants answer_quit */
    RAVINE_HOST_STATUS_ITEM = 4,    /* StatusNotifierItem tray icon activated */
    RAVINE_HOST_SECRET_KEY = 5,     /* Return 13, Escape 27, Tab 9, or Shift-Tab 25 */
    RAVINE_HOST_SECRET_FOCUS = 6,   /* 1 when secret field takes focus, 0 when resigned */
    RAVINE_HOST_SECRET_LINES = 7,   /* multi-line paste rejected by secret field */
    RAVINE_HOST_PANE_KEY = 8,       /* Escape 27, Tab 9, or Shift-Tab 25 in text pane */
    RAVINE_HOST_PREVIEW_CLOSED = 9, /* `preview` id closed by the user */
    RAVINE_HOST_RECIPE_DONE = 10,   /* 1 on exit 0, 0 on failure or timeout */
    /* Menu / shortcut commands (identical discriminant numbers to ravine_mac.h). */
    RAVINE_HOST_NEW_COMPUTER = 32,
    RAVINE_HOST_SERVERS = 33,
    RAVINE_HOST_SETTINGS = 34,
    RAVINE_HOST_INSPECTOR = 35,
    RAVINE_HOST_OVERVIEW = 36,
    RAVINE_HOST_COMPUTER = 37,      /* arg = computer id passed to set_menus */
    RAVINE_HOST_JUMP_TO = 38,
    RAVINE_HOST_SECRETS = 39,
    RAVINE_HOST_RECONNECT = 40,
    RAVINE_HOST_QUIT_OTHER = 41     /* alternate quit policy shortcut */
};

/* Linux-prefixed aliases for event tags. */
enum {
    RAVINE_LINUX_NONE = RAVINE_HOST_NONE,
    RAVINE_LINUX_APPEARANCE = RAVINE_HOST_APPEARANCE,
    RAVINE_LINUX_REOPEN = RAVINE_HOST_REOPEN,
    RAVINE_LINUX_QUIT = RAVINE_HOST_QUIT,
    RAVINE_LINUX_STATUS_ITEM = RAVINE_HOST_STATUS_ITEM,
    RAVINE_LINUX_SECRET_KEY = RAVINE_HOST_SECRET_KEY,
    RAVINE_LINUX_SECRET_FOCUS = RAVINE_HOST_SECRET_FOCUS,
    RAVINE_LINUX_SECRET_LINES = RAVINE_HOST_SECRET_LINES,
    RAVINE_LINUX_PANE_KEY = RAVINE_HOST_PANE_KEY,
    RAVINE_LINUX_PREVIEW_CLOSED = RAVINE_HOST_PREVIEW_CLOSED,
    RAVINE_LINUX_RECIPE_DONE = RAVINE_HOST_RECIPE_DONE,
    RAVINE_LINUX_NEW_COMPUTER = RAVINE_HOST_NEW_COMPUTER,
    RAVINE_LINUX_SERVERS = RAVINE_HOST_SERVERS,
    RAVINE_LINUX_SETTINGS = RAVINE_HOST_SETTINGS,
    RAVINE_LINUX_INSPECTOR = RAVINE_HOST_INSPECTOR,
    RAVINE_LINUX_OVERVIEW = RAVINE_HOST_OVERVIEW,
    RAVINE_LINUX_COMPUTER = RAVINE_HOST_COMPUTER,
    RAVINE_LINUX_JUMP_TO = RAVINE_HOST_JUMP_TO,
    RAVINE_LINUX_SECRETS = RAVINE_HOST_SECRETS,
    RAVINE_LINUX_RECONNECT = RAVINE_HOST_RECONNECT,
    RAVINE_LINUX_QUIT_OTHER = RAVINE_HOST_QUIT_OTHER
};

/* Compatibility aliases matching ravine_mac.h event constants when ravine_mac.h is not included. */
#ifndef RAVINE_MAC_COMPAT_ENUMS
#define RAVINE_MAC_COMPAT_ENUMS
#define RAVINE_MAC_NONE           RAVINE_HOST_NONE
#define RAVINE_MAC_APPEARANCE     RAVINE_HOST_APPEARANCE
#define RAVINE_MAC_REOPEN         RAVINE_HOST_REOPEN
#define RAVINE_MAC_QUIT           RAVINE_HOST_QUIT
#define RAVINE_MAC_STATUS_ITEM    RAVINE_HOST_STATUS_ITEM
#define RAVINE_MAC_SECRET_KEY     RAVINE_HOST_SECRET_KEY
#define RAVINE_MAC_SECRET_FOCUS   RAVINE_HOST_SECRET_FOCUS
#define RAVINE_MAC_SECRET_LINES   RAVINE_HOST_SECRET_LINES
#define RAVINE_MAC_PANE_KEY       RAVINE_HOST_PANE_KEY
#define RAVINE_MAC_PREVIEW_CLOSED RAVINE_HOST_PREVIEW_CLOSED
#define RAVINE_MAC_RECIPE_DONE    RAVINE_HOST_RECIPE_DONE
#define RAVINE_MAC_NEW_COMPUTER   RAVINE_HOST_NEW_COMPUTER
#define RAVINE_MAC_SERVERS        RAVINE_HOST_SERVERS
#define RAVINE_MAC_SETTINGS       RAVINE_HOST_SETTINGS
#define RAVINE_MAC_INSPECTOR      RAVINE_HOST_INSPECTOR
#define RAVINE_MAC_OVERVIEW       RAVINE_HOST_OVERVIEW
#define RAVINE_MAC_COMPUTER       RAVINE_HOST_COMPUTER
#define RAVINE_MAC_JUMP_TO        RAVINE_HOST_JUMP_TO
#define RAVINE_MAC_SECRETS        RAVINE_HOST_SECRETS
#define RAVINE_MAC_RECONNECT      RAVINE_HOST_RECONNECT
#define RAVINE_MAC_QUIT_OTHER     RAVINE_HOST_QUIT_OTHER
#endif

/* Appearance bits (arg of RAVINE_HOST_APPEARANCE; look choice occupies bits 8..9). */
enum {
    RAVINE_HOST_DARK = 1,
    RAVINE_HOST_MORE_CONTRAST = 2,
    RAVINE_HOST_LESS_MOTION = 4,
    RAVINE_LINUX_DARK = 1,
    RAVINE_LINUX_MORE_CONTRAST = 2,
    RAVINE_LINUX_LESS_MOTION = 4
};

enum {
    RAVINE_HOST_LOOK_SYSTEM = 0,
    RAVINE_HOST_LOOK_DARK = 1,
    RAVINE_HOST_LOOK_LIGHT = 2,
    RAVINE_LINUX_LOOK_SYSTEM = 0,
    RAVINE_LINUX_LOOK_DARK = 1,
    RAVINE_LINUX_LOOK_LIGHT = 2
};

/* Menu state bits passed to set_menus. */
enum {
    RAVINE_HOST_CAN_INSPECT = 1,
    RAVINE_HOST_CAN_RECONNECT = 2,
    RAVINE_HOST_QUIT_STOPS = 4,
    RAVINE_LINUX_CAN_INSPECT = 1,
    RAVINE_LINUX_CAN_RECONNECT = 2,
    RAVINE_LINUX_QUIT_STOPS = 4
};

/* Folder identifiers passed to folder(). */
enum {
    RAVINE_HOST_FOLDER_DATA = 0,
    RAVINE_HOST_FOLDER_RESOURCES = 1,
    RAVINE_HOST_FOLDER_PROGRAMS = 2,
    RAVINE_LINUX_FOLDER_DATA = 0,
    RAVINE_LINUX_FOLDER_RESOURCES = 1,
    RAVINE_LINUX_FOLDER_PROGRAMS = 2
};

/* Native key codes reported by RAVINE_HOST_SECRET_KEY / RAVINE_HOST_PANE_KEY. */
enum {
    RAVINE_HOST_KEY_TAB = 9,
    RAVINE_HOST_KEY_RETURN = 13,
    RAVINE_HOST_KEY_BACKTAB = 25,
    RAVINE_HOST_KEY_ESCAPE = 27
};

/* --------------------------------------------------------------------------
 * Core FFI entry points (ravine_linux_* — exact parity with ravine_mac.h)
 * -------------------------------------------------------------------------- */

uint32_t ravine_linux_poll_event(uint64_t *arg);
int32_t  ravine_linux_open_events(void);
uint32_t ravine_linux_register_fonts(const uint8_t *dir, size_t dir_len);
uint32_t ravine_linux_register_materials(uint64_t host);
uint32_t ravine_linux_configure_main_window(uint64_t host);
uint32_t ravine_linux_install_menus(int32_t wake_fd);
void     ravine_linux_set_menus(
    const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state);
void     ravine_linux_set_appearance(uint32_t look);
uint32_t ravine_linux_answer_quit(bool quit);
void     ravine_linux_set_status_item(uint32_t waiting_count, bool connected);
uint32_t ravine_linux_configure_deck(uint64_t host);

void     ravine_linux_secret_show(uint64_t host, float x, float y, float w, float h, bool dark);
void     ravine_linux_secret_focus(uint64_t host);
void     ravine_linux_secret_resign(uint64_t host);
void     ravine_linux_secret_hide(uint64_t host);
uint32_t ravine_linux_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len);

void     ravine_linux_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark);
void     ravine_linux_text_pane_hide(uint64_t host);

uint32_t ravine_linux_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len);
void     ravine_linux_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count);
void     ravine_linux_preview_close(uint64_t preview);
void     ravine_linux_preview_close_all(void);
void     ravine_linux_preview_sweep(const uint8_t *stores, size_t stores_len);
uint64_t ravine_linux_preview_store(
    const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap);

int64_t  ravine_linux_clock(int64_t *utc_offset_s);
uint32_t ravine_linux_key_char(uint32_t code);
uint64_t ravine_linux_folder(uint32_t which, uint8_t *out, size_t cap);
uint32_t ravine_linux_quit_choice(void);
void     ravine_linux_keep_quit_choice(uint32_t choice);
uint32_t ravine_linux_start_engine(const uint8_t *data_dir, size_t data_dir_len);

uint32_t ravine_linux_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len);
uint64_t ravine_linux_recipe_error(uint8_t *out, size_t cap);

/* --------------------------------------------------------------------------
 * Platform-neutral host ABI symbols (ravine_host_* forwarding to ravine_linux_*)
 * -------------------------------------------------------------------------- */

uint32_t ravine_host_poll_event(uint64_t *arg);
int32_t  ravine_host_open_events(void);
uint32_t ravine_host_register_fonts(const uint8_t *dir, size_t dir_len);
uint32_t ravine_host_register_materials(uint64_t host);
uint32_t ravine_host_configure_main_window(uint64_t host);
uint32_t ravine_host_install_menus(int32_t wake_fd);
void     ravine_host_set_menus(
    const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state);
void     ravine_host_set_appearance(uint32_t look);
uint32_t ravine_host_answer_quit(bool quit);
void     ravine_host_set_status_item(uint32_t waiting_count, bool connected);
uint32_t ravine_host_configure_deck(uint64_t host);
void     ravine_host_secret_show(uint64_t host, float x, float y, float w, float h, bool dark);
void     ravine_host_secret_focus(uint64_t host);
void     ravine_host_secret_resign(uint64_t host);
void     ravine_host_secret_hide(uint64_t host);
uint32_t ravine_host_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len);
void     ravine_host_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark);
void     ravine_host_text_pane_hide(uint64_t host);
uint32_t ravine_host_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len);
void     ravine_host_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count);
void     ravine_host_preview_close(uint64_t preview);
void     ravine_host_preview_close_all(void);
void     ravine_host_preview_sweep(const uint8_t *stores, size_t stores_len);
uint64_t ravine_host_preview_store(
    const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap);
int64_t  ravine_host_clock(int64_t *utc_offset_s);
uint32_t ravine_host_key_char(uint32_t code);
uint64_t ravine_host_folder(uint32_t which, uint8_t *out, size_t cap);
uint32_t ravine_host_quit_choice(void);
void     ravine_host_keep_quit_choice(uint32_t choice);
uint32_t ravine_host_start_engine(const uint8_t *data_dir, size_t data_dir_len);
uint32_t ravine_host_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len);
uint64_t ravine_host_recipe_error(uint8_t *out, size_t cap);

/* --------------------------------------------------------------------------
 * Linux desktop integration & input-routing helpers
 * -------------------------------------------------------------------------- */

/* Event queue and SIGUSR1 diagnostic servicing. */
bool     ravine_linux_push_event(uint32_t kind, uint64_t arg);
bool     ravine_linux_service_sigusr1(void);
void     ravine_linux_set_window_geometry(
    uint64_t host, bool visible, float x, float y, float w, float h);
void     ravine_linux_note_window_closed(uint64_t host);

/* Portal appearance & StatusNotifierItem state snapshots. */
typedef struct RavineLinuxPortalState {
    bool     portal_connected;
    bool     dark;
    bool     more_contrast;
    bool     less_motion;
    uint32_t look;
} RavineLinuxPortalState;

typedef struct RavineLinuxTrayState {
    bool     registered;
    bool     connected;
    uint32_t waiting_count;
    char     status[24];
    char     tooltip[64];
} RavineLinuxTrayState;

bool     ravine_linux_portal_refresh(RavineLinuxPortalState *out);
void     ravine_linux_portal_apply(bool dark, bool more_contrast, bool less_motion);
void     ravine_linux_tray_state(RavineLinuxTrayState *out);
void     ravine_linux_tray_activate(void);

/* Menu state snapshot & XKB key-char lookup hook. */
typedef struct RavineLinuxMenuItem {
    uint64_t id;
    char     name[128];
} RavineLinuxMenuItem;

size_t ravine_linux_get_menus(RavineLinuxMenuItem *out_items, size_t cap, uint32_t *out_state);

typedef uint32_t (*RavineLinuxKeyCharFn)(uint32_t code, void *ctx);
void   ravine_linux_set_key_char_hook(RavineLinuxKeyCharFn fn, void *ctx);

/* Custom WGSL material source & registration callback hook for wgpu_linux.c. */
typedef uint32_t (*RavineLinuxMaterialRegisterFn)(
    uint64_t host, uint32_t slot,
    const char *wgsl_src, uint64_t wgsl_len,
    const char *fn_name, uint64_t fn_len,
    void *ctx);
void        ravine_linux_set_material_register_hook(RavineLinuxMaterialRegisterFn fn, void *ctx);
const char *ravine_linux_materials_wgsl(size_t *out_len);

/* Secret input routing (Wayland/X11 key & text events -> locked zero-malloc buffer).
 * Copy/cut is intentionally unsupported and always refused. */
bool   ravine_linux_secret_insert(uint64_t host, const uint8_t *utf8, size_t len);
bool   ravine_linux_secret_backspace(uint64_t host);
bool   ravine_linux_secret_delete_forward(uint64_t host);
bool   ravine_linux_secret_move_cursor(uint64_t host, int32_t delta_codepoints);
bool   ravine_linux_secret_cursor_home(uint64_t host);
bool   ravine_linux_secret_cursor_end(uint64_t host);
bool   ravine_linux_secret_key(uint64_t host, uint32_t key_code, bool shift_mod);
bool   ravine_linux_secret_clear(uint64_t host);
void   ravine_linux_secret_on_window_close(uint64_t host);
void   ravine_linux_secret_on_app_hide(void);
bool   ravine_linux_secret_is_visible(uint64_t host);
bool   ravine_linux_secret_is_focused(uint64_t host);
size_t ravine_linux_secret_glyph_count(uint64_t host);
size_t ravine_linux_secret_cursor_glyph(uint64_t host);

/* Read-only UTF-8 text pane interaction & clipboard hook. */
typedef void (*RavineLinuxClipboardFn)(uint64_t host, const uint8_t *utf8, size_t len, void *ctx);
void   ravine_linux_text_pane_set_clipboard_hook(RavineLinuxClipboardFn fn, void *ctx);
bool   ravine_linux_text_pane_is_visible(uint64_t host);
bool   ravine_linux_text_pane_is_mono(uint64_t host);
bool   ravine_linux_text_pane_set_selection(uint64_t host, size_t anchor_byte, size_t focus_byte);
bool   ravine_linux_text_pane_get_selection(uint64_t host, size_t *out_start, size_t *out_end);
size_t ravine_linux_text_pane_copy_selection(uint64_t host, uint8_t *out, size_t cap);
bool   ravine_linux_text_pane_copy_to_clipboard(uint64_t host);
size_t ravine_linux_text_pane_text(uint64_t host, uint8_t *out, size_t cap);
bool   ravine_linux_text_pane_key(uint64_t host, uint32_t key_code);
bool   ravine_linux_text_pane_find_next(
    uint64_t host, const uint8_t *needle, size_t needle_len, bool backward,
    size_t *out_start, size_t *out_end);

/* Preview helper protocol & WebKit content-rule generator. */
size_t      ravine_linux_preview_content_rules(
    uint64_t computer, const uint32_t *ports, size_t port_count, char *out, size_t cap);
const char *ravine_linux_preview_without_webrtc_js(size_t *out_len);
size_t      ravine_linux_preview_count(void);

/* Engine launcher request JSON helper (ravine_launcher_resolve wire format). */
size_t ravine_linux_launcher_resolve_request(
    const char *data_dir, const char *executable_dir, const char *log_path,
    bool keychain_in_memory, char *out, size_t cap);

/* Deterministic clock hook for recipe runner tests (NULL restores real monotonic clock). */
void ravine_linux_recipe_set_test_clock(uint64_t (*awake_ms_fn)(void));

#ifdef __cplusplus
}
#endif

#endif /* RAVINE_LINUX_H */
