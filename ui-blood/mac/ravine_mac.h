// The parts of Ravine's window that only macOS can draw or answer, called from Blood.
//
// Every UI and event function runs on the main thread; the stateless libravine_client wrappers
// (ravine_mac_text_check, ravine_mac_hosts_infer_name, ravine_mac_version_info,
// ravine_mac_extension_files_check and ravine_mac_extension_refusal_about), ravine_mac_trace_mask and
// ravine_mac_trace_event may run off the main thread.
// Text is UTF-8, given as a pointer and a length and copied before the call returns. `host` is Blood's
// window handle; a window with no NSWindow (a headless one) is left alone. A function that answers
// `uint32_t` answers 0 when it did nothing.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// What ravine_mac_poll_event answers, and what `arg` holds with it.
enum {
    RAVINE_MAC_NONE = 0,
    RAVINE_MAC_APPEARANCE = 1,     // RAVINE_MAC_DARK and the bits after it: how the app must look now
    RAVINE_MAC_REOPEN = 2,         // the Dock icon was clicked or Window > Ravine was chosen
    RAVINE_MAC_QUIT = 3,           // 1 when the Mac logs out, restarts or shuts down; wants ravine_mac_answer_quit
    RAVINE_MAC_STATUS_ITEM = 4,    // the menu bar item was clicked
    RAVINE_MAC_SECRET_KEY = 5,     // Return 13, Escape 27, Tab 9 or Shift-Tab 25 in the secret field
    RAVINE_MAC_SECRET_FOCUS = 6,   // 1 when the secret field takes the keyboard, 0 when it lets it go
    RAVINE_MAC_SECRET_LINES = 7,   // text of several lines was pasted in the secret field, and left out
    RAVINE_MAC_PANE_KEY = 8,       // Escape 27, Tab 9 or Shift-Tab 25 in the text pane
    RAVINE_MAC_PREVIEW_CLOSED = 9, // the `preview` whose window the person closed
    RAVINE_MAC_RECIPE_DONE = 10,   // 1 when ravine_mac_run_recipe succeeded, 0 when it failed
    RAVINE_MAC_WILL_SLEEP = 11,    // the Mac is about to sleep
    RAVINE_MAC_DID_WAKE = 12,      // the Mac woke: catch up, reconnect hosts that are not live
    RAVINE_MAC_BECAME_ACTIVE = 13, // the app came forward: read the servers again
    // Menu commands. ⌘Q is Blood's own item, and reaches Shell.on_quit.
    RAVINE_MAC_NEW_COMPUTER = 32,
    RAVINE_MAC_SERVERS,
    RAVINE_MAC_SETTINGS,
    RAVINE_MAC_INSPECTOR,
    RAVINE_MAC_OVERVIEW,
    RAVINE_MAC_COMPUTER, // the id given to ravine_mac_set_menus
    RAVINE_MAC_JUMP_TO,
    RAVINE_MAC_SECRETS,
    RAVINE_MAC_RECONNECT,
    RAVINE_MAC_QUIT_OTHER, // ⌥⌘Q: quit the way the saved setting does not
};

// The bits of RAVINE_MAC_APPEARANCE. The choice made in the menu is in bits 8 and 9.
enum { RAVINE_MAC_DARK = 1, RAVINE_MAC_MORE_CONTRAST = 2, RAVINE_MAC_LESS_MOTION = 4 };
enum { RAVINE_MAC_LOOK_SYSTEM = 0, RAVINE_MAC_LOOK_DARK = 1, RAVINE_MAC_LOOK_LIGHT = 2 };

// The bits of ravine_mac_set_menus' `state`.
enum { RAVINE_MAC_CAN_INSPECT = 1, RAVINE_MAC_CAN_RECONNECT = 2, RAVINE_MAC_QUIT_STOPS = 4 };

// Takes the oldest event, or answers RAVINE_MAC_NONE. One byte is written to the wake descriptor when
// an event arrives while none waits: read that byte first, then poll until RAVINE_MAC_NONE. The bytes of
// ravine_mac_open_events are read here.
uint32_t ravine_mac_poll_event(uint64_t *arg);

// ravine_mac_install_menus with a pipe made for it. Answers the end to wait on, which is readable once an
// event waits, or -1 when it cannot. Polling empties it: nothing else reads it or closes it. Called again, it
// answers the same end.
int32_t ravine_mac_open_events(void);

// Registers every font file of the folder for this process, and answers how many it has.
uint32_t ravine_mac_register_fonts(const uint8_t *dir, size_t dir_len);

// Puts rv_raised, rv_recess and rv_ridge in material slots 1, 2 and 3. Loads precompiled
// Contents/Resources/ravine_materials.metallib via blood_mac_register_material_metallib when
// present (zero runtime LLVM shader compiles), and falls back to MSL source otherwise.
uint32_t ravine_mac_register_materials(uint64_t host);

// Makes the title bar 40 points tall, and keeps the window's frame from one run to the next.
uint32_t ravine_mac_configure_main_window(uint64_t host);

// Adds Ravine's menus to Blood's and starts sending events, the first of which is
// RAVINE_MAC_APPEARANCE. Call it once Blood has opened a window. `wake_fd` is the write end of a pipe; it
// is duplicated and made non-blocking. Called again, this only replaces the descriptor (-1 for none). It
// answers 0, and keeps the descriptor it had, when `wake_fd` cannot be duplicated. From then on SIGUSR1 ends
// the app no more: when RAVINE_TRACE enables tracing, it adds one line of JSON on the windows, live host
// connection/waiting state, Go-menu computer names, queued events and what the flight recorder holds to the file
// RAVINE_TRACE_FILE names (or to standard error when RAVINE_TRACE_FILE is unset), at most once per second.
uint32_t ravine_mac_install_menus(int32_t wake_fd);

// What the menus show: the computers of the Go menu in their order, by id and by name (one name a
// line), and what can be done now.
void ravine_mac_set_menus(const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state);

// Chooses the appearance of the whole app, RAVINE_MAC_LOOK_*, and keeps the choice.
void ravine_mac_set_appearance(uint32_t look);

// Answers every quit the system waits on: false calls off a logout.
uint32_t ravine_mac_answer_quit(bool quit);

// Shows the menu bar item, dimmed while not connected, with the count of what waits when there is one.
void ravine_mac_set_status_item(uint32_t waiting_count, bool connected);

// Rounds the panel's corners, puts it over every app on every Space and hangs it under the menu bar item. Call it
// each time the panel shows. While it is on screen, a click anywhere but on it or on the menu bar item closes it.
uint32_t ravine_mac_configure_deck(uint64_t host);

// The secret field, in window points from the top left; it stays at the same distance from the top and
// the right of the window. Showing it again only moves it. Nothing here says what was typed or how long
// it is, except ravine_mac_secret_take, which hands over the bytes and empties the field whatever it
// answers: 0 when nothing was typed or it does not fit in `cap`. ravine_mac_secret_resign gives the
// keyboard back to Blood from the field or from the text pane: call it before any modal opens.
void ravine_mac_secret_show(uint64_t host, float x, float y, float w, float h, bool dark);
void ravine_mac_secret_focus(uint64_t host);
void ravine_mac_secret_resign(uint64_t host);
void ravine_mac_secret_hide(uint64_t host);
uint32_t ravine_mac_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len);

// The read-only text pane, in window points from the top left; unlike the secret field it stays
// anchored to the bottom-right (NSViewMaxYMargin) during resize so it never grows over the inspector.
// `style` selects how text is drawn: WRAP wraps in IBM Plex Sans, MONO scrolls sideways in IBM Plex Mono,
// and JSON highlights JSON tokens in IBM Plex Mono up to 16 KiB (falling back to plain mono above 16 KiB).
enum { RAVINE_MAC_PANE_WRAP = 0, RAVINE_MAC_PANE_MONO = 1, RAVINE_MAC_PANE_JSON = 2 };
void ravine_mac_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark);
void ravine_mac_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style);
void ravine_mac_text_pane_hide(uint64_t host);

// Opens or brings forward the window that previews a computer's ports at `url`.
//   preview     Ravine's own name for this opening of the computer's preview proxy
//   store       the UUID of the computer's web data, as ravine_preview_check gives it
//   key         what the proxy asks for: 64 lowercase hex digits, or none
//   ports       the computer's open forwards, each guest port << 16 | port of this Mac
uint32_t ravine_mac_preview_open(
    uint64_t preview, uint64_t computer, const uint8_t *store, size_t store_len,
    uint16_t proxy_port, const uint8_t *key, size_t key_len,
    const uint32_t *ports, size_t port_count,
    const uint8_t *name, size_t name_len, const uint8_t *url, size_t url_len);
// The open forwards changed: the page can load these and no others.
void ravine_mac_preview_allow(uint64_t preview, const uint32_t *ports, size_t port_count);
void ravine_mac_preview_close(uint64_t preview);
void ravine_mac_preview_close_all(void);
// Removes the web data of every computer but `stores`, UUIDs one a line. Call it only when every
// server has said which computers it has.
void ravine_mac_preview_sweep(const uint8_t *stores, size_t stores_len);

// Writes in `out` the UUID of the web data of `computer` in `history`, for ravine_mac_preview_open and
// ravine_mac_preview_sweep, and answers its length: 0 when it has none or `cap` is shorter.
uint64_t ravine_mac_preview_store(const uint8_t *history, size_t history_len, uint64_t computer, uint8_t *out, size_t cap);

// The time in nanoseconds since 1970, and how many seconds the clock on the wall is ahead of UTC now.
int64_t ravine_mac_clock(int64_t *utc_offset_s);

// Seconds east of UTC in the local timezone at Unix epoch second `epoch_s` (DST-accurate).
int64_t ravine_mac_utc_offset_at(int64_t epoch_s);

// The character that the key numbered `code` types with no modifier in the keyboard layout of now, 0 for none.
uint32_t ravine_mac_key_char(uint32_t code);

// Writes in `out` a folder's path, and answers its length: 0 when there is none or `cap` is shorter. DATA is the
// engine's data directory, which RAVINE_DATA names, RESOURCES the app's resources and PROGRAMS its own program's.
enum { RAVINE_MAC_FOLDER_DATA = 0, RAVINE_MAC_FOLDER_RESOURCES = 1, RAVINE_MAC_FOLDER_PROGRAMS = 2 };
uint64_t ravine_mac_folder(uint32_t which, uint8_t *out, size_t cap);

// What quitting does while computers are active, kept from one run to the next: 0 asks, 1 leaves them running
// and 2 stops them.
uint32_t ravine_mac_quit_choice(void);
void ravine_mac_keep_quit_choice(uint32_t choice);

// Saved height in points of the Overview history split, kept in NSUserDefaults under
// "ravine.overview.historyHeight" (with "ravine.overview.historyAuto" tracking automatic sizing).
// Returns `fallback` when unset, automatic, or invalid.
float ravine_mac_history_height(float fallback);
void ravine_mac_set_history_height(float h);

// Starts the engine the app holds on `data_dir`, as ravine_launcher_resolve plans it, unless one runs there
// or a previously launched engine child is still alive and unconnected. Answers 1 when it started one.
// The engine goes on after the app unless ravine_mac_stop_unconnected_engine ends it before a connection is live.
uint32_t ravine_mac_start_engine(const uint8_t *data_dir, size_t data_dir_len);

// Notes that the local engine answered a client (reached live state), clearing the unconnected-engine handle
// so a later disconnect + quit will never send SIGTERM to a live engine.
void ravine_mac_engine_answered(void);

// Sends SIGTERM to the engine last started by ravine_mac_start_engine if it has not yet answered and is still
// our live child, and forgets its handle. For quitting while unconnected; answers 1 when a signal was sent, 0 otherwise.
uint32_t ravine_mac_stop_unconnected_engine(void);

// Runs `ravine computers setup --recipe ...` off the main thread. Answers 1 when started, 0 when another
// recipe is already running or a required argument is empty. RAVINE_CLI_BIN overrides `ravine_path` when
// set and non-empty. Pushes RAVINE_MAC_RECIPE_DONE with arg 1 on exit 0 and 0 on failure. One that takes more
// than 200 minutes, or than RAVINE_RECIPE_TIMEOUT_MS when set, is stopped with its process group and has failed.
// The 200 minutes are past a 30-minute local commit check plus the two 80-minute server steps that `ravine` allows,
// and are a policy for the owner to tune.
uint32_t ravine_mac_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len);

// Answers 1 while a recipe started by ravine_mac_run_recipe is still running, 0 otherwise.
uint32_t ravine_mac_recipe_is_running(void);

// Requests that an active recipe run and its process group stop (SIGTERM, escalating to SIGKILL if needed).
// Safe no-op when no recipe is running. Callers quitting the app should wait until
// ravine_mac_recipe_is_running() == 0 so background process-group cleanup finishes before exit.
void ravine_mac_stop_recipe(void);

// Writes in `out` the error text of the last failed ravine_mac_run_recipe, 4096 bytes at most and always UTF-8, and
// answers its length: 0 when empty or `cap` is shorter. It is the end of what the recipe printed, after a line that
// says so when it was stopped for its time.
uint64_t ravine_mac_recipe_error(uint8_t *out, size_t cap);

// Buffer-safe wrappers over stateless libravine_client helpers (need no engine, no ravine_client_init, and
// may run off the main thread). Every RavineBuf is freed before returning.
//
// ravine_mac_text_check validates `text` as a RavineTextKind (`kind`):
//   0          when valid;
//   1..cap     when refused: writes the refusal reason word (e.g. "invalid", "too_long", "reserved") into `out`;
//   > cap      when refused and `out` is NULL or `cap` is too small: returns the required byte length;
//   UINT64_MAX on invalid arguments (unknown `kind`, NULL pointer with nonzero length, `out == NULL && cap > 0`)
//              or internal error.
uint64_t ravine_mac_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap);
// Output functions copy UTF-8 into `out` and answer its byte length, or 0 when empty, unknown or `cap` is shorter.
uint64_t ravine_mac_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap);
uint64_t ravine_mac_version_info(uint8_t *out, size_t cap);
// Checks the reading maps and panels a manifest names (fail-closed):
//   0          when nothing is refused;
//   1..cap     when refused: writes the refusal JSON {"error","field","file","about"} into `out`;
//   > cap      when refused and `out` is NULL or `cap` is too small: returns the required byte length;
//   UINT64_MAX on invalid arguments (NULL pointer with nonzero length) or internal error.
uint64_t ravine_mac_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap);
uint64_t ravine_mac_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap);

// The flight recorder: what the app did last, kept in the program itself so that a reloaded library loses none of
// it. RAVINE_TRACE turns it on, for every kind (debug, full, all, 1, on, true, yes) or for a list with commas (input,
// hittest, focus, panel, store, hot, invariants, all). Unset, 0, off, false, no, disabled or an unknown word leave
// it off, except that a debug bundle, whose Info.plist has RavineDebugDefaultTrace, records all when RAVINE_TRACE is
// unset, to ~/Library/Logs/Ravine/ravine-debug.jsonl (rotating to ravine-debug.jsonl.1 at 16 MiB). It is read once,
// on the first call.
//
// RAVINE_TRACE_FILE holds the dumps alone, each a line, and never rotates when set explicitly. Fatal signals
// (SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP and SIGFPE) write an async-signal-safe `ravine_mac.crash` line there
// (rotating the default debug file at 16 MiB if needed) and re-raise on SIG_DFL so macOS writes a `.ips` crash report.
// Each event is added at once to the file beside it, named <name>.events.jsonl, which becomes <name>.events.jsonl.1
// when it has RAVINE_TRACE_MAX_EVENTS events (100000) or would pass RAVINE_TRACE_MAX_BYTES bytes (67108864); 0 or none
// is no limit. Both must be files of this user, with one name and closed to everyone else, or nothing is written. With
// no RAVINE_TRACE_FILE all goes to standard error, and the events stop there at those limits. A dump has the last
// RAVINE_TRACE_RING events, 64 unless told, 4096 at most.
enum {
    RAVINE_MAC_TRACE_INPUT = 1,
    RAVINE_MAC_TRACE_FOCUS = 2,
    RAVINE_MAC_TRACE_PANEL = 4,
    RAVINE_MAC_TRACE_STORE = 8,
    RAVINE_MAC_TRACE_HOT = 16,
    RAVINE_MAC_TRACE_INVARIANTS = 32,
    RAVINE_MAC_TRACE_DUMP = 64, // beside a kind or alone: also dump, at most every 10 seconds per kind (or per invariant by name/kind/event, up to 16 slots, when INVARIANTS is set) and 64 times in all
};
// The kinds that are recorded, 0 when tracing is off: make no event of any other.
uint32_t ravine_mac_trace_mask(void);
// Records `event`, a JSON object of 4096 bytes at most, such as {"event":"panel.open","ok":true}. Its line has its
// members after `seq`, `ts_ms` and `cat`, which it cannot set. An invariants event counts as failed when its `ok` is
// false, its `failed` or `broken` is true, or its `event` says `broken` or `fail`. What is no such object is left out
// and counted. While the secret field has the keyboard, an input event is left out, uncounted, unless it only names
// Escape, Return or Tab: nothing here says how much was typed.
void ravine_mac_trace_event(uint32_t kind, const uint8_t *event, size_t event_len);
// Keeps `state`, a JSON object of 16384 bytes at most, for the `app` of the next dumps; an empty one keeps the last.
// `natives` says which views of this folder the app means to show, 1 the secret field and 2 the text pane: when two
// calls in a row find others, one is orphaned, and the invariant is broken until a call finds them as they should be.
void ravine_mac_trace_state(const uint8_t *state, size_t state_len, uint32_t natives);

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#if __has_include("../lib/ravine_client.h")
#include "../lib/ravine_client.h"
#else
#include "../../engine/include/ravine_client.h"
#endif

// Blood's own C interface (pkg/ui/mac/ui_abi.h).
void *blood_mac_nswindow(uint64_t host);
uint32_t blood_mac_register_material(
    uint64_t host, uint32_t slot, const char *msl_src, uint64_t msl_len, const char *fn_name, uint64_t fn_len);
uint32_t blood_mac_register_material_metallib(
    uint64_t host, uint32_t slot, const uint8_t *data, size_t len, const char *frag_name, size_t frag_len);

// Precompiled metallib & MSL fallback registration helpers (also exercised directly by shim_tests.m).
uint32_t rv_register_materials_metallib(uint64_t host, const uint8_t *data, size_t len);
uint32_t rv_register_materials_msl(uint64_t host);
bool rv_materials_used_metallib(void);

// Shared by the files of this folder.
// Says whether the event is in the queue.
bool rv_push(uint32_t kind, uint64_t arg);
NSString *rv_text(const uint8_t *bytes, size_t len);
// Writes `text` in the `cap` bytes at `out`, and answers its length: 0 when it does not fit.
uint64_t rv_put(NSString *text, uint8_t *out, size_t cap);
// `object` as JSON, for a call of the engine's client library that takes it while the answer is held.
// Callers passing `rv_str(data)` to C must hold `data` in an NS_VALID_UNTIL_END_OF_SCOPE local.
NSData *rv_json(id object);
RavineStr rv_str(NSData *text);
// The object such a call answered in `out`, which this frees with what `status` says. Nil when it failed.
NSDictionary *rv_answer(RavineStatus status, RavineBuf *out);
NSColor *rv_color(uint32_t light, uint32_t dark);
NSFont *rv_font(NSString *face, CGFloat size);
// The key a text view turned into `command`: 13, 27, 9, 25, or 0 for any other.
uint32_t rv_key(SEL command);
// The view of class `kind` laid over Blood's in `host`, if there is one.
__kindof NSView *rv_overlay(uint64_t host, Class kind);
// Mounts `view` over Blood's if it is not yet, at a rectangle given from the top left of the window.
void rv_place(uint64_t host, NSView *view, NSRect rect, bool dark, NSAutoresizingMaskOptions sizing);
// Gives the keyboard back to Blood when text laid over it has it, or anything else in the secret field or
// the text pane, such as a button of the find bar.
void rv_resign(NSWindow *window);
// Takes `view` off the window, and the keyboard with it when it has it.
void rv_remove(NSView *view);
// How many previews are open.
NSUInteger rv_preview_count(void);
// Whether a view of class `kind` is laid over Blood's in any window. Main thread only, as the two after it.
bool rv_is_mounted(Class kind);
bool rv_secret_field_is_mounted(void);
bool rv_text_pane_is_mounted(void);
// Whether the secret field has the keyboard, asked from any thread.
bool rv_secret_field_is_focused(void);

// Adds a dump that carries `req_id` and `reason` now, however soon after another. Main thread only. Answers false when
// tracing is off or the line could not be written.
bool rv_trace_dump_req(const char *req_id, const char *reason);
// Forgets all the recorder holds and gives back the signals it took, so that the next call reads the environment again.
void rv_trace_reset_for_test(void);
#endif
