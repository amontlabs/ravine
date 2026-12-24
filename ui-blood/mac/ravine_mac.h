// The parts of Ravine's window that only macOS can draw or answer, called from Blood.
//
// Every function runs on the main thread. Text is UTF-8, given as a pointer and a length and copied
// before the call returns. `host` is Blood's window handle; a window with no NSWindow (a headless one)
// is left alone. A function that answers `uint32_t` answers 0 when it did nothing.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// What ravine_mac_poll_event answers, and what `arg` holds with it.
enum {
    RAVINE_MAC_NONE = 0,
    RAVINE_MAC_APPEARANCE = 1,     // RAVINE_MAC_DARK and the bits after it: how the app must look now
    RAVINE_MAC_REOPEN = 2,         // the Dock icon was clicked
    RAVINE_MAC_QUIT = 3,           // 1 when the Mac logs out, restarts or shuts down; wants ravine_mac_answer_quit
    RAVINE_MAC_STATUS_ITEM = 4,    // the menu bar item was clicked
    RAVINE_MAC_SECRET_KEY = 5,     // Return 13, Escape 27, Tab 9 or Shift-Tab 25 in the secret field
    RAVINE_MAC_SECRET_FOCUS = 6,   // 1 when the secret field takes the keyboard, 0 when it lets it go
    RAVINE_MAC_SECRET_LINES = 7,   // text of several lines was pasted in the secret field, and left out
    RAVINE_MAC_PANE_KEY = 8,       // Escape 27, Tab 9 or Shift-Tab 25 in the text pane
    RAVINE_MAC_PREVIEW_CLOSED = 9, // the `preview` whose window the person closed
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
// an event arrives while none waits: read that byte first, then poll until RAVINE_MAC_NONE.
uint32_t ravine_mac_poll_event(uint64_t *arg);

// Registers every font file of the folder for this process, and answers how many it has.
uint32_t ravine_mac_register_fonts(const uint8_t *dir, size_t dir_len);

// Puts rv_raised, rv_recess and rv_ridge in material slots 1, 2 and 3. Call it after the first frame:
// the first run on a Mac compiles them, for about a quarter of a second.
uint32_t ravine_mac_register_materials(uint64_t host);

// Makes the title bar 40 points tall, and keeps the window's frame from one run to the next.
uint32_t ravine_mac_configure_main_window(uint64_t host);

// Adds Ravine's menus to Blood's and starts sending events, the first of which is
// RAVINE_MAC_APPEARANCE. Call it once Blood has opened a window. `wake_fd` is the write end of a pipe; it
// is duplicated and made non-blocking. Called again, this only replaces the descriptor (-1 for none). It
// answers 0, and keeps the descriptor it had, when `wake_fd` cannot be duplicated.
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

// Rounds the panel's corners and hangs it under the menu bar item. Call it each time the panel shows.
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

// The read-only text pane, placed as the secret field is, and as tall as the window lets it. `mono` text
// keeps its lines and scrolls sideways; other text wraps.
void ravine_mac_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark);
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

#ifdef __OBJC__
#import <AppKit/AppKit.h>

// Blood's own C interface (pkg/ui/mac/ui_abi.h).
void *blood_mac_nswindow(uint64_t host);
uint32_t blood_mac_register_material(
    uint64_t host, uint32_t slot, const char *msl_src, uint64_t msl_len, const char *fn_name, uint64_t fn_len);

// Shared by the files of this folder.
// Says whether the event is in the queue.
bool rv_push(uint32_t kind, uint64_t arg);
NSString *rv_text(const uint8_t *bytes, size_t len);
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
#endif
