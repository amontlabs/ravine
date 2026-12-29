/*
 * ravine_linux.h: Linux desktop host shim for RavineBlood (ui-blood/linux/).
 *
 * Mirrors every FFI entry point, event tag, and bitfield of ui-blood/mac/ravine_mac.h
 * in portable C11/C23 so Blood's platform-neutral UI core and Zig appcore run on Linux
 * (Wayland/X11 + wgpu Vulkan + HarfBuzz/FreeType) with identical semantics.
 *
 * Threading & ABI rules:
 * - Every UI and event function runs on the main thread. run_recipe spawns an off-thread
 *   worker and posts RAVINE_LINUX_RECIPE_DONE when done; the stateless libravine_client
 *   wrappers (text_check, hosts_infer_name, version_info, extension_files_check and
 *   extension_refusal_about), trace_mask and trace_event may run off the main thread.
 * - Text is UTF-8 passed as (pointer, length) and copied before the call returns.
 * - `host` is Blood's window handle; 0 or an unknown handle is a safe no-op returning 0.
 * - Both `ravine_linux_*` and platform-neutral `ravine_host_*` symbols are exported with
 *   identical C signatures.
 *
 * ======================================================================================
 * ABI COMPATIBILITY TABLE: ravine_mac.h  <->  ravine_linux.h  <->  ravine_host_*
 * ======================================================================================
 * #  | ravine_mac.h symbol                | ravine_linux.h / ravine_host_* symbol
 * ---+------------------------------------+-----------------------------------------------
 *  1 | ravine_mac_poll_event              | ravine_linux_poll_event / ravine_host_poll_event
 *  2 | ravine_mac_open_events             | ravine_linux_open_events / ravine_host_open_events
 *  3 | ravine_mac_register_fonts          | ravine_linux_register_fonts / ravine_host_register_fonts
 *  4 | ravine_mac_register_materials      | ravine_linux_register_materials / ravine_host_register_materials
 *  5 | ravine_mac_configure_main_window   | ravine_linux_configure_main_window / ravine_host_configure_main_window
 *  6 | ravine_mac_install_menus           | ravine_linux_install_menus / ravine_host_install_menus
 *  7 | ravine_mac_set_menus               | ravine_linux_set_menus / ravine_host_set_menus
 *  8 | ravine_mac_set_appearance          | ravine_linux_set_appearance / ravine_host_set_appearance
 *  9 | ravine_mac_answer_quit             | ravine_linux_answer_quit / ravine_host_answer_quit
 * 10 | ravine_mac_set_status_item         | ravine_linux_set_status_item / ravine_host_set_status_item
 * 11 | ravine_mac_configure_deck          | ravine_linux_configure_deck / ravine_host_configure_deck
 * 12 | ravine_mac_secret_show             | ravine_linux_secret_show / ravine_host_secret_show
 * 13 | ravine_mac_secret_focus            | ravine_linux_secret_focus / ravine_host_secret_focus
 * 14 | ravine_mac_secret_resign           | ravine_linux_secret_resign / ravine_host_secret_resign
 * 15 | ravine_mac_secret_hide             | ravine_linux_secret_hide / ravine_host_secret_hide
 * 16 | ravine_mac_secret_take             | ravine_linux_secret_take / ravine_host_secret_take
 * 17 | ravine_mac_text_pane_show          | ravine_linux_text_pane_show / ravine_host_text_pane_show
 * 18 | ravine_mac_text_pane_show_styled   | ravine_linux_text_pane_show_styled / ravine_host_text_pane_show_styled
 * 19 | ravine_mac_text_pane_hide          | ravine_linux_text_pane_hide / ravine_host_text_pane_hide
 * 20 | ravine_mac_preview_open            | ravine_linux_preview_open / ravine_host_preview_open
 * 21 | ravine_mac_preview_allow           | ravine_linux_preview_allow / ravine_host_preview_allow
 * 22 | ravine_mac_preview_close           | ravine_linux_preview_close / ravine_host_preview_close
 * 23 | ravine_mac_preview_close_all       | ravine_linux_preview_close_all / ravine_host_preview_close_all
 * 24 | ravine_mac_preview_sweep           | ravine_linux_preview_sweep / ravine_host_preview_sweep
 * 25 | ravine_mac_preview_store           | ravine_linux_preview_store / ravine_host_preview_store
 * 26 | ravine_mac_clock                   | ravine_linux_clock / ravine_host_clock
 * 27 | ravine_mac_utc_offset_at           | ravine_linux_utc_offset_at / ravine_host_utc_offset_at
 * 28 | ravine_mac_key_char                | ravine_linux_key_char / ravine_host_key_char
 * 29 | ravine_mac_folder                  | ravine_linux_folder / ravine_host_folder
 * 30 | ravine_mac_quit_choice             | ravine_linux_quit_choice / ravine_host_quit_choice
 * 31 | ravine_mac_keep_quit_choice        | ravine_linux_keep_quit_choice / ravine_host_keep_quit_choice
 * 32 | ravine_mac_history_height          | ravine_linux_history_height / ravine_host_history_height
 * 33 | ravine_mac_set_history_height      | ravine_linux_set_history_height / ravine_host_set_history_height
 * 34 | ravine_mac_start_engine            | ravine_linux_start_engine / ravine_host_start_engine
 * 35 | ravine_mac_engine_answered         | ravine_linux_engine_answered / ravine_host_engine_answered
 * 36 | ravine_mac_stop_unconnected_engine | ravine_linux_stop_unconnected_engine / ravine_host_stop_unconnected_engine
 * 37 | ravine_mac_run_recipe              | ravine_linux_run_recipe / ravine_host_run_recipe
 * 38 | ravine_mac_recipe_is_running       | ravine_linux_recipe_is_running / ravine_host_recipe_is_running
 * 39 | ravine_mac_stop_recipe             | ravine_linux_stop_recipe / ravine_host_stop_recipe
 * 40 | ravine_mac_recipe_error            | ravine_linux_recipe_error / ravine_host_recipe_error
 * 41 | ravine_mac_text_check              | ravine_linux_text_check / ravine_host_text_check
 * 42 | ravine_mac_hosts_infer_name        | ravine_linux_hosts_infer_name / ravine_host_hosts_infer_name
 * 43 | ravine_mac_version_info            | ravine_linux_version_info / ravine_host_version_info
 * 44 | ravine_mac_extension_files_check   | ravine_linux_extension_files_check / ravine_host_extension_files_check
 * 45 | ravine_mac_extension_refusal_about | ravine_linux_extension_refusal_about / ravine_host_extension_refusal_about
 * 46 | ravine_mac_trace_mask              | ravine_linux_trace_mask / ravine_host_trace_mask
 * 47 | ravine_mac_trace_event             | ravine_linux_trace_event / ravine_host_trace_event
 * 48 | ravine_mac_trace_state             | ravine_linux_trace_state / ravine_host_trace_state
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
    RAVINE_HOST_RECIPE_DONE = 10,   /* 1 on exit 0, 0 on failure, timeout or stop */
    RAVINE_HOST_WILL_SLEEP = 11,    /* the machine is about to sleep (login1 PrepareForSleep true) */
    RAVINE_HOST_DID_WAKE = 12,      /* the machine woke: catch up, reconnect hosts that are not live */
    RAVINE_HOST_BECAME_ACTIVE = 13, /* the app came forward: read the servers again */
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
    RAVINE_LINUX_WILL_SLEEP = RAVINE_HOST_WILL_SLEEP,
    RAVINE_LINUX_DID_WAKE = RAVINE_HOST_DID_WAKE,
    RAVINE_LINUX_BECAME_ACTIVE = RAVINE_HOST_BECAME_ACTIVE,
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
#define RAVINE_MAC_WILL_SLEEP     RAVINE_HOST_WILL_SLEEP
#define RAVINE_MAC_DID_WAKE       RAVINE_HOST_DID_WAKE
#define RAVINE_MAC_BECAME_ACTIVE  RAVINE_HOST_BECAME_ACTIVE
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
#define RAVINE_MAC_TRACE_INPUT      RAVINE_HOST_TRACE_INPUT
#define RAVINE_MAC_TRACE_FOCUS      RAVINE_HOST_TRACE_FOCUS
#define RAVINE_MAC_TRACE_PANEL      RAVINE_HOST_TRACE_PANEL
#define RAVINE_MAC_TRACE_STORE      RAVINE_HOST_TRACE_STORE
#define RAVINE_MAC_TRACE_HOT        RAVINE_HOST_TRACE_HOT
#define RAVINE_MAC_TRACE_INVARIANTS RAVINE_HOST_TRACE_INVARIANTS
#define RAVINE_MAC_TRACE_DUMP       RAVINE_HOST_TRACE_DUMP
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

/* What trace_event records, and the bits of trace_mask. DUMP, beside a kind or alone, also asks for
 * a dump: at most every 10 seconds per kind (or per invariant by name/kind/event, up to 16 slots,
 * when INVARIANTS is set), and 64 times in all. */
enum {
    RAVINE_HOST_TRACE_INPUT = 1,
    RAVINE_HOST_TRACE_FOCUS = 2,
    RAVINE_HOST_TRACE_PANEL = 4,
    RAVINE_HOST_TRACE_STORE = 8,
    RAVINE_HOST_TRACE_HOT = 16,
    RAVINE_HOST_TRACE_INVARIANTS = 32,
    RAVINE_HOST_TRACE_DUMP = 64,
    RAVINE_LINUX_TRACE_INPUT = 1,
    RAVINE_LINUX_TRACE_FOCUS = 2,
    RAVINE_LINUX_TRACE_PANEL = 4,
    RAVINE_LINUX_TRACE_STORE = 8,
    RAVINE_LINUX_TRACE_HOT = 16,
    RAVINE_LINUX_TRACE_INVARIANTS = 32,
    RAVINE_LINUX_TRACE_DUMP = 64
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

/* How text_pane_show_styled draws its text: WRAP wraps in the sans face, MONO scrolls sideways in the
 * mono face, and JSON colors JSON tokens in the mono face up to 16 KiB (plain mono above that). */
enum {
    RAVINE_HOST_PANE_WRAP = 0,
    RAVINE_HOST_PANE_MONO = 1,
    RAVINE_HOST_PANE_JSON = 2,
    RAVINE_LINUX_PANE_WRAP = 0,
    RAVINE_LINUX_PANE_MONO = 1,
    RAVINE_LINUX_PANE_JSON = 2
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
void     ravine_linux_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style);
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
int64_t  ravine_linux_utc_offset_at(int64_t epoch_s);
uint32_t ravine_linux_key_char(uint32_t code);
uint64_t ravine_linux_folder(uint32_t which, uint8_t *out, size_t cap);
uint32_t ravine_linux_quit_choice(void);
void     ravine_linux_keep_quit_choice(uint32_t choice);

/* Saved height in points of the Overview history split, kept in prefs.conf as `history_height`
 * with `history_auto=false`. Answers `fallback` when unset, automatic or invalid. */
float    ravine_linux_history_height(float fallback);
void     ravine_linux_set_history_height(float h);

/* Starts the engine on `data_dir` unless one runs there or an engine this started is still alive and
 * has not answered. engine_answered forgets that engine once a client reached it, so that a later
 * quit never signals a live engine; stop_unconnected_engine sends it SIGTERM while it has not
 * answered and is still this process's child, and answers 1 when a signal was sent. */
uint32_t ravine_linux_start_engine(const uint8_t *data_dir, size_t data_dir_len);
void     ravine_linux_engine_answered(void);
uint32_t ravine_linux_stop_unconnected_engine(void);

uint32_t ravine_linux_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len);
/* 1 while a recipe started by run_recipe is still running. */
uint32_t ravine_linux_recipe_is_running(void);
/* Asks the running recipe and its process group to stop (SIGTERM, then SIGKILL). A no-op when none
 * runs. Before the app exits, wait until recipe_is_running answers 0. */
void     ravine_linux_stop_recipe(void);
uint64_t ravine_linux_recipe_error(uint8_t *out, size_t cap);

/* Buffer-safe wrappers over stateless libravine_client helpers. Built without
 * RAVINE_LINUX_WITH_CLIENT nothing can be checked: after the same argument checks, text_check and
 * extension_files_check answer UINT64_MAX and the three others answer 0.
 *
 * text_check and extension_files_check answer
 *   0          when nothing is refused;
 *   1..cap     when refused: the reason word, or the refusal JSON {"error","field","file","about"},
 *              is written in `out`;
 *   > cap      when refused and `out` is NULL or `cap` is too small: the byte length needed;
 *   UINT64_MAX on invalid arguments (unknown `kind`, NULL pointer with nonzero length,
 *              `out == NULL && cap > 0`) or internal error.
 * The three others copy UTF-8 into `out` and answer its byte length, or 0 when it is empty, unknown
 * or longer than `cap`. */
uint64_t ravine_linux_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap);
uint64_t ravine_linux_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap);
uint64_t ravine_linux_version_info(uint8_t *out, size_t cap);
uint64_t ravine_linux_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap);
uint64_t ravine_linux_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap);

/* The flight recorder, as ravine_mac.h tells it: RAVINE_TRACE turns it on, dumps go to RAVINE_TRACE_FILE
 * and events to <name>.events.jsonl beside it, or all to standard error when it is unset. Here it is off
 * whenever RAVINE_TRACE is unset, a crash leaves no line of its own, and a dump is 128 KiB at most, with
 * the oldest events left out of it when they do not fit. */
uint32_t ravine_linux_trace_mask(void);
void     ravine_linux_trace_event(uint32_t kind, const uint8_t *event, size_t event_len);
void     ravine_linux_trace_state(const uint8_t *state, size_t state_len, uint32_t natives);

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
void     ravine_host_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style);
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
int64_t  ravine_host_utc_offset_at(int64_t epoch_s);
uint32_t ravine_host_key_char(uint32_t code);
uint64_t ravine_host_folder(uint32_t which, uint8_t *out, size_t cap);
uint32_t ravine_host_quit_choice(void);
void     ravine_host_keep_quit_choice(uint32_t choice);
float    ravine_host_history_height(float fallback);
void     ravine_host_set_history_height(float h);
uint32_t ravine_host_start_engine(const uint8_t *data_dir, size_t data_dir_len);
void     ravine_host_engine_answered(void);
uint32_t ravine_host_stop_unconnected_engine(void);
uint32_t ravine_host_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len);
uint32_t ravine_host_recipe_is_running(void);
void     ravine_host_stop_recipe(void);
uint64_t ravine_host_recipe_error(uint8_t *out, size_t cap);
uint64_t ravine_host_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap);
uint64_t ravine_host_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap);
uint64_t ravine_host_version_info(uint8_t *out, size_t cap);
uint64_t ravine_host_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap);
uint64_t ravine_host_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap);
uint32_t ravine_host_trace_mask(void);
void     ravine_host_trace_event(uint32_t kind, const uint8_t *event, size_t event_len);
void     ravine_host_trace_state(const uint8_t *state, size_t state_len, uint32_t natives);

/* --------------------------------------------------------------------------
 * Linux desktop integration & input-routing helpers
 * -------------------------------------------------------------------------- */

/* Event queue and SIGUSR1 diagnostic servicing. */
bool     ravine_linux_push_event(uint32_t kind, uint64_t arg);
bool     ravine_linux_service_sigusr1(void);
void     ravine_linux_set_window_geometry(
    uint64_t host, bool visible, float x, float y, float w, float h);
void     ravine_linux_note_window_closed(uint64_t host);

/* Whether the secret field or the text pane is shown in the main window or the panel (main thread), and
 * whether a secret field has the keyboard (any thread). */
bool     rv_secret_field_is_mounted(void);
bool     rv_text_pane_is_mounted(void);
bool     rv_secret_field_is_focused(void);
/* Adds a dump that carries `req_id` and `reason` now, however soon after another. Main thread only.
 * Answers false when tracing is off or the line could not be written. */
bool     rv_trace_dump_req(const char *req_id, const char *reason);
/* Forgets all the recorder holds, so that the next call reads the environment again. */
void     rv_trace_reset_for_test(void);
/* Has the time between two dumps an event asked for pass by `ms`. */
void     rv_trace_advance_for_test(uint64_t ms);

/* Sleep, wake and activation. The windowing host calls note_app_active with whether one of the app's
 * windows has the keyboard: RAVINE_LINUX_BECAME_ACTIVE is pushed each time that turns true.
 * note_sleep pushes RAVINE_LINUX_WILL_SLEEP (true) or RAVINE_LINUX_DID_WAKE (false); it is what the
 * login1 PrepareForSleep watcher calls, and what a host with another power source or a test calls.
 * sleep_watch_active says whether that watcher is subscribed on the system bus. */
void     ravine_linux_note_sleep(bool going_to_sleep);
void     ravine_linux_note_app_active(bool active);
bool     ravine_linux_sleep_watch_active(void);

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
/* The RAVINE_LINUX_PANE_* the pane is shown in (an unknown style is WRAP), and whether its text is
 * colored as JSON: the style is JSON and the text given is 1..16384 bytes. */
uint32_t ravine_linux_text_pane_style(uint64_t host);
bool   ravine_linux_text_pane_is_highlighted(uint64_t host);
/* The colored runs of a highlighted pane, in order, as byte ranges of ravine_linux_text_pane_text.
 * Writes `cap` of them at most in `out` and answers how many there are; `base_rgb` is the sRGB color
 * (0xRRGGBB) of every byte outside a run. A pane that is not highlighted has none, and its base is
 * the plain text color. */
enum {
    RAVINE_LINUX_JSON_KEY = 1,
    RAVINE_LINUX_JSON_STRING = 2,
    RAVINE_LINUX_JSON_NUMBER = 3,
    RAVINE_LINUX_JSON_WORD = 4 /* true, false, null */
};
typedef struct RavineLinuxTextSpan {
    size_t   start;
    size_t   end;
    uint32_t kind;
    uint32_t rgb;
} RavineLinuxTextSpan;
size_t ravine_linux_text_pane_json_spans(
    uint64_t host, RavineLinuxTextSpan *out, size_t cap, uint32_t *base_rgb);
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
