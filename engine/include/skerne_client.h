/*
 * skerne_client.h: the C interface of Skerne's engine client, protocol v3.
 *
 * The app links libskerne_client and calls these functions; the engine runs as its own program
 * and the client speaks to it on its Unix socket.
 *
 * Rules every caller keeps:
 *
 * - Call skerne_client_init once before anything else, and skerne_client_deinit once at the end.
 * - Every function returns a SkerneStatus. code is SKERNE_OK on success; otherwise it names the
 *   failure, and message holds a short text the caller frees with skerne_buf_free. The status of
 *   one call never changes the status of another: there is no global error.
 * - A SkerneClient is a handle: an id the library checks on every call. A handle it never issued
 *   is refused with SKERNE_INVALID_HANDLE, one already closed with SKERNE_HANDLE_CLOSED.
 * - Text passed in is a SkerneStr: borrowed, read during the call only, not ended by a zero byte.
 * - Every SkerneBuf the library fills is owned by the caller and freed with skerne_buf_free, once.
 *   Freeing sets it to { NULL, 0 }; a buffer the library did not issue, or one freed already, is
 *   refused with SKERNE_INVALID_BUFFER.
 * - Ids are never 0: 0 in an id field of an output means "absent".
 * - One handle may be used from several threads. Calls on it are carried out one at a time,
 *   except skerne_engine_follow, which runs beside the other calls on its own connection and
 *   never holds up skerne_engine_snapshot while it waits.
 * - skerne_client_close and skerne_client_deinit may be called while another thread is in a call:
 *   that call is woken and returns a failure, and the handle is freed when it has returned.
 *   A call still waiting for its turn on the handle returns SKERNE_HANDLE_CLOSED without reaching
 *   the engine. skerne_client_deinit returns once every such call has. A call it woke returns its
 *   failure with no message: the library frees every buffer it holds as it stops. A handle is
 *   never issued twice, even across skerne_client_deinit and skerne_client_init.
 * - A handle's calls and reads are pinned to the history of the engine it opened on. Once the
 *   engine is rebuilt with a new history, none of them is carried out or answered in it: a call
 *   already written to the engine fails with SKERNE_OUTCOME_UNKNOWN, and every other call and
 *   read, then and after, with SKERNE_HISTORY_CHANGED. skerne_engine_follow and skerne_engine_snapshot
 *   are not pinned: they follow the engine into the new history, and the follow says
 *   SKERNE_FOLLOW_RESYNC with it, so the caller sees the rebuild. The handle stays open until the
 *   caller closes it with skerne_client_close; a new handle works in the new history.
 * - A call is sent again, with the same number, when the connection drops before its reply, and
 *   once more in a new session when the engine had evicted its session before reading it. It
 *   fails with SKERNE_OUTCOME_UNKNOWN when it may or may not have been carried out: the connection
 *   dropped every time, or the engine, when the call was sent again after a drop, had evicted
 *   its session or taken a later number of it, or what then answered at its socket was another
 *   version, another user or broke the protocol. The next call then goes in a new session.
 * - Answers are UTF-8 JSON objects whose first field is "v", the version of their form. A list
 *   is {"v":3,"rows":[...]}, every page of it: the library pages through the engine's answer.
 *   skerne_record_query answers with the stored record lines, one per line, each with its "v":
 *   the version of the record, 1, which records keep so that old ones stay readable.
 */

#ifndef SKERNE_CLIENT_H
#define SKERNE_CLIENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SKERNE_PROTOCOL_VERSION 3

/* Named failures. 1 to 34 are the engine's own, with the numbers of protocol v2. 13 and 18 name
   nothing, so no number ever names two failures. */
typedef enum SkerneErrorCode {
    SKERNE_OK = 0,
    SKERNE_ENGINE_UNREACHABLE = 1,
    SKERNE_VERSION_UNSUPPORTED = 2,
    SKERNE_UNAUTHENTICATED = 3,
    SKERNE_INVALID_INPUT = 4,
    SKERNE_SESSION_EVICTED = 5,
    SKERNE_NUMBER_TOO_LOW = 6,
    SKERNE_CONTENT_DIFFERS = 7,
    SKERNE_SOURCE_FULL = 8,
    SKERNE_TABLE_FULL = 9,
    SKERNE_RECORD_BEHIND = 10,
    SKERNE_OUTCOME_UNKNOWN = 11,
    SKERNE_NOT_ALLOWED = 12,
    SKERNE_DISK_TOO_SMALL = 14,
    SKERNE_UNKNOWN_COMPUTER = 15,
    SKERNE_INVALID_STATE = 16,
    SKERNE_OPERATION_UNDER_WAY = 17,
    SKERNE_COMPUTER_RUNNING = 19,
    SKERNE_INVALID_HOST = 20,
    SKERNE_DUPLICATE_SECRET_NAME = 21,
    SKERNE_EMPTY_HOSTS = 22,
    SKERNE_UNKNOWN_SECRET = 23,
    SKERNE_UNKNOWN_CHECKPOINT = 24,
    SKERNE_UNKNOWN_LINK = 25,
    SKERNE_PORT_BUSY = 26,
    SKERNE_EXPIRED = 27,
    SKERNE_UNKNOWN_PORT = 28,
    SKERNE_NOT_SUPPORTED_IN_MVP = 29,
    SKERNE_UNKNOWN_RECEIPT = 30,
    SKERNE_WRITE_FAILED = 31,
    SKERNE_STATE_DAMAGED = 32,
    SKERNE_LOG_DAMAGED = 33,
    SKERNE_DRIVER_FAILED = 34,

    /* The client's own. */
    SKERNE_INVALID_HANDLE = 1001,
    SKERNE_HANDLE_CLOSED = 1002,
    SKERNE_INVALID_ARGUMENT = 1003,
    SKERNE_OUT_OF_MEMORY = 1004,
    SKERNE_NOT_INITIALIZED = 1005,
    SKERNE_ALREADY_INITIALIZED = 1006,
    /* skerne_client_deinit found handles or buffers still open; it closed and freed them. */
    SKERNE_LEFT_OPEN = 1007,
    SKERNE_PROTOCOL_VIOLATION = 1008,
    SKERNE_INVALID_BUFFER = 1009,
    SKERNE_SOCKET_PATH_TOO_LONG = 1010,
    /* The engine was rebuilt with another history than the one the handle opened on: the
       caller closes the handle and opens a new one. */
    SKERNE_HISTORY_CHANGED = 1011
} SkerneErrorCode;

/* Borrowed text: read during the call only. */
typedef struct SkerneStr {
    const char *ptr;
    size_t len;
} SkerneStr;

/* Owned bytes: the caller frees them with skerne_buf_free. */
typedef struct SkerneBuf {
    uint8_t *ptr;
    size_t len;
} SkerneBuf;

typedef struct SkerneStatus {
    int32_t code; /* a SkerneErrorCode */
    SkerneBuf message;
} SkerneStatus;

typedef uint64_t SkerneClient;

typedef enum SkerneNetworkMode {
    SKERNE_NETWORK_OPEN = 1,
    SKERNE_NETWORK_LIMITED = 2,
    SKERNE_NETWORK_CLOSED = 3
} SkerneNetworkMode;

typedef enum SkernePortKind {
    SKERNE_PORT_ONESHOT_CALLBACK = 1,
    SKERNE_PORT_FORWARD = 2
} SkernePortKind;

typedef enum SkerneExportFormat {
    SKERNE_EXPORT_MARKDOWN = 1,
    SKERNE_EXPORT_JSONL = 2,
    SKERNE_EXPORT_BUNDLE = 3
} SkerneExportFormat;

/* What an accepted mutating call returns. A field the call does not fill is 0. */
typedef struct SkerneAccepted {
    uint64_t op;
    uint64_t computer;
    uint64_t secret;
    uint64_t checkpoint;
    uint64_t link;
    uint64_t port;
    uint16_t host_port;
    /* For skerne_secrets_add and skerne_secrets_attach: what the engine holds of the secret (its
     * name, its hosts, the placeholder a computer sees), as {"v":3,...}. Owned by the caller,
     * who frees it with skerne_buf_free. {NULL, 0} for every other call. */
    SkerneBuf details_json;
} SkerneAccepted;

/* An optional number: present is false when there is none. */
typedef struct SkerneOptI64 {
    bool present;
    int64_t value;
} SkerneOptI64;

typedef struct SkerneOptU32 {
    bool present;
    uint32_t value;
} SkerneOptU32;

typedef struct SkerneOptU64 {
    bool present;
    uint64_t value;
} SkerneOptU64;

/* Which record lines a query returns. */
typedef enum SkerneRecordIs {
    SKERNE_RECORD_ALL = 1,
    SKERNE_RECORD_FACT = 2,
    SKERNE_RECORD_REPORT = 3
} SkerneRecordIs;

/* Bits of the kinds of record lines, for skerne_record_query's kinds. */
#define SKERNE_RECORD_KIND_MODEL_CALL (1ull << 0)
#define SKERNE_RECORD_KIND_TOOL_CALL (1ull << 1)
#define SKERNE_RECORD_KIND_FILE_CHANGE (1ull << 2)
#define SKERNE_RECORD_KIND_HOST_REACHED (1ull << 3)
#define SKERNE_RECORD_KIND_CONTROL (1ull << 4)
#define SKERNE_RECORD_KIND_GAP (1ull << 5)
#define SKERNE_RECORD_KIND_REPORT (1ull << 6)

typedef enum SkerneFollowKind {
    /* Nothing new before the time ran out. */
    SKERNE_FOLLOW_NONE = 0,
    /* Whole inputs' events were applied; events_json lists them. */
    SKERNE_FOLLOW_EVENTS = 1,
    /* The client started again from the whole state; read it with skerne_engine_snapshot. */
    SKERNE_FOLLOW_RESYNC = 2
} SkerneFollowKind;

typedef struct SkerneFollow {
    int32_t kind; /* a SkerneFollowKind */
    /* The history and the event number the client's state is now at. */
    uint64_t history_hi;
    uint64_t history_lo;
    uint64_t seq;
    uint32_t events;
    SkerneBuf events_json;
} SkerneFollow;

/* Start and stop. */
SkerneStatus skerne_client_init(void);
SkerneStatus skerne_client_deinit(void);
/* Frees a buffer the library filled, and sets it to { NULL, 0 }. */
SkerneStatus skerne_buf_free(SkerneBuf *buf);

/* Connects to the engine whose data directory is data_dir, and opens a session. */
SkerneStatus skerne_client_open(SkerneStr data_dir, SkerneClient *out);
SkerneStatus skerne_client_close(SkerneClient client);

/* engine */
SkerneStatus skerne_engine_status(SkerneClient client, SkerneBuf *out_json);
/* The whole state the client holds, as {"v":3,"history":...,"seq":...,...}. skerne_engine_follow
 * then hands out every event after it, in order, or SKERNE_FOLLOW_RESYNC. */
SkerneStatus skerne_engine_snapshot(SkerneClient client, SkerneBuf *out_json);
/* Waits up to timeout_ms (-1: no limit; below -1: SKERNE_INVALID_ARGUMENT) for the engine's next
 * events, and applies them. events_json is {"v":3,"events":[...]}. SKERNE_FOLLOW_RESYNC means the
 * client's state is not the one last handed out (the first follow before any snapshot, a rebuilt
 * engine, events that could not be handed out): read it again with skerne_engine_snapshot. */
SkerneStatus skerne_engine_follow(SkerneClient client, int32_t timeout_ms, SkerneFollow *out);

/* computers */
SkerneStatus skerne_computers_setup(SkerneClient client, SkerneStr name, int32_t network_mode, SkerneAccepted *out);
SkerneStatus skerne_computers_list(SkerneClient client, SkerneBuf *out_json);
SkerneStatus skerne_computers_get(SkerneClient client, uint64_t computer, SkerneBuf *out_json);
SkerneStatus skerne_computers_start(SkerneClient client, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_computers_stop(SkerneClient client, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_computers_pause(SkerneClient client, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_computers_resume(SkerneClient client, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_computers_drop(SkerneClient client, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_computers_ssh_info(SkerneClient client, uint64_t computer, SkerneBuf *out_json);

/* network */
SkerneStatus skerne_network_set_mode(SkerneClient client, uint64_t computer, int32_t mode, SkerneAccepted *out);
SkerneStatus skerne_network_allow_host(SkerneClient client, uint64_t computer, SkerneStr host, SkerneAccepted *out);
SkerneStatus skerne_network_revoke_host(SkerneClient client, uint64_t computer, SkerneStr host, SkerneAccepted *out);
SkerneStatus skerne_network_list_hosts(SkerneClient client, uint64_t computer, SkerneBuf *out_json);

/* secrets. skerne_secrets_add wipes value_len bytes at value before it returns, whatever the
 * outcome: the caller's copy of the secret is gone once the call is made. */
SkerneStatus skerne_secrets_add(SkerneClient client, SkerneStr name, const SkerneStr *allowed_hosts, size_t allowed_hosts_len,
                            uint8_t *value, size_t value_len, SkerneAccepted *out);
SkerneStatus skerne_secrets_list(SkerneClient client, SkerneBuf *out_json);
SkerneStatus skerne_secrets_attach(SkerneClient client, uint64_t secret, uint64_t computer, SkerneStr env_var, SkerneAccepted *out);
SkerneStatus skerne_secrets_detach(SkerneClient client, uint64_t secret, uint64_t computer, SkerneAccepted *out);
SkerneStatus skerne_secrets_delete(SkerneClient client, uint64_t secret, SkerneAccepted *out);

/* checkpoints. A label of length 0 with a NULL ptr is no label. */
SkerneStatus skerne_checkpoints_create(SkerneClient client, uint64_t computer, SkerneStr label, SkerneAccepted *out);
SkerneStatus skerne_checkpoints_list(SkerneClient client, uint64_t computer, SkerneBuf *out_json);
SkerneStatus skerne_checkpoints_restore(SkerneClient client, uint64_t computer, uint64_t checkpoint, SkerneAccepted *out);
SkerneStatus skerne_checkpoints_fork(SkerneClient client, uint64_t computer, uint64_t checkpoint, SkerneStr name, SkerneAccepted *out);
SkerneStatus skerne_checkpoints_diff(SkerneClient client, uint64_t computer, uint64_t from, uint64_t to, SkerneBuf *out_json);

/* links */
SkerneStatus skerne_links_list_pending(SkerneClient client, SkerneBuf *out_json);
SkerneStatus skerne_links_approve(SkerneClient client, uint64_t link, SkerneAccepted *out);
SkerneStatus skerne_links_deny(SkerneClient client, uint64_t link, SkerneAccepted *out);

/* ports. computer 0 lists the ports of every computer. */
SkerneStatus skerne_ports_list(SkerneClient client, uint64_t computer, SkerneBuf *out_json);
SkerneStatus skerne_ports_open(SkerneClient client, uint64_t computer, uint16_t guest_port, int32_t kind, SkerneAccepted *out);
SkerneStatus skerne_ports_close(SkerneClient client, uint64_t port, SkerneAccepted *out);

/* record. computer 0 reads the engine's own record, which holds every event. */
/* Every matching line, page after page, as stored, one per line. kinds not present is every
 * kind; is is a SkerneRecordIs; a limit of 0 is no line. after_seq present is only the lines whose
 * seq is past it: a reader that holds the lines up to one seq reads the rest with it, whatever
 * the times of the lines, since the wall clock can step back while seq never does. */
SkerneStatus skerne_record_query(SkerneClient client, uint64_t computer, SkerneOptI64 since_ns, SkerneOptI64 until_ns, SkerneOptU64 kinds,
                             int32_t is, SkerneOptU32 limit, SkerneOptU64 after_seq, SkerneBuf *out_jsonl);
/* skerne_record_query, page by page: on_page gets the lines of each page that holds any, as
 * stored, one per line, each ending in a newline, as the engine answers them, so the caller holds
 * one page at a time and never the whole record. (lines, len) is the library's, and only for the
 * call: copy what is kept. on_page runs while the call holds the handle and must not call the
 * library with the same client. A failure after some pages returns its status: the pages handed
 * out before it belong to no whole answer, and the caller drops them. on_page NULL is
 * SKERNE_INVALID_ARGUMENT, and no page is read. */
typedef void (*SkerneRecordPageFn)(const char *lines, size_t len, void *ctx);
SkerneStatus skerne_record_query_pages(SkerneClient client, uint64_t computer, SkerneOptI64 since_ns, SkerneOptI64 until_ns,
                                   SkerneOptU64 kinds, int32_t is, SkerneOptU32 limit, SkerneOptU64 after_seq,
                                   SkerneRecordPageFn on_page, void *ctx);
SkerneStatus skerne_record_head(SkerneClient client, uint64_t computer, SkerneBuf *out_json);
SkerneStatus skerne_record_verify(SkerneClient client, uint64_t computer, SkerneBuf *out_json);

/* receipts. A receipt is named by the checkpoint that ends it.
 *
 * skerne_receipts_get_between and skerne_receipts_export_between: the span from checkpoint from to
 * checkpoint to, taken of computer. from is taken of computer before to, or of a computer that
 * computer descends from by forks, at any depth, at or before the checkpoint the fork on the way
 * down was made from; that computer may have been dropped since. Any other from, such as one of
 * a sibling or one taken of an ancestor after the fork, is refused with SKERNE_UNKNOWN_CHECKPOINT.
 *
 * skerne_receipts_export and skerne_receipts_export_between: with an empty dest_path, out holds the
 * exported Markdown or JSON lines. With dest_path, the engine writes the export there and out is
 * {"v":3,"kind":"written","data":"<dest_path>"}: a file for Markdown and JSON lines, a directory
 * for a bundle, which needs dest_path and holds receipt.md, record.jsonl with include_record, and
 * diffs.json ({"v":2,"diffs":[...]}) with include_diffs. A bundle is made beside dest_path and
 * put in place in one step. A directory already at dest_path is replaced only when it is empty
 * or holds an earlier bundle: receipt.md, perhaps record.jsonl and diffs.json, each a regular
 * file, and nothing else. Any other directory is left as it is and the call is refused with
 * SKERNE_NOT_ALLOWED. dest_path is absolute, passes through no symbolic link, names no "." or
 * "..", and is not inside the engine's data directory. An export written to a file is not sent
 * again after the connection drops: the call fails with SKERNE_OUTCOME_UNKNOWN. */
SkerneStatus skerne_receipts_list(SkerneClient client, uint64_t computer, SkerneOptI64 since_ns, SkerneOptI64 until_ns, SkerneBuf *out_json);
SkerneStatus skerne_receipts_get(SkerneClient client, uint64_t receipt, SkerneBuf *out_json);
SkerneStatus skerne_receipts_get_between(SkerneClient client, uint64_t computer, uint64_t from, uint64_t to, SkerneBuf *out_json);
SkerneStatus skerne_receipts_export(SkerneClient client, uint64_t receipt, int32_t format, bool include_record, bool include_diffs,
                                SkerneStr dest_path, SkerneBuf *out);
SkerneStatus skerne_receipts_export_between(SkerneClient client, uint64_t computer, uint64_t from, uint64_t to, int32_t format,
                                        bool include_record, bool include_diffs, SkerneStr dest_path, SkerneBuf *out);

#ifdef __cplusplus
}
#endif

#endif /* SKERNE_CLIENT_H */
