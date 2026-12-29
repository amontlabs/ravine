// Dev-only macOS hot-reload host controller C ABI.
//
// Linked ONLY into the dev `--export-rt` host binary (`RavineBloodDev.app`), never into production
// `RavineBlood.app`. Every symbol uses the `ravine_mac_` prefix so `ui-blood/package.blood`'s
// existing `ffi.symbols: ["ravine_presenter_*", "ravine_mac_*"]` allowlist covers them unchanged.
//
// Byte-buffer parameters use `(const uint8_t *ptr, size_t len)` / `(uint8_t *out, size_t cap)`
// matching Blood's `[u8]` / `mut [u8]` FFI slice ABI and `mac/ravine_mac.h`.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Commands returned by `ravine_mac_hot_poll_cmd()`.
enum {
    RAVINE_HOT_CMD_NONE = 0,
    RAVINE_HOT_CMD_RELOAD = 1,
    RAVINE_HOT_CMD_MATERIALS = 2,
    RAVINE_HOT_CMD_CHECKPOINT = 3,
    RAVINE_HOT_CMD_TOAST = 4,
    RAVINE_HOT_CMD_QUERY = 5,
};

// Exit codes returned by the hot-reloaded dylib's `@export("ravine_mac_hot_run")` entry point.
enum {
    RAVINE_HOT_EXIT_QUIT = 0,
    RAVINE_HOT_EXIT_RELOAD = 10,
    RAVINE_HOT_EXIT_CHECKPOINT = 11,
};

// Safety bounds enforced by the dev hot-reload host.
enum {
    RAVINE_HOT_MAX_DETACHED = 8,
    RAVINE_HOT_MAX_HANDOFF_BYTES = 8 * 1024 * 1024,   // 8 MiB
    RAVINE_HOT_MAX_MORPH_BYTES = 2 * 1024 * 1024,     // 2 MiB per window
    RAVINE_HOT_MAX_METALLIB_BYTES = 16 * 1024 * 1024, // 16 MiB
    RAVINE_HOT_MAX_CMD_LINE = 4096,
    RAVINE_HOT_MAX_TOAST_BYTES = 1024,
    RAVINE_HOT_MAX_REQ_BYTES = 64,
    RAVINE_HOT_MAX_QUERIES = 8,                       // queries that wait for a poll
    RAVINE_HOT_MAX_REPLY_BYTES = 512 * 1024,          // 512 KiB
};

// Control channel (`RAVINE_HOT_CTL_FD` or Unix domain socket `RAVINE_HOT_CTL_SOCK`).
// Returns the non-blocking pollable FD for Blood's `sh.fd(...)`, or -1 if disconnected/inactive.
int32_t ravine_mac_hot_fd(void);

// Drains available bytes from the control channel, parses complete newline-delimited commands,
// updates pending paths/toast/queries, and pops one `RAVINE_HOT_CMD_*` code per call (loop until NONE).
//
// `dump <req_id>` never reaches Blood: the flight recorder answers it here, and stderr then has
// `[ravine-hot] dump_confirmed req=<req_id>`, or `dump_failed` when tracing is off or its file is refused.
// `query <req_id> <verb>` (`lint`, `a11y`, `metrics` or `dump`) is a `RAVINE_HOT_CMD_QUERY` for each query,
// in the order they came. A `req_id` is 1 to 64 of `A-Z a-z 0-9 _ -`; a line that is not so is refused.
uint32_t ravine_mac_hot_poll_cmd(void);

// Copies `<req_id> <verb>` of the query that the last `RAVINE_HOT_CMD_QUERY` stands for. Returns the byte
// length written: 0 when there is none, or when `cap` is shorter.
uint64_t ravine_mac_hot_query(uint8_t *out, size_t cap);

// Answers a query: writes `[ravine-hot] query_reply <json>` to stderr as one line, whatever `json` has in it.
// Its line ends are left out, and what a reader could take for one inside a string is escaped. Returns 1 when
// the line was written, 0 when `json` is empty or longer than `RAVINE_HOT_MAX_REPLY_BYTES`.
uint32_t ravine_mac_hot_reply(const uint8_t *json, size_t len);

// Returns the generation number of the currently loaded dylib (1, 2, ...), or 0 before host_main loads one.
uint32_t ravine_mac_hot_generation(void);

// Says that generation `gen` has drawn its first frame: `[ravine-hot] frame_ready gen=<gen>` on stderr.
// Pass 0 to use the host's current `ravine_mac_hot_generation()`. Call it on any frame: it is said once
// for a generation, and never for one older than the last.
void ravine_mac_hot_frame_ready(uint32_t gen);

// Copies the latest dev toast UTF-8 text into `out[0..cap]`, truncating on a valid UTF-8 boundary
// if `cap` is smaller than the stored message. Returns the byte length written (0 if empty or null).
uint64_t ravine_mac_hot_toast(uint8_t *out, size_t cap);

// Resident `RavinePresenter` handle preserved across dylib reloads (0 when none open).
uint64_t ravine_mac_hot_presenter_get(void);
void ravine_mac_hot_presenter_set(uint64_t presenter);

// Resident Metal materials-ready flag preserved across dylib reloads (0 or 1).
uint32_t ravine_mac_hot_materials_ready(void);
void ravine_mac_hot_set_materials_ready(uint32_t ready);

// Reads the pending `.metallib` file (confined inside `RAVINE_HOT_GEN_DIR` when set, <= 16 MiB),
// registers all 3 Ravine material slots via `rv_register_materials_metallib(host, bytes, len)`,
// sets `materials_ready = 1` on success, and returns 1 on success or 0 on failure.
uint32_t ravine_mac_hot_reload_materials(uint64_t host);

// BUI1 handoff buffer preserved in RAM across reloads and atomically checkpointed (mode 0600,
// write + fsync + rename) to `RAVINE_HOT_STATE_FILE` when set. On first cold-start query, if RAM
// is empty and `RAVINE_HOT_STATE_FILE` holds a valid owner-only `BUI1` file, it is auto-loaded.
uint64_t ravine_mac_hot_handoff_len(void);

// Copies the staged handoff bytes into `out[0..cap]` when `cap >= len`, clears the in-RAM buffer
// after taking, and returns the byte count written (0 if empty or `cap < len`, preserving the RAM
// buffer when `cap < len` so the caller may resize and retry).
uint64_t ravine_mac_hot_take_handoff(uint8_t *out, size_t cap);

// Stores `data[0..len]` in RAM (clearing RAM when `len == 0`) and atomically checkpoints to
// `RAVINE_HOT_STATE_FILE` (or one-shot `checkpoint <path>`) when `len > 0` and configured.
// Returns 1 on success, 0 on invalid args, OOM, or disk checkpoint write failure.
uint32_t ravine_mac_hot_put_handoff(const uint8_t *data, size_t len);

// Detached live window handles + encoded `MorphSnapshot` blobs preserved across dylib reloads
// (up to `RAVINE_HOT_MAX_DETACHED` slots; duplicate `win_id` replaces in place).
void ravine_mac_hot_detached_clear(void);
uint32_t ravine_mac_hot_detached_put(
    uint32_t win_id, uint64_t handle, uint32_t visible, float width, float height, uint32_t focused,
    const uint8_t *morph, size_t morph_len);
uint32_t ravine_mac_hot_detached_count(void);
uint32_t ravine_mac_hot_detached_win_id(uint32_t idx);
uint64_t ravine_mac_hot_detached_handle(uint32_t idx);
uint32_t ravine_mac_hot_detached_visible(uint32_t idx);
float ravine_mac_hot_detached_width(uint32_t idx);
float ravine_mac_hot_detached_height(uint32_t idx);
uint32_t ravine_mac_hot_detached_focused(uint32_t idx);
uint64_t ravine_mac_hot_detached_morph_len(uint32_t idx);
uint64_t ravine_mac_hot_detached_morph_copy(uint32_t idx, uint8_t *out, size_t cap);

// Host reload loop entry point called by `.blood-dev/host/src/main.blood`.
// Loads `RAVINE_HOT_INITIAL_DYLIB`, resolves `ravine_mac_hot_run`, and loops on
// `RAVINE_HOT_EXIT_RELOAD`. Returns 0 on clean quit (`RAVINE_HOT_EXIT_QUIT`) or checkpoint
// (`RAVINE_HOT_EXIT_CHECKPOINT`), non-zero on unrecoverable failure.
int32_t ravine_mac_hot_host_main(void);

// Resets all in-process hot-host state and closes any open control FD (for native unit tests).
void ravine_mac_hot_reset(void);

#ifdef __cplusplus
}
#endif
