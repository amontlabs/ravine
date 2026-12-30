/*
 * ravine_client.h: the C interface of Ravine's engine client, protocol v10.
 *
 * The app links libravine_client and calls these functions; the engine runs as its own program
 * and the client speaks to it on its Unix socket.
 *
 * Rules every caller keeps:
 *
 * - Call ravine_client_init once before anything else, and ravine_client_deinit once at the end.
 *   A function whose comment says it needs no ravine_client_init, such as
 *   ravine_extension_manifest_read, needs neither: it reaches no engine, and ravine_buf_free
 *   takes back the buffers it fills whether the library is started or not.
 *   ravine_client_deinit neither frees them nor counts them as left open.
 * - Every function returns a RavineStatus. code is RAVINE_OK on success; otherwise it names the
 *   failure, and message holds a short text the caller frees with ravine_buf_free. The status of
 *   one call never changes the status of another: there is no global error.
 * - A RavineClient is a handle: an id the library checks on every call. A handle it never issued
 *   is refused with RAVINE_INVALID_HANDLE, one already closed with RAVINE_HANDLE_CLOSED.
 * - Text passed in is a RavineStr: borrowed, read during the call only, not ended by a zero byte.
 * - Every RavineBuf the library fills is owned by the caller and freed with ravine_buf_free, once.
 *   Freeing sets it to { NULL, 0 }; a buffer the library did not issue, or one freed already, is
 *   refused with RAVINE_INVALID_BUFFER.
 * - Ids are never 0: 0 in an id field of an output means "absent".
 * - One handle may be used from several threads. Calls on it are carried out one at a time,
 *   except ravine_engine_follow, which runs beside the other calls on its own connection and
 *   never holds up ravine_engine_snapshot while it waits.
 * - ravine_client_close and ravine_client_deinit may be called while another thread is in a call:
 *   that call is woken and returns a failure, and the handle is freed when it has returned.
 *   A call still waiting for its turn on the handle returns RAVINE_HANDLE_CLOSED without reaching
 *   the engine. ravine_client_deinit returns once every such call has. A call it woke returns its
 *   failure with no message: the library frees every buffer it holds as it stops. A handle is
 *   never issued twice, even across ravine_client_deinit and ravine_client_init.
 * - A handle's calls and reads are pinned to the history of the engine it opened on. Once the
 *   engine is rebuilt with a new history, none of them is carried out or answered in it: a call
 *   already written to the engine fails with RAVINE_OUTCOME_UNKNOWN, and every other call and
 *   read, then and after, with RAVINE_HISTORY_CHANGED. ravine_engine_follow and ravine_engine_snapshot
 *   are not pinned: they follow the engine into the new history, and the follow says
 *   RAVINE_FOLLOW_RESYNC with it, so the caller sees the rebuild. The handle stays open until the
 *   caller closes it with ravine_client_close; a new handle works in the new history.
 * - A call is sent again, with the same number, when the connection drops before its reply, and
 *   once more in a new session when the engine had evicted its session before reading it. It
 *   fails with RAVINE_OUTCOME_UNKNOWN when it may or may not have been carried out: the connection
 *   dropped every time, or the engine, when the call was sent again after a drop, had evicted
 *   its session or taken a later number of it, or what then answered at its socket was another
 *   version, another user or broke the protocol. The next call then goes in a new session.
 * - Answers are UTF-8 JSON objects whose first field is "v", the version of their form. A list
 *   is {"v":10,"rows":[...]}, every page of it: the library pages through the engine's answer.
 *   ravine_record_query answers with the stored record lines, one per line, each with its "v":
 *   the version of the record, 1, which records keep so that old ones stay readable.
 */

#ifndef RAVINE_CLIENT_H
#define RAVINE_CLIENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RAVINE_PROTOCOL_VERSION 10

/* Named failures. 1 to 57 are the engine's own: 1 to 34 with the numbers of protocol v2. 13 and 18
   name nothing, so no number ever names two failures. */
typedef enum RavineErrorCode {
    RAVINE_OK = 0,
    RAVINE_ENGINE_UNREACHABLE = 1,
    RAVINE_VERSION_UNSUPPORTED = 2,
    RAVINE_UNAUTHENTICATED = 3,
    RAVINE_INVALID_INPUT = 4,
    RAVINE_SESSION_EVICTED = 5,
    RAVINE_NUMBER_TOO_LOW = 6,
    RAVINE_CONTENT_DIFFERS = 7,
    RAVINE_SOURCE_FULL = 8,
    RAVINE_TABLE_FULL = 9,
    RAVINE_RECORD_BEHIND = 10,
    RAVINE_OUTCOME_UNKNOWN = 11,
    RAVINE_NOT_ALLOWED = 12,
    RAVINE_DISK_TOO_SMALL = 14,
    RAVINE_UNKNOWN_COMPUTER = 15,
    RAVINE_INVALID_STATE = 16,
    RAVINE_OPERATION_UNDER_WAY = 17,
    RAVINE_COMPUTER_RUNNING = 19,
    RAVINE_INVALID_HOST = 20,
    RAVINE_DUPLICATE_SECRET_NAME = 21,
    RAVINE_EMPTY_HOSTS = 22,
    RAVINE_UNKNOWN_SECRET = 23,
    RAVINE_UNKNOWN_CHECKPOINT = 24,
    RAVINE_UNKNOWN_LINK = 25,
    RAVINE_PORT_BUSY = 26,
    RAVINE_EXPIRED = 27,
    RAVINE_UNKNOWN_PORT = 28,
    RAVINE_NOT_SUPPORTED_IN_MVP = 29,
    RAVINE_UNKNOWN_RECEIPT = 30,
    RAVINE_WRITE_FAILED = 31,
    RAVINE_STATE_DAMAGED = 32,
    RAVINE_LOG_DAMAGED = 33,
    RAVINE_DRIVER_FAILED = 34,
    RAVINE_CHANGED_SINCE_SHOWN = 35,
    RAVINE_UNKNOWN_EXTENSION = 36,
    RAVINE_SHIPPED_WITH_RAVINE = 37,
    RAVINE_EXTENSION_ENABLED = 38,
    RAVINE_MANIFEST_REFUSED = 39,
    RAVINE_ALREADY_IMPORTED = 40,
    RAVINE_EXTENSION_INSTALLED = 41,
    RAVINE_EXTENSION_NOT_INSTALLED = 42,
    RAVINE_RULE_ID_TAKEN = 45,
    RAVINE_UNKNOWN_PANEL = 43,
    RAVINE_PANEL_REFUSED = 44,
    /* An import's failures: the file or folder on your Mac cannot be read; something is already
       at the destination in the computer; there is too much to copy; a file changed while it
       was copied; the computer's disk has too little room; what was named is itself left out
       by the import's filters. Nothing is placed after any of them. */
    RAVINE_SOURCE_UNREADABLE = 46,
    RAVINE_DESTINATION_EXISTS = 47,
    RAVINE_IMPORT_TOO_LARGE = 48,
    RAVINE_SOURCE_CHANGED = 49,
    RAVINE_GUEST_DISK_FULL = 50,
    RAVINE_NOTHING_TO_IMPORT = 51,
    RAVINE_INVALID_PORT = 52,
    RAVINE_SERVICE_GRANTED = 53,
    RAVINE_UNKNOWN_SERVICE = 54,
    RAVINE_ONCE_ONLY = 55,
    /* The range overlaps a range of ports already pre-granted on the computer. */
    RAVINE_PORT_GRANT_OVERLAPS = 56,
    /* No pre-grant of the computer is exactly this range. */
    RAVINE_UNKNOWN_PORT_GRANT = 57,

    /* The client's own. */
    RAVINE_INVALID_HANDLE = 1001,
    RAVINE_HANDLE_CLOSED = 1002,
    RAVINE_INVALID_ARGUMENT = 1003,
    RAVINE_OUT_OF_MEMORY = 1004,
    RAVINE_NOT_INITIALIZED = 1005,
    RAVINE_ALREADY_INITIALIZED = 1006,
    /* ravine_client_deinit found handles or buffers still open; it closed and freed them. */
    RAVINE_LEFT_OPEN = 1007,
    RAVINE_PROTOCOL_VIOLATION = 1008,
    RAVINE_INVALID_BUFFER = 1009,
    RAVINE_SOCKET_PATH_TOO_LONG = 1010,
    /* The engine was rebuilt with another history than the one the handle opened on: the
       caller closes the handle and opens a new one. */
    RAVINE_HISTORY_CHANGED = 1011,
    /* The answer is longer than the buffer it was to be written in. */
    RAVINE_BUFFER_TOO_SMALL = 1012
} RavineErrorCode;

/* Borrowed text: read during the call only. */
typedef struct RavineStr {
    const char *ptr;
    size_t len;
} RavineStr;

/* Owned bytes: the caller frees them with ravine_buf_free. */
typedef struct RavineBuf {
    uint8_t *ptr;
    size_t len;
} RavineBuf;

typedef struct RavineStatus {
    int32_t code; /* a RavineErrorCode */
    RavineBuf message;
} RavineStatus;

typedef uint64_t RavineClient;

typedef enum RavineNetworkMode {
    RAVINE_NETWORK_OPEN = 1,
    RAVINE_NETWORK_LIMITED = 2,
    RAVINE_NETWORK_CLOSED = 3
} RavineNetworkMode;

/* What a port of your Mac reaches: a sign-in's callback, one port of the computer, or the
 * computer's preview, opened with guest_port 0. */
typedef enum RavinePortKind {
    RAVINE_PORT_ONESHOT_CALLBACK = 1,
    RAVINE_PORT_FORWARD = 2,
    RAVINE_PORT_PREVIEW = 3
} RavinePortKind;

typedef enum RavineRuleAction {
    RAVINE_RULE_ALLOW = 1,
    RAVINE_RULE_HOLD = 2,
    RAVINE_RULE_DENY = 3
} RavineRuleAction;

/* Which tools of a model call a tool rule matches (tools-the-provider-runs). */
typedef enum RavineToolMatch {
    RAVINE_TOOL_NONE = 1,
    RAVINE_TOOL_ANY = 2,
    RAVINE_TOOL_EQUALS = 3,
    RAVINE_TOOL_VERSIONED_PREFIX = 4
} RavineToolMatch;

/* How a service rule compares the field of a call's JSON body with each of its values. */
typedef enum RavineFieldOp {
    RAVINE_FIELD_EQUALS = 1,
    RAVINE_FIELD_PREFIX = 2,
    RAVINE_FIELD_SUFFIX = 3
} RavineFieldOp;

typedef enum RavineAskAction {
    RAVINE_ASK_ALLOW_ONCE = 1,
    RAVINE_ASK_ALLOW_AND_ADD = 2,
    RAVINE_ASK_DENY = 3,
    RAVINE_ASK_ALWAYS_DENY = 4
} RavineAskAction;

typedef enum RavineExportFormat {
    RAVINE_EXPORT_MARKDOWN = 1,
    RAVINE_EXPORT_JSONL = 2,
    RAVINE_EXPORT_BUNDLE = 3
} RavineExportFormat;

/* The screen a panel is shown on. 0, for ravine_panels_list, is every screen. */
typedef enum RavinePanelWhere {
    RAVINE_PANEL_ALL = 0,
    RAVINE_PANEL_TRAFFIC = 1,
    RAVINE_PANEL_COMPUTER = 2,
    RAVINE_PANEL_OVERVIEW = 3
} RavinePanelWhere;

/* What ravine_text_check checks a text as. */
typedef enum RavineTextKind {
    RAVINE_TEXT_ENV_VAR = 1,
    /* The port of your Mac a service is granted on, and a service's name. */
    RAVINE_TEXT_SERVICE_PORT = 2,
    RAVINE_TEXT_SERVICE_NAME = 3,
    /* The method, the path (empty for none) and a field's key or value of a rule. */
    RAVINE_TEXT_RULE_METHOD = 4,
    RAVINE_TEXT_RULE_PATH = 5,
    RAVINE_TEXT_RULE_FIELD = 6,
    /* The tool of a held line, when RAVINE_ASK_ALWAYS_DENY denies that tool alone: refused, it denies
     * every tool of the host. */
    RAVINE_TEXT_NAMED_TOOL = 7,
    /* RavineImportSpec's dest. */
    RAVINE_TEXT_GUEST_PATH = 8,
    /* The ports of a pre-grant: "3000", or "5170-5180", or with an en dash. */
    RAVINE_TEXT_PORT_RANGE = 9,
    /* A link whose host, as it reads, is the one a browser opens. Of any other, show only the link. */
    RAVINE_TEXT_LINK = 10
} RavineTextKind;

/* What to copy from your Mac into a computer, once: source is an absolute path on your Mac, dest
 * a path relative to the computer user's home (names separated by '/', none empty, "." or "..",
 * none starting with '-', not under ".ravine"). Git-ignored files and env files (.env, .env.*,
 * .envrc) are left on your Mac unless asked for; SSH Git remotes are rewritten to HTTPS in the
 * copy only when https_remotes is set. */
typedef struct RavineImportSpec {
    RavineStr source;
    RavineStr dest;
    bool include_ignored;
    bool include_env;
    bool https_remotes;
} RavineImportSpec;

/* What an accepted mutating call returns. A field the call does not fill is 0. */
typedef struct RavineAccepted {
    uint64_t op;
    uint64_t computer;
    uint64_t secret;
    uint64_t checkpoint;
    uint64_t link;
    uint64_t port;
    uint16_t host_port;
    /* For ravine_secrets_add and ravine_secrets_attach: what the engine holds of the secret (its
     * name, its hosts, the placeholder a computer sees), as {"v":10,...}. Owned by the caller,
     * who frees it with ravine_buf_free. {NULL, 0} for every other call. */
    RavineBuf details_json;
} RavineAccepted;

/* An optional number: present is false when there is none. */
typedef struct RavineOptI64 {
    bool present;
    int64_t value;
} RavineOptI64;

typedef struct RavineOptU32 {
    bool present;
    uint32_t value;
} RavineOptU32;

typedef struct RavineOptU64 {
    bool present;
    uint64_t value;
} RavineOptU64;

/* Which record lines a query returns. */
typedef enum RavineRecordIs {
    RAVINE_RECORD_ALL = 1,
    RAVINE_RECORD_FACT = 2,
    RAVINE_RECORD_REPORT = 3
} RavineRecordIs;

/* Bits of the kinds of record lines, for ravine_record_query's kinds. */
#define RAVINE_RECORD_KIND_MODEL_CALL (1ull << 0)
#define RAVINE_RECORD_KIND_TOOL_CALL (1ull << 1)
#define RAVINE_RECORD_KIND_FILE_CHANGE (1ull << 2)
#define RAVINE_RECORD_KIND_HOST_REACHED (1ull << 3)
#define RAVINE_RECORD_KIND_CONTROL (1ull << 4)
/* Lines that say something may be missing. A disk_gap line whose reason is no loss
 * (ravine_record_disk_gap_is_loss) is one of RAVINE_RECORD_KIND_CONTROL. */
#define RAVINE_RECORD_KIND_GAP (1ull << 5)
#define RAVINE_RECORD_KIND_REPORT (1ull << 6)

typedef enum RavineFollowKind {
    /* Nothing new before the time ran out. */
    RAVINE_FOLLOW_NONE = 0,
    /* Whole inputs' events were applied; events_json lists them. */
    RAVINE_FOLLOW_EVENTS = 1,
    /* The client started again from the whole state; read it with ravine_engine_snapshot. */
    RAVINE_FOLLOW_RESYNC = 2
} RavineFollowKind;

typedef struct RavineFollow {
    int32_t kind; /* a RavineFollowKind */
    /* The history and the event number the client's state is now at. */
    uint64_t history_hi;
    uint64_t history_lo;
    uint64_t seq;
    uint32_t events;
    RavineBuf events_json;
} RavineFollow;

/* Start and stop. */
RavineStatus ravine_client_init(void);
RavineStatus ravine_client_deinit(void);
/* Frees a buffer the library filled, and sets it to { NULL, 0 }. A buffer it did not fill, or one
 * freed already, is RAVINE_INVALID_BUFFER whether the library is started or not. */
RavineStatus ravine_buf_free(RavineBuf *buf);

/* Connects to the engine whose data directory is data_dir, and opens a session. */
RavineStatus ravine_client_open(RavineStr data_dir, RavineClient *out);
/* Connects to the engine of another machine, and opens a session: ssh, signed in with your own
 * key, runs `ravine engine relay` there, and every call of the handle goes through it as on the
 * engine's own socket. No port is opened and no socket file is forwarded. ssh_target is what ssh
 * is given, host or user@host: letters, digits, '.', '_' and '-'. remote_data_dir is the engine's
 * data directory there, a plain absolute path, or { NULL, 0 } for the default one. Anything else
 * is RAVINE_INVALID_ARGUMENT, and nothing is run. A machine that does not answer, or has no
 * engine, is engine_unreachable. The handle is used and closed as any other. */
RavineStatus ravine_client_open_ssh(RavineStr ssh_target, RavineStr remote_data_dir, RavineClient *out);
/* Like ravine_client_open_ssh, with an optional absolute path to the `ravine` binary on the host
 * ({ NULL, 0 } runs bare `ravine` on PATH). */
RavineStatus ravine_client_open_ssh_at(RavineStr ssh_target, RavineStr remote_data_dir, RavineStr remote_ravine_path, RavineClient *out);
/* Returns the protocol version negotiated on a live handle, or 0 if the handle is invalid, closed,
 * or the library is not initialized. */
uint16_t ravine_client_protocol_version(RavineClient client);
RavineStatus ravine_client_close(RavineClient client);

/* version info. Needs no engine, no handle and no ravine_client_init. On RAVINE_OK, out_json holds
 * {"v":10,"version":"<version>","protocol":10,"min_protocol":8,"versions":[8,9,10]}. */
RavineStatus ravine_version_info(RavineBuf *out_json);

/* engine */
RavineStatus ravine_engine_status(RavineClient client, RavineBuf *out_json);
/* The whole state the client holds, as {"v":10,"history":...,"seq":...,...}. ravine_engine_follow
 * then hands out every event after it, in order, or RAVINE_FOLLOW_RESYNC. */
RavineStatus ravine_engine_snapshot(RavineClient client, RavineBuf *out_json);
/* Waits up to timeout_ms (-1: no limit; below -1: RAVINE_INVALID_ARGUMENT) for the engine's next
 * events, and applies them. events_json is {"v":10,"events":[...]}, with
 * "ignored_folders_copied":[op,...] when imports among them, named by their operation, copied a
 * folder that Git ignores, since it was what the person chose, and "import_notes":[{"op":op,
 * "words":"..."},...] when the engine kept words of one: which file of this Mac stopped it, or which
 * folder it went on without, and why. An engine on another machine never says either.
 * RAVINE_FOLLOW_RESYNC means the
 * client's state is not the one last handed out (the first follow before any snapshot, a rebuilt
 * engine, events that could not be handed out): read it again with ravine_engine_snapshot. */
RavineStatus ravine_engine_follow(RavineClient client, int32_t timeout_ms, RavineFollow *out);
/* Asks the engine process to stop cleanly. When force is false, refuses with
 * RAVINE_COMPUTER_RUNNING or RAVINE_OPERATION_UNDER_WAY if any computer is not stopped or an
 * operation is under way. When app_managed_only is true, refuses with RAVINE_NOT_ALLOWED unless
 * the engine was started with --managed-by-app. Pinned to the handle's history. */
RavineStatus ravine_engine_stop(RavineClient client, bool force, bool app_managed_only);

/* computers */
RavineStatus ravine_computers_setup(RavineClient client, RavineStr name, int32_t network_mode, RavineAccepted *out);
/* Sets a computer up, then starts it and copies copy_in into it once it runs: one operation after
 * the other, each told by its operation_started and operation_finished events (kinds "setup",
 * "start", "import_files"). The copy's end is told by one "files_imported" event, failed when the
 * setup or the start failed or left the computer not running. */
RavineStatus ravine_computers_setup_with_copy_in(RavineClient client, RavineStr name, int32_t network_mode, const RavineImportSpec *copy_in, RavineAccepted *out);
/* Copies a file or a folder of your Mac into a running computer, once: an operation of kind
 * "import_files" that holds the computer until it ends. Its end is told by one "files_imported"
 * event, with what your Mac sent and left behind, just before its operation_finished. Refused
 * with RAVINE_INVALID_STATE when the computer does not run, RAVINE_OPERATION_UNDER_WAY when an
 * operation holds it. */
RavineStatus ravine_computers_import(RavineClient client, uint64_t computer, const RavineImportSpec *spec, RavineAccepted *out);
RavineStatus ravine_computers_list(RavineClient client, RavineBuf *out_json);
RavineStatus ravine_computers_get(RavineClient client, uint64_t computer, RavineBuf *out_json);
RavineStatus ravine_computers_start(RavineClient client, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_computers_stop(RavineClient client, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_computers_pause(RavineClient client, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_computers_resume(RavineClient client, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_computers_drop(RavineClient client, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_computers_ssh_info(RavineClient client, uint64_t computer, RavineBuf *out_json);

/* network */
RavineStatus ravine_network_set_mode(RavineClient client, uint64_t computer, int32_t mode, RavineAccepted *out);
RavineStatus ravine_network_allow_host(RavineClient client, uint64_t computer, RavineStr host, RavineAccepted *out);
RavineStatus ravine_network_revoke_host(RavineClient client, uint64_t computer, RavineStr host, RavineAccepted *out);
RavineStatus ravine_network_read_host(RavineClient client, uint64_t computer, RavineStr host, RavineAccepted *out);
RavineStatus ravine_network_unread_host(RavineClient client, uint64_t computer, RavineStr host, RavineAccepted *out);
RavineStatus ravine_network_list_hosts(RavineClient client, uint64_t computer, RavineBuf *out_json);
/* Rules of a computer (allow-hold-or-deny). action: RAVINE_RULE_*. method, path and reason may
 * be empty; an id starting with "ask-" is kept for the rule an answer to an ask adds. */
RavineStatus ravine_network_add_rule(RavineClient client, uint64_t computer, RavineStr id, int32_t action, RavineStr host,
                                     RavineStr method, RavineStr path, RavineStr reason, RavineAccepted *out);
/* A tool rule: it matches the tools a limited computer's model call to host turns on that the
 * provider runs, and no request. match: RAVINE_TOOL_ANY, or RAVINE_TOOL_EQUALS and
 * RAVINE_TOOL_VERSIONED_PREFIX of kind, which is empty for RAVINE_TOOL_ANY. reason may be empty. */
RavineStatus ravine_network_add_tool_rule(RavineClient client, uint64_t computer, RavineStr id, int32_t action, RavineStr host,
                                          int32_t match, RavineStr kind, RavineStr reason, RavineAccepted *out);
/* A rule on a service of your Mac: the calls a computer makes to the port it is granted
 * (ravine_network_grant_service), which no rule on a host decides. port is from 1024. method, path and
 * reason may be empty. field_key names a top-level key of the call's JSON body, field_op
 * (RAVINE_FIELD_*) how it is compared with each of the 1 to 8 field_values: an allow matches only a
 * body that shows the key as one text that matches, a hold or deny unless it does. Without a field
 * match, field_key is empty, field_op 0 and there are no values. An allow rule with no method,
 * path or field lets every call to the port through. */
RavineStatus ravine_network_add_service_rule(RavineClient client, uint64_t computer, RavineStr id, int32_t action, uint16_t port,
                                             RavineStr method, RavineStr path, RavineStr field_key, int32_t field_op,
                                             const RavineStr *field_values, size_t field_values_len, RavineStr reason,
                                             RavineAccepted *out);
/* Lets a computer reach one port of your Mac's loopback, 127.0.0.1:port, from 1024, through the
 * boundary and under the computer's rules, in every network mode. name is a label you choose: 1 to 32
 * of a-z, 0-9 and -, starting with a letter. The grant is in the computer's "services" row once the
 * helper has it. RAVINE_INVALID_PORT, RAVINE_SERVICE_GRANTED and RAVINE_PORT_BUSY (the port is one a
 * computer's forwarded port uses) refuse it. */
RavineStatus ravine_network_grant_service(RavineClient client, uint64_t computer, uint16_t port, RavineStr name, RavineAccepted *out);
/* Takes the computer's channel to port away: every call on it is cut. RAVINE_UNKNOWN_SERVICE when
 * the computer has none. */
RavineStatus ravine_network_revoke_service(RavineClient client, uint64_t computer, uint16_t port, RavineAccepted *out);
RavineStatus ravine_network_remove_rule(RavineClient client, uint64_t computer, RavineStr id, RavineAccepted *out);
/* Whether a limited computer holds requests to hosts it does not list for your answer. */
RavineStatus ravine_network_ask_unlisted(RavineClient client, uint64_t computer, bool on, RavineAccepted *out);
/* {"v":10,"ask_unlisted":bool,"rows":[rule...]} */
RavineStatus ravine_network_list_rules(RavineClient client, uint64_t computer, RavineBuf *out_json);
/* The open lines of a computer's ask, or of every computer's when computer is 0:
 * {"v":10,"revision":n,"rows":[line...]}, revision the computer's ask revision, 0 for all. */
RavineStatus ravine_network_list_asks(RavineClient client, uint64_t computer, RavineBuf *out_json);
/* Answers a line of an ask: fingerprint is its 64 hex digits, line its number and revision the
 * ask revision it was read at; RAVINE_EXPIRED when the ask changed since. action: RAVINE_ASK_*.
 * A line held for a call to a service of your Mac ("service" is its port in the line) takes only
 * RAVINE_ASK_ALLOW_ONCE and RAVINE_ASK_DENY: the others are refused as RAVINE_ONCE_ONLY. */
RavineStatus ravine_network_answer_ask(RavineClient client, uint64_t computer, RavineStr fingerprint, uint32_t line,
                                       int32_t action, uint64_t revision, RavineAccepted *out);
/* Sets aside a line of an ask: it closes, and the same request sent again opens a new line. An
 * answered line is withdrawn first: its answer goes again as a deny, which uses up any yes kept
 * for it, and out->op names that answer when one starts; the line closes once the helper
 * confirms. RAVINE_OPERATION_UNDER_WAY for a line whose request still waits, RAVINE_EXPIRED for
 * one the ask no longer holds. */
RavineStatus ravine_network_dismiss_ask(RavineClient client, uint64_t computer, RavineStr fingerprint, uint32_t line,
                                        RavineAccepted *out);

/* secrets. ravine_secrets_add wipes value_len bytes at value before it returns, whatever the
 * outcome: the caller's copy of the secret is gone once the call is made. */
RavineStatus ravine_secrets_add(RavineClient client, RavineStr name, const RavineStr *allowed_hosts, size_t allowed_hosts_len,
                            uint8_t *value, size_t value_len, RavineAccepted *out);
RavineStatus ravine_secrets_list(RavineClient client, RavineBuf *out_json);
RavineStatus ravine_secrets_attach(RavineClient client, uint64_t secret, uint64_t computer, RavineStr env_var, RavineAccepted *out);
RavineStatus ravine_secrets_detach(RavineClient client, uint64_t secret, uint64_t computer, RavineAccepted *out);
RavineStatus ravine_secrets_delete(RavineClient client, uint64_t secret, RavineAccepted *out);

/* checkpoints. A label of length 0 with a NULL ptr is no label. */
RavineStatus ravine_checkpoints_create(RavineClient client, uint64_t computer, RavineStr label, RavineAccepted *out);
RavineStatus ravine_checkpoints_list(RavineClient client, uint64_t computer, RavineBuf *out_json);
RavineStatus ravine_checkpoints_restore(RavineClient client, uint64_t computer, uint64_t checkpoint, RavineAccepted *out);
RavineStatus ravine_checkpoints_fork(RavineClient client, uint64_t computer, uint64_t checkpoint, RavineStr name, RavineAccepted *out);
/* {"v":10,"gaps":[{"kind":"gap","text":"..."}],"omitted_gaps":0,"rows":[...]}: the files that
 * differ, and what the record is missing of them, each as a receipt's gap says it; a file may be
 * missing from rows when gaps is not empty. An engine from before it could say leaves out gaps and
 * omitted_gaps. */
RavineStatus ravine_checkpoints_diff(RavineClient client, uint64_t computer, uint64_t from, uint64_t to, RavineBuf *out_json);

/* links */
RavineStatus ravine_links_list_pending(RavineClient client, RavineBuf *out_json);
RavineStatus ravine_links_approve(RavineClient client, uint64_t link, RavineAccepted *out);
RavineStatus ravine_links_deny(RavineClient client, uint64_t link, RavineAccepted *out);

/* ports. computer 0 lists the ports, listeners and pre-grants of every computer, as
 * {"v":10,"rows":[port...],"listeners":[listener...],"grants":[range...]}. ravine_ports_open opens
 * a forward of guest_port, or the computer's preview with guest_port 0, at the port of your Mac
 * out->host_port names. ravine_ports_grant pre-grants the ports first to last of a computer,
 * 1024 <= first <= last: each it listens on opens without a click. ravine_ports_revoke takes
 * back the pre-grant of exactly that range, with the same bounds. */
RavineStatus ravine_ports_list(RavineClient client, uint64_t computer, RavineBuf *out_json);
RavineStatus ravine_ports_open(RavineClient client, uint64_t computer, uint16_t guest_port, int32_t kind, RavineAccepted *out);
RavineStatus ravine_ports_close(RavineClient client, uint64_t port, RavineAccepted *out);
/* What the open preview port asks for before it serves anyone, for the window that shows it.
 * On RAVINE_OK, out_json holds one of
 *   {"v":9,"kind":"key","data":TEXT}   the proxy asks for HTTP Basic, user "ravine", password TEXT.
 *                                      TEXT is a credential: keep it in memory alone;
 *   {"v":9,"kind":"none"}              it asks for nothing, and serves any program of the Mac: its
 *                                      computer's helper is of before keys;
 *   {"v":9,"kind":"forgotten"}         the engine started again since the preview opened: close the
 *                                      port and open the preview again.
 * Refused with RAVINE_UNKNOWN_PORT for a port that is no preview, RAVINE_OPERATION_UNDER_WAY for one
 * that is opening or closing, and RAVINE_INVALID_INPUT by an engine of before keys, whose previews
 * have none. */
RavineStatus ravine_ports_preview_key(RavineClient client, uint64_t port, RavineBuf *out_json);
RavineStatus ravine_ports_grant(RavineClient client, uint64_t computer, uint16_t first, uint16_t last);
RavineStatus ravine_ports_revoke(RavineClient client, uint64_t computer, uint16_t first, uint16_t last);

/* record. computer 0 reads the engine's own record, which holds every event. */
/* Every matching line, page after page, as stored, one per line. kinds not present is every
 * kind; is is a RavineRecordIs; a limit of 0 is no line. after_seq present is only the lines whose
 * seq is past it: a reader that holds the lines up to one seq reads the rest with it, whatever
 * the times of the lines, since the wall clock can step back while seq never does. */
RavineStatus ravine_record_query(RavineClient client, uint64_t computer, RavineOptI64 since_ns, RavineOptI64 until_ns, RavineOptU64 kinds,
                             int32_t is, RavineOptU32 limit, RavineOptU64 after_seq, RavineBuf *out_jsonl);
/* ravine_record_query, page by page: on_page gets the lines of each page that holds any, as
 * stored, one per line, each ending in a newline, as the engine answers them, so the caller holds
 * one page at a time and never the whole record. (lines, len) is the library's, and only for the
 * call: copy what is kept. on_page runs while the call holds the handle and must not call the
 * library with the same client. A failure after some pages returns its status: the pages handed
 * out before it belong to no whole answer, and the caller drops them. on_page NULL is
 * RAVINE_INVALID_ARGUMENT, and no page is read. */
typedef void (*RavineRecordPageFn)(const char *lines, size_t len, void *ctx);
RavineStatus ravine_record_query_pages(RavineClient client, uint64_t computer, RavineOptI64 since_ns, RavineOptI64 until_ns,
                                   RavineOptU64 kinds, int32_t is, RavineOptU32 limit, RavineOptU64 after_seq,
                                   RavineRecordPageFn on_page, void *ctx);
/* Newest-first disk paging and case-insensitive substring search over a record (protocol v10).
 * Reads at most one page (bounded by limit, frame bytes, and block scan budget), writing matching
 * lines ascending by seq into out_jsonl. When more older lines or unscanned blocks remain in the
 * window, out_next_before_seq is present with a strictly smaller cursor to pass as before_seq on
 * the next call. out_total_lines and out_report_count receive exact on-disk counts for the scope
 * (limit 0 returns those counts with no disk scan). Any optional out pointer may be NULL. */
RavineStatus ravine_record_browse(RavineClient client, uint64_t computer, RavineOptI64 since_ns, RavineOptI64 until_ns,
                                  RavineOptU64 kinds, int32_t is, RavineOptU32 limit, RavineOptU64 after_seq,
                                  RavineOptU64 before_seq, RavineStr search, RavineBuf *out_jsonl,
                                  RavineOptU64 *out_next_before_seq, uint64_t *out_total_lines, uint64_t *out_report_count);
RavineStatus ravine_record_head(RavineClient client, uint64_t computer, RavineBuf *out_json);
/* Whether a line of kind "disk_gap" with this reason says that changes of the disk may be missing,
 * as the engine, its receipts and the command read it. It is false for "written_back", the log a
 * kernel found at its start and wrote in place, and true for a reason this build does not know. It
 * asks no engine. */
RavineStatus ravine_record_disk_gap_is_loss(RavineStr reason, bool *out_loss);
/* What the stored lines of a record are, and which of those a host holds a receipt has, by the rules the
 * engine makes its receipts with. They ask no engine, and need no handle and no ravine_client_init.
 *
 * ravine_record_read: lines is stored lines, one per line, as ravine_record_query gives them; after_seq the
 * number the read of them went on after. On RAVINE_OK, out_jsonl holds one JSON object per line that is not
 * empty, in order. Of a line read: {"seq":N,"time_ns":N,"shown":"fact"|"report"|"gap","query":"<kind>"},
 * what it is shown as and the kind a query asks for it by, and, each only when it holds:
 *   "written_back":true  a disk_gap line that says nothing is missing;
 *   "outcome":"refused"|"failed"  of host_reached: Ravine kept the computer from the host, or the host was
 *     not reached and nobody refused it;
 *   "moment":true  the mark of a checkpoint's moment, a word of Ravine's to itself, never shown;
 *   "tells":true  the line says where others belong: a host keeps it, as long as it holds any line of the
 *     record, to give it to the two calls below;
 *   "place":{"source":"boundary"|"disk_tap"|"kernel_ring"|"program_account","count":N,"since":N}  the
 *     checkpoint a line of a helper's source came after, and its count, left out when it names none;
 *   "origin":{"set_up":{}}|{"fork":{"computer":N,"checkpoint":N}}  of computer_added: where the computer
 *     came from.
 * Of one that is no line of a version this library reads: {"unreadable":"<why>","v":N,"seq":N,"after":N,
 * "ordinal":N,"text":"...","text_more":N,"spoken":"...","spoken_more":N}. "v" is there when it is of another
 * version, "seq" when it still names its number, "after" when a line came before it; "ordinal" counts
 * those with no number after that line. "text" and "spoken" are its start, long and short, with nothing in
 * it that a screen obeys or does not show, and the bytes left out of each.
 *
 * Both calls below read what a host holds of a computer's record: "lines", every line read that "tells", as
 * stored and oldest first, those let go of since among them, and "places", each "place" its lines name, once.
 * They answer which lines are of a stretch with <kept>, null when each line is where it stands, or
 * {"places":[[I,S],...],"with":[N,...],"without":[N,...]}: a line that names a place is of the stretch only
 * when that place, the I-th given, is listed, and from line S on; a "moment" never is; and any other is
 * when it stands in the stretch, but for "with", which stand elsewhere, and "without", which are of others.
 *
 * ravine_line_places: what the lines held say of the computer's files. req_json is {"lines":[...],
 * "places":[...]}. On RAVINE_OK, out_json holds {"v":10,"at":null|{"checkpoint":N,"seq":N},"since":<kept>,
 * "gaps":[N,...],"other_counts":[N,...]}: the checkpoint the disk was last at, taken or gone back to, and
 * the line that says so; the lines since the last one taken, among those after that line; the lines that
 * say changes of files are missing; and the counts whose lines, when missing, hide no file.
 *
 * ravine_receipt_cut: where the lines of a receipt lie. req_json is {"computer":N,"from":null|N,"to":N,
 * "records":[<record>,...]}: the receipt of the computer up to its checkpoint "to", from the checkpoint
 * "from", or from the one before when it is null. A <record> is {"computer":N,"origin":null|<origin>,
 * "lines":[...],"places":[...],"held_from":N,"first":null|N,"let_go":null|N,"unreadable":[{"seq":null|N,
 * "after":null|N},...]}: where the computer came from, null when nothing says; the line from which every
 * line that "tells" is held; the first line held; the first let go to make room; and the lines held that
 * ravine_record_read could not read. On RAVINE_OK, out_json holds {"v":10,"outcome":"cut"|"needs_record"|
 * "unknown"|"not_on_the_way","computer":null|N,"segments":[{"computer":N,"after":N,"through":N,
 * "kept":<kept>},...]}. "segments" are the stretches, oldest first: the lines of a computer after "after",
 * up to "through". One whose lines were all let go says that lines are missing there. "needs_record" asks
 * for the record of "computer", to be given with the others; "unknown" is that those given do not say; and
 * "not_on_the_way" that the engine makes no such receipt.
 *
 * A req_json that is none is RAVINE_INVALID_ARGUMENT. */
RavineStatus ravine_record_read(RavineStr lines, RavineOptU64 after_seq, RavineBuf *out_jsonl);
RavineStatus ravine_line_places(RavineStr req_json, RavineBuf *out_json);
RavineStatus ravine_receipt_cut(RavineStr req_json, RavineBuf *out_json);
RavineStatus ravine_record_verify(RavineClient client, uint64_t computer, RavineBuf *out_json);
/* Matcher opinions for one computer, stored apart from its record (opinions.jsonl), one JSON
 * object per line. An opinion is never a fact. after_line is 1-based. The end of the file can be taken
 * back and written again while it is read: the lines handed out are of the file as it was at one time. */
RavineStatus ravine_record_opinions(RavineClient client, uint64_t computer, RavineOptU32 limit, RavineOptU64 after_line, RavineBuf *out_jsonl);

/* receipts. A receipt is named by the checkpoint that ends it.
 *
 * ravine_receipts_get_between and ravine_receipts_export_between: the span from checkpoint from to
 * checkpoint to, taken of computer. from is taken of computer before to, or of a computer that
 * computer descends from by forks, at any depth, at or before the checkpoint the fork on the way
 * down was made from; that computer may have been dropped since. Any other from, such as one of
 * a sibling or one taken of an ancestor after the fork, is refused with RAVINE_UNKNOWN_CHECKPOINT.
 *
 * ravine_receipts_export and ravine_receipts_export_between: with an empty dest_path, out holds the
 * exported Markdown or JSON lines. With dest_path, the engine writes the export there and out is
 * {"v":10,"kind":"written","data":"<dest_path>"}: a file for Markdown and JSON lines, a directory
 * for a bundle, which needs dest_path and holds receipt.md, record.jsonl with include_record, and
 * diffs.json ({"v":2,"diffs":[...]}) with include_diffs. A bundle is made beside dest_path and
 * put in place in one step. A directory already at dest_path is replaced only when it is empty
 * or holds an earlier bundle: receipt.md, perhaps record.jsonl and diffs.json, each a regular
 * file, and nothing else. Any other directory is left as it is and the call is refused with
 * RAVINE_NOT_ALLOWED. dest_path is absolute, passes through no symbolic link, names no "." or
 * "..", and is not inside the engine's data directory. An export written to a file is not sent
 * again after the connection drops: the call fails with RAVINE_OUTCOME_UNKNOWN. */
RavineStatus ravine_receipts_list(RavineClient client, uint64_t computer, RavineOptI64 since_ns, RavineOptI64 until_ns, RavineBuf *out_json);
RavineStatus ravine_receipts_get(RavineClient client, uint64_t receipt, RavineBuf *out_json);
RavineStatus ravine_receipts_get_between(RavineClient client, uint64_t computer, uint64_t from, uint64_t to, RavineBuf *out_json);
RavineStatus ravine_receipts_export(RavineClient client, uint64_t receipt, int32_t format, bool include_record, bool include_diffs,
                                RavineStr dest_path, RavineBuf *out);
RavineStatus ravine_receipts_export_between(RavineClient client, uint64_t computer, uint64_t from, uint64_t to, int32_t format,
                                        bool include_record, bool include_diffs, RavineStr dest_path, RavineBuf *out);

/* panels. What an extension shows of a computer's record, folded by the engine.
 *
 * ravine_panels_list: every panel of every extension the engine knows, or those of one screen
 * (where, a RavinePanelWhere; 0 for all), as {"panels":[{"extension":"anthropic",
 * "panel":"anthropic-traffic","title":"Anthropic calls","where":"traffic","refused":null},...]}.
 * A panel whose spec is refused is named by its name in the manifest, with "where":null and
 * "refused" the rule it breaks (such as "BadItemCount", or "MissingFile" for a file the engine
 * does not hold); a list of one screen leaves it out.
 *
 * ravine_panels_show: panel (its id, or its name in the manifest) of extension, over the record
 * of computer, as the engine folded it: {"id":...,"title":...,"where":...,"rows":...,"read":N,
 * "skipped":N,"counted":N,"calls_split":N,"widgets":[...]}, each widget a summary
 * ({"kind":"summary","items":[{"id":...,"label":...,"value":...}]}), a table ({"kind":"table",
 * "columns":[...],"rows":[[...]],"groups":N,"truncated":bool}) or a list ({"kind":"list",
 * "columns":[...],"rows":[[...]],"seen":N,"truncated":bool}). The same record gives the same
 * bytes. RAVINE_UNKNOWN_PANEL when no such extension or panel, RAVINE_PANEL_REFUSED when its spec
 * is refused, RAVINE_UNKNOWN_COMPUTER when no such computer. */
RavineStatus ravine_panels_list(RavineClient client, int32_t where, RavineBuf *out_json);
RavineStatus ravine_panels_show(RavineClient client, uint64_t computer, RavineStr extension, RavineStr panel, RavineBuf *out_json);

/* extensions. Reads manifest_json as the engine reads a data-only extension's manifest, with no
 * engine, no handle and no ravine_client_init. On RAVINE_OK, out_json holds the manifest read, as
 * {"v":1,"kind":"declarative","id":...,"name":...,"about":...,"digest":...,"presets":{...},
 * "rules":[...],"decoders":[...],"panels":[...],"tools":[]}, every field always there and in this
 * order: digest is the SHA-256 of manifest_json in 64 lower-case hex digits, and a field the
 * manifest leaves out is null (about, a rule's ask and when.kind, a secret's known_prefix) or an
 * empty list. A refused manifest is RAVINE_INVALID_INPUT, out_json is { NULL, 0 }, and the
 * status's message is {"error":"<reason>","field":"<path>"}: the reason, such as badHost, and
 * the path to the part refused, such as presets.hosts[1], empty for the manifest as a whole. */
RavineStatus ravine_extension_manifest_read(RavineStr manifest_json, RavineBuf *out_json);

/* extensions. Why an import is refused, in words, with no engine, no handle and no
 * ravine_client_init. ravine_extensions_import sends the manifest alone, so
 * ravine_extension_files_check, called before it, checks the reading maps and the panels the
 * manifest at manifest_path names, read from the folder it is in, and the panels written in it.
 * RAVINE_OK when none is refused, when manifest_json is no manifest (the engine says why), and for
 * a file that is not there, cannot be read or is no plain file. A link is never followed: it is
 * refused as one. A refused one is RAVINE_INVALID_INPUT with the message
 * {"error":"<reason>","field":"<path>","file":"<name>","about":"<text>"}: file is empty for the
 * manifest itself, and about is what to show, such as: messages.rvn, line 12: the "when" named
 * "x" is never used: use it in a rule, or remove it. manifest_path empty: no file is read.
 *
 * ravine_extension_refusal_about puts in out_text the same kind of text for a manifest the engine
 * refused with "error" reason and "field" field. It is { NULL, 0 } for a reason this library does
 * not know. */
RavineStatus ravine_extension_files_check(RavineStr manifest_path, RavineStr manifest_json);
RavineStatus ravine_extension_refusal_about(RavineStr manifest_path, RavineStr manifest_json, RavineStr reason, RavineStr field, RavineBuf *out_text);

/* extensions on the engine: import, install, disable, enable, remove. list and inspect answer
 * JSON text. list: {"store":{"loaded":bool,"refused":null|"<why>"},"extensions":[{"id","origin"
 * (shipped, imported or missing),"name","about","digest","grants":{...},"installations":
 * [{"computer","digest","enabled"}]}]}. inspect: {"id","origin","digest","manifest":{...},
 * "grants":{...},"grants_text":"<lines>","files":[{"name","text"}],"plan":null|{"computer",
 * "installed","enabled","hosts_to_allow","hosts_to_read","rules_to_add","rules_replaced"}};
 * computer 0 asks for no plan. import changes no computer: on RAVINE_OK out_json holds the
 * extension's id and digest; a refused manifest is RAVINE_MANIFEST_REFUSED with the message
 * {"error":"<reason>","field":"<path>"}, and RAVINE_ALREADY_IMPORTED, RAVINE_SHIPPED_WITH_RAVINE,
 * RAVINE_TABLE_FULL and RAVINE_WRITE_FAILED carry the same form. Sent again after the connection
 * drops, an import fails with RAVINE_OUTCOME_UNKNOWN. install and enable take the digest the
 * grants showed, 64 hex digits: a manifest changed since is RAVINE_CHANGED_SINCE_SHOWN, and
 * nothing changes. remove of an extension enabled on a computer is RAVINE_EXTENSION_ENABLED. */
RavineStatus ravine_extensions_list(RavineClient client, RavineBuf *out_json);
RavineStatus ravine_extensions_inspect(RavineClient client, RavineStr id, uint64_t computer, RavineBuf *out_json);
RavineStatus ravine_extensions_import(RavineClient client, RavineStr manifest_json, RavineBuf *out_json);
RavineStatus ravine_extensions_install(RavineClient client, uint64_t computer, RavineStr id, RavineStr shown_digest, RavineAccepted *out);
RavineStatus ravine_extensions_enable(RavineClient client, uint64_t computer, RavineStr id, RavineStr shown_digest, RavineAccepted *out);
RavineStatus ravine_extensions_disable(RavineClient client, uint64_t computer, RavineStr id, RavineAccepted *out);
RavineStatus ravine_extensions_remove(RavineClient client, RavineStr id, RavineAccepted *out);

/* ssh include state & management. Reads or updates the user's SSH config file on this machine
 * (or $HOME/.ssh/config when user_ssh_config is empty) with no engine, no handle and no
 * ravine_client_init. On RAVINE_OK, out_json holds
 * {"v":10,"state":"first"|"misplaced"|"absent","is_symlink":bool,"include_line":"...",
 * "ravine_conf_path":"...","local":"first"|"misplaced"|"absent","remote":"first"|"misplaced"|"absent",
 * "error":null|"<reason>","local_config_path":"...","remote_config_path":"..."}.
 * install/uninstall also include "changed":bool. When user_ssh_config is a symlink, install and
 * uninstall leave it untouched and return RAVINE_OK with "changed":false,"is_symlink":true,"error":"symlink". */
RavineStatus ravine_ssh_include_state(RavineStr data_dir, RavineStr user_ssh_config, RavineBuf *out_json);
RavineStatus ravine_ssh_include_install(RavineStr data_dir, RavineStr user_ssh_config, RavineBuf *out_json);
RavineStatus ravine_ssh_include_uninstall(RavineStr data_dir, RavineStr user_ssh_config, RavineBuf *out_json);

/* cli link. Inspects, installs, or removes the `ravine` symlink into a user-writable directory on
 * PATH (preferring /opt/homebrew/bin, /usr/local/bin, or ~/.local/bin) pointing to app_ravine_path.
 * Needs no engine, no handle and no ravine_client_init. When path_env or home_dir is { NULL, 0 },
 * reads PATH / HOME from the process environment. On RAVINE_OK, out_json holds
 * {"v":10,"status":"absent"|"linked"|"file_in_way","link_path":"...","target_path":null|"...","dir_on_path":bool}. */
RavineStatus ravine_cli_link_state(RavineStr app_ravine_path, RavineStr path_env, RavineStr home_dir, bool include_macos_standard_dirs, RavineBuf *out_json);
RavineStatus ravine_cli_link_install(RavineStr app_ravine_path, RavineStr path_env, RavineStr home_dir, bool include_macos_standard_dirs, RavineBuf *out_json);
RavineStatus ravine_cli_link_remove(RavineStr app_ravine_path, RavineStr path_env, RavineStr home_dir, bool include_macos_standard_dirs, RavineBuf *out_json);

/* host ssh sync & cleanup & platform probe. Need no engine, no handle and no ravine_client_init.
 * ravine_host_sync_ssh shares the exact implementation of `ravine host sync-ssh <host>`: it ensures
 * this machine's SSH identity, sends its public key to the host, reads `ssh-entries`, stores pinned
 * host keys and rewrites `{data_dir}/ssh/remote.conf` using `ravine_path` for ProxyCommand.
 * user_ssh_config may be empty to check $HOME/.ssh/config. On RAVINE_OK, out_json holds
 * {"v":10,"ok":bool,"computers":N,"pinned":N,"entries":N,"error":null|"<tag>","message":null|"...","cert_signed":bool}.
 * AliasCollision and UserConfigUnsafe are reported with ok=false and never swallowed. */
RavineStatus ravine_host_sync_ssh(RavineStr data_dir, RavineStr host_name, RavineStr ravine_path, RavineStr user_ssh_config, RavineBuf *out_json);
/* Removes kept SSH entries for host_name and rewrites `{data_dir}/ssh/remote.conf` for the hosts in
 * hosts.json. Does nothing, and answers ok, when a host is registered under host_name: what is kept
 * is that one's. Waits for the lock of hosts.json, as long as another process holds it, and keeps it
 * to the end. On RAVINE_OK, out_json holds {"v":10,"ok":bool,"entries":N,"error":null|"<tag>",
 * "message":null|"..."}; "error" is "write_failed" also when that lock could not be taken. */
RavineStatus ravine_host_drop_ssh(RavineStr data_dir, RavineStr host_name, RavineStr ravine_path, RavineStr user_ssh_config, RavineBuf *out_json);
/* the list of servers, {data_dir}/hosts.json, which `ravine` keeps too. Needs no engine, no handle and
 * no ravine_client_init. An entry is {"name":"...","ssh_target":"...","remote_data_dir":null|"...",
 * "remote_ravine_path":null|"...","added_at_ns":N,"last_seen_ns":null|N,"arch":null|"...","os":null|"..."}.
 *
 * ravine_hosts_read: on RAVINE_OK, out_json holds {"v":10,"whole":bool,"hosts":[<entry>,...],
 * "error":null|"damaged"|"read_failed"}. No file is no host. "whole" is false when the file also names
 * hosts that no list takes, which "hosts" leaves out.
 *
 * ravine_hosts_change: change_json is {"change":"<what>","host":<entry>}, where an entry may leave out
 * all but "name" and "ssh_target", and an "arch" or "os" that is no plain word is not kept. "add"
 * registers the entry; "check" answers what "add" would, and writes nothing; "remove" reads the name
 * alone; "seen" keeps "last_seen_ns", which it needs, and the "os" and "arch" given; "update_path" keeps
 * the "remote_ravine_path" and "remote_data_dir" given, "" being the default data directory. The last two
 * change only a host of that name and that ssh_target. Every one but "check" waits for the lock of
 * hosts.json. On RAVINE_OK, out_json holds {"v":10,"error":null|"<tag>"}, and the file is as it was unless
 * "error" is null. The tag is "reserved_name", "invalid_name", "invalid_ssh_target",
 * "invalid_remote_data_dir", "invalid_remote_ravine_path", "duplicate", "full", "domain_ending" (domains
 * end in that name, and its computers would hide them from ssh), "computer_here" (the address is the name
 * of a computer of this machine, which ssh would reach instead), "computer_remote" (the address is the name
 * of a computer of a registered server, which ssh would reach instead), "unknown", "damaged", "read_failed",
 * "not_whole" (the file is written only when all it names is read) or "write_failed". A change_json that
 * is no change is RAVINE_INVALID_ARGUMENT, and nothing is touched.
 *
 * ravine_hosts_infer_name: puts in out_name the name to offer for the server at ssh_target, one that "add"
 * takes: the first label of its address, with -box after one that names this machine or that domains end
 * in. Empty when nothing in the address makes a name. */
RavineStatus ravine_hosts_read(RavineStr data_dir, RavineBuf *out_json);
RavineStatus ravine_hosts_change(RavineStr data_dir, RavineStr change_json, RavineBuf *out_json);
RavineStatus ravine_hosts_infer_name(RavineStr ssh_target, RavineBuf *out_name);
/* the recipes registered in data_dir, as `ravine recipe list` reads them. Needs no engine, no handle and
 * no ravine_client_init. On RAVINE_OK, out_json holds {"v":10,"recipes":[{"name":"...","system":"...",
 * "packages":[{"name":"...","version":"..."},...],"allowed_hosts":["...",...],"required_secrets":["...",
 * ...]},...],"earlier_ravine":["<name>",...],"error":null|"read_failed"}, both lists by name.
 * "earlier_ravine" names those registered by a Ravine whose lock this one does not read: no computer is
 * made from one until it is registered again. One that does not read is in neither: `ravine recipe list`
 * says what is wrong with it. */
RavineStatus ravine_recipes_list(RavineStr data_dir, RavineBuf *out_json);
/* The checks a window makes before it sends or opens anything. They need no engine, no handle and no
 * ravine_client_init. What is refused is RAVINE_INVALID_INPUT, with why as its message, one word.
 *
 * ravine_text_check: whether text is a RavineTextKind, as the engine takes it. A guest path is refused as
 * "empty", "too_long", "absolute", "reserved" (in .ravine) or "bad_name"; a rule's path as "too_long",
 * "not_absolute", "unseen" (a space, or a character that is not visible ASCII) or "ambiguous" (a host may
 * read it as another path, or no request holds it); every other text as "invalid".
 *
 * ravine_attach_check: whether there is room to attach one more secret to a computer that holds held, when
 * the engine holds attachments in all, attaches under way counted, and has operations under way. Refused
 * as "computer_full", "attachments_full" or "operations_full".
 *
 * ravine_export_path: puts in out_path the path to give ravine_receipts_export for a file at path: its
 * folder with every link resolved, and its name as given. Reads the disk. Refused as "not_absolute" (or it
 * holds a 0 byte), "goes_up" (it has a . or a ..), "no_folder" or "is_link" (the file is one).
 *
 * ravine_preview_check: what the web preview of a computer's ports is held to. req_json is
 * {"history":"...","computer":N,"url":"...","addresses":[{"guest_port":N,"host_port":N},...]}: the computer
 * in its history, an address to load, and the computer's open forwards. On RAVINE_OK, out_json holds
 * {"v":10,"data_store_id":"<UUID>","main_frame":bool,"subframe":bool}: the identifier of the computer's own
 * web data; whether the address loads in the main frame, as an open forward of the computer alone does, at
 * its own port and with no user name or password; and whether it loads in a frame inside the page, as
 * http, https, about, data and blob do. A req_json that is none is RAVINE_INVALID_ARGUMENT. */
RavineStatus ravine_text_check(int32_t kind, RavineStr text);
RavineStatus ravine_attach_check(uint32_t held, uint32_t attachments, uint32_t operations);
RavineStatus ravine_export_path(RavineStr path, RavineBuf *out_path);
RavineStatus ravine_preview_check(RavineStr req_json, RavineBuf *out_json);
/* How a window finds the engine it starts beside itself, and starts it. They need no handle and no
 * ravine_client_init.
 *
 * ravine_launcher_resolve: config_json is {"data_dir":"...","executable_dir":null|"...","environment":
 * {"<name>":"<value>",...},"keychain_in_memory":bool,"log_path":null|"..."}: the engine's data directory,
 * the folder of the window's own program, its environment, true only in a test, and where the engine's
 * errors are wanted. On RAVINE_OK, out_plan_json holds {"v":10,"plan":null|{"executable":"...",
 * "arguments":["...",...],"uses_helper":bool,"log_path":null|"..."}}. The engine is looked for at
 * RAVINE_ENGINE_BIN, then in the app's bundle; its helper and what a computer boots from at
 * RAVINE_HELPER_BIN, RAVINE_KERNEL, RAVINE_LIBKRUN, RAVINE_GVPROXY and RAVINE_BASE_DISK, then in the
 * bundle, then in the data directory. "uses_helper" is false for an engine that can run no computer.
 * "log_path" is null for one in the data directory. No "plan" is that none is there, or that
 * RAVINE_NO_AUTOSTART_ENGINE is 1, true, yes or on.
 *
 * ravine_launcher_spawn: starts "executable" with "arguments", of a plan, in a session of its own, with no
 * descriptor but its three: it goes on after the caller, which is its parent and is to wait for its end.
 * Of env_json, the window's environment, it is given what is the person's own and what names its files.
 * Its errors are added to log_path, a file private to the person, made with its folder and never reached
 * through a link; they go nowhere when it is empty or cannot be had. A program that does not start is
 * RAVINE_ENGINE_UNREACHABLE.
 *
 * ravine_launcher_lock_free: whether no engine runs on data_dir: none holds its lock, or it is not there.
 *
 * ravine_base_image_status: what the engine says in data_dir of the Linux image it gets ready for the first
 * computer. On RAVINE_OK, out_json holds {"v":10,"status":null|{"state":"downloading"|"converting"|
 * "preparing"|"ready"|"offline"|"failed","downloaded_bytes":N,"total_bytes":N,"image":"...",
 * "message":"..."}}; of "preparing" the two numbers are steps. No "status" is that nothing is said, or not
 * since since_ns, in nanoseconds since 1970: what an earlier setup said stays. */
RavineStatus ravine_launcher_resolve(RavineStr config_json, RavineBuf *out_plan_json);
RavineStatus ravine_launcher_spawn(RavineStr plan_json, RavineStr log_path, RavineStr env_json, int32_t *out_pid);
RavineStatus ravine_launcher_lock_free(RavineStr data_dir, bool *out_free);
RavineStatus ravine_base_image_status(RavineStr data_dir, RavineOptI64 since_ns, RavineBuf *out_json);
/* Runs `uname -sm` on ssh_target over ssh (using ssh_path if non-empty, else /usr/bin/ssh) and
 * returns {"v":10,"ok":bool,"os":null|"<os>","arch":null|"<arch>"}. */
RavineStatus ravine_host_platform(RavineStr ssh_target, RavineStr ssh_path, RavineBuf *out_json);

/* server setup. Probes, installs/updates, or uninstalls Ravine on a remote Linux server over SSH.
 * Needs no engine, no handle and no ravine_client_init. Empty optional strings ({ NULL, 0 }) use
 * built-in defaults (build version, default data dir, /usr/bin/ssh).
 *
 * ravine_server_check: "installed_version" is the release of the engine that the server's
 * ravine-engine.service starts, or of the first ravine in its path when that one is newer or the
 * service tells none; "tells_running_engine" is false in that last case, and what is installed is
 * then no ground to update the server. "installed_ravine_path" is where the ravine of that release
 * is. "engine_unknown" is true when that release cannot be read, of an engine that runs or of one
 * that says something else of itself: an install then refuses.
 * An install with an empty remote_data_dir keeps the data directory the service has: "data_dir" is
 * that one, and "kept_data_dir" too, or null when it is the default one or there is none. With one
 * given the service is taken off its own, which is "left_data_dir", null when it is the same:
 * "serves_data_dir" is then false, and a server that is "installed" does not run what is asked for
 * until an install. It is false too when the service has a data directory that no command can be given,
 * which an install refuses. "relation" is "older", "same" or "newer" than this library,
 * or null when nothing is installed or the engine that runs tells no release. "cut_install" is true
 * when an install was cut there: the next one ends it, or puts back what ran before, and until then a
 * server that is "installed" or "newer_installed" is said to be "older_installed".
 *
 * ravine_server_install installs nothing over a newer release, judged before the files are sent and
 * once more before they are put in place. "outcome" is "ok" also when the server runs this release
 * already, with remote_data_dir. "kept_data_dir" is the data directory the service had and keeps, as none
 * was given: "" for the default one, null when it had none. Otherwise "detail" is a sentence for a person, and "reason", null or one of these, names
 * it: "newer_installed" ("found_version" is that release), "engine_unknown" (which release
 * the service starts cannot be read, a drop-in names its engine, or its data directory is one that no
 * command can be given), "changed_meanwhile" (the server has another release than before the files were sent),
 * "busy" (another install or uninstall is still finishing there), "no_flock" and "no_systemd" (the
 * server lacks it, or it does not answer), "wrong_files" (the bundle is not that version's),
 * "file_in_way" (something no install made is at ~/.local/bin/ravine), "disk_full", "tar_failed" (the files did not
 * unpack), "bad_manifest" (the list of them did not arrive whole), "missing_args" (the home folder is not known),
 * "went_back" (the engine did not start and "found_version" runs there again) and "none_runs" (it did
 * not start and no other runs), both with "outcome" "service_start_failed", "systemd_failed" (the user's
 * systemd did not do a step, and what ran before runs on or the next install ends this one; with that
 * "outcome" when the engine did not start either), "still_starting" (its
 * engine runs and does not answer yet),
 * "unfinished" (the install may still be going on there) and "putting_back" (what ran before is
 * being put back there), both with "outcome" "failed".
 *
 * ravine_server_uninstall: when "outcome" is "failed", "detail" is the server's sentence of it or null,
 * and "reason" is "busy", "no_flock" or null. */
typedef void (*RavineProgressCb)(void *ctx, const char *phase, uint64_t bytes_sent, uint64_t bytes_total);
RavineStatus ravine_server_check(RavineStr ssh_target, RavineStr remote_data_dir, RavineStr local_version, RavineStr ssh_path, RavineBuf *out_json);
RavineStatus ravine_server_install(RavineStr ssh_target, RavineStr remote_data_dir, RavineStr version, RavineStr bundle_dir,
                                   RavineStr ssh_path, RavineProgressCb progress_cb, void *progress_ctx, RavineBuf *out_json);
RavineStatus ravine_server_uninstall(RavineStr ssh_target, RavineStr remote_data_dir, RavineStr ssh_path, RavineBuf *out_json);

/* What a window shows of the engines it follows, and all it asks of them. It needs no ravine_client_init. A
 * RavinePresenter is a handle, never issued twice, and may be used from any thread; each function returns 0
 * or a RavineErrorCode, and none waits but a close. Workers of the presenter's own wait on the engines, and
 * the window on one descriptor:
 *
 * ravine_presenter_wake_fd: readable once what may be shown is another, until ravine_presenter_poll_versions
 * is called; -1 for no presenter. A window waits on it in its own loop, never reads it nor closes it, and
 * waits on it no more before it closes the presenter. ravine_presenter_poll_versions says how many times each
 * thing moved on, and in dirty_mask which did since it was last asked, a RavineTopic each.
 *
 * ravine_presenter_open: cfg is {"hosts":[HOST,...]}, numbered from 0. HOST is {"data_dir":"..."}, the engine
 * of this Mac, or {"name":"...","ssh":{"target":"...","remote_data":null|"...","remote_ravine":null|"..."}}.
 *
 * ravine_presenter_close frees all it holds once every call asked for was answered, or timeout_ms passed, and
 * with RAVINE_QUIT_STOP_IDLE and RAVINE_QUIT_STOP_ALL stops the engine of this Mac first, as
 * ravine_engine_stop does: when no computer runs, or once it stopped them all. It returns why one did not
 * stop, and the presenter is closed all the same. An engine that is not there needs no stopping for
 * RAVINE_QUIT_STOP_IDLE. RAVINE_QUIT_STOP_ALL reaches for it at once, and waits no longer once it cannot end:
 * RAVINE_OPERATION_UNDER_WAY with a computer that is being set up, RAVINE_HISTORY_CHANGED with an engine that
 * was rebuilt, whose computers are left alone, RAVINE_OUTCOME_UNKNOWN with a stop nobody knows the end of, or
 * why a stop failed. It waits for an operation of a server under way, and begins no other "local" job.
 *
 * ravine_presenter_show: view is what the window shows, all of it optional: {"host":N,"computer":ID,
 * "lens":"record"|"diff"|"network"|"traffic","scope":{"from":CP,"to":CP},"record":FILTER,"selected":SEQ,
 * "docks":[ASK,...],"visible_panels":[{"extension":"...","panel":"..."},...],"poll_fleet":bool}. All it takes
 * is read, and kept up to date while it is shown. Computer 0 is the engine's own record. A scope "from" 0 is
 * from the checkpoint before, and names no diff to read; its receipt is the ASK "receipt" with no "from". The
 * records of computers that are gone are read too when the scope crosses them. "poll_fleet" has the records of
 * the computers that run read on, and the ASK "checkpoints" of every computer kept, on every host. FILTER is
 * {"kinds":BITS,"is":"all"|"fact"|"report","search":"...","since_ns":N,"until_ns":N}. ASK is {"kind":K} for K "secrets", "extensions" or "panels", and
 * {"kind":K,"data":{"computer":ID}} for "checkpoints", "hosts", "ssh_info" and "record_head", with "from" and
 * "to" for "diff" and "receipt", which has no "from", or null, for the checkpoint before, "since_ns" and
 * "until_ns" for "receipts", "id" for "extension", and "extension" and "panel" for "panel".
 *
 * ravine_presenter_act: action is {"host":N,"history":"...","do":{"kind":K,"data":D}}, where "history" is that
 * of the state the person saw, 32 lowercase hex digits as they are read: in another, a job, an attach and a
 * preview are refused, and so is a call, or a step of a sequence, that names a thing by its number. Like all
 * a presenter is given, it nests 64 deep at most. The secret_len bytes at secret, the value of a secret the action adds and
 * nothing else, are wiped before it returns, whatever it returns. It returns 0 once the action is queued,
 * with its number in out_id, or why nothing of it was sent: RAVINE_ENGINE_UNREACHABLE,
 * RAVINE_HISTORY_CHANGED, or RAVINE_OPERATION_UNDER_WAY, with the number of the one under way on the same
 * thing. K and D are
 *   "call" and CALL: a call of the engine, written {"kind":"computers"|...,"data":{"kind":"start"|...,
 *     "data":{...}}} with the names of the functions above, and shown so in what is read of it;
 *   "sequence" and [CALL,...], 32 at most: each once the one before it ended done;
 *   "attach" and {"secret":ID,"computer":ID,"env_var":"...","allows_hosts":bool,"reads_hosts":bool}, and
 *   "preview" and {"computer":ID,"guest_port":N}: the calls that takes, as a sequence;
 *   "preview_key", {"port":ID}; "export_receipt", {"target":{"kind":"by_id"|"between","data":...},"format":
 *     "markdown"|"jsonl"|"bundle","include_record":bool,"include_diffs":bool,"dest_path":null|"..."};
 *     "import_extension", {"manifest":"..."}; "stop_engine", {"force":bool,"app_managed_only":bool}; and
 *     "local", {"op":"...","args":{...}}: jobs, whose result is read once. One not begun when the connection
 *     to its engine goes ends RAVINE_HANDLE_CLOSED, and of those that ended the last 64 are kept unread. An op
 *     is the name of a function above without its prefix, and its arguments have their names there, with no
 *     other beside them: hosts_read, hosts_change (whose "change" is the object), host_platform,
 *     host_sync_ssh, host_drop_ssh, ssh_include_state, _install and _uninstall, cli_link_state, _install and
 *     _remove, server_check, _install, _update and _uninstall, recipes_list and base_image_status;
 *   "follow_host" and HOST, whose number is in out_id; "unfollow_host", which lets go of all that was read of
 *     it; "read_older" and {"lines":N}, so many more of the record shown; "read_again"; "reconnect";
 *     "dismiss_import" and {"computer":ID};
 *   "verify_record" and {"computer":ID}, 0 for the engine's own: has the whole record of a computer followed
 *     checked on the engine's disk, one gone too. It has no number: out_id is 0. Asked twice before it began, it
 *     is made once, and one that the connection cut is made on the next. The "check" of the computer in "fleet",
 *     and ravine_presenter_feed_meta, say what it found wrong or that it could not run, and lose what they said
 *     once a check finds the record whole. A "history" that is no more is RAVINE_HISTORY_CHANGED, and a computer
 *     that is none of this engine's RAVINE_UNKNOWN_COMPUTER.
 *
 * ravine_presenter_read: writes the answer to query, JSON, into the out_cap bytes at out, and its length in
 * out_len. RAVINE_BUFFER_TOO_SMALL says that it is longer, and out_len how long: nothing is taken of a job.
 * query is {"kind":K,"data":{"host":N,...}}, where K is
 *   "fleet": each host, its connection, its computers and what is wrong with their records. A computer has
 *     "waiting_asks":N, its requests that wait for an answer, and "ask_revision":N, its current ask revision
 *     for answering one; a host whose state was read has "held_asks", those of all its computers, as
 *     "ask_lines" of the state writes each;
 *   "projection": the state, as ravine_engine_snapshot gives it;
 *   "actions": what is under way and how the last ones ended, with sequences, imports and jobs;
 *   "record_rows", {"computer":ID,"from":CP,"to":CP,"first":N,"count":N,"filter":FILTER}: lines, newest first.
 *     Each has "seq", "sub" and "raw", with "row", or, when it cannot be read, "unreadable", why, "v" when it is
 *     of a version not read, "text" and "text_more", its start as it can be shown and the bytes after it, and
 *     "spoken" and "spoken_more", the same read aloud. One with no number has the "seq" of the line before it
 *     and "sub" from 1. The lines and what "disk" says are of the disk only where the window shows this record
 *     or receipt with this FILTER; for another, "disk" says that nothing was read.
 *     With a "to", it is the receipt to that checkpoint, and has "receipt_status": "cut"; "needs_record", when
 *     the record of "needs_computer" is to be read first, as it is once the window shows the receipt; "unknown",
 *     when the lines held do not say where to cut; or "not_on_the_way", when the computer never was at "from" on
 *     its way to "to". Only one that is "cut" has lines and "segments", oldest first: {"computer":ID,"name":"...",
 *     "after":SEQ,"through":SEQ,"is_cut":bool,"forked_at":CP|null}, the lines of a computer's record after one
 *     and up to another, whether lines let go of may be among them, and the checkpoint it was forked at. A
 *     "from" with no "to" is RAVINE_UNKNOWN_RECEIPT;
 *   "since_checkpoint", {"computer":ID}: what the lines held say of the computer's files since the checkpoint its
 *     disk was last at, taken or gone back to, or the one it was forked at: {"v":10,"checkpoint":CP|null,
 *     "file_changes":[ROW,...],"file_gaps":[ROW,...],"file_gap_count":N,"unreadable_count":N,"is_cut":bool,
 *     "other_counts":[ID,...]}. ROW is as "record_rows" writes a line, and both lists are oldest first.
 *     "file_gaps" are all the lines that say changes of files are missing, whenever, and "other_counts" are the
 *     counts whose lines, when missing, hide no file (those of lines let go of among them); the rest is since
 *     the checkpoint: the gaps that may hide a change, the lines that cannot be read, and whether lines let go
 *     of may be of it. With no "checkpoint", nothing is said but "file_gaps" and "other_counts". Computer 0 is
 *     RAVINE_UNKNOWN_COMPUTER, and lines that do not read as they must are RAVINE_UNKNOWN_RECEIPT;
 *   "grain_gaps", {"computer":ID}: {"v":10,"gap_times":[NS,...]}, when the gaps of the record were, the last 4096
 *     read at most, in nanoseconds since 1970 and in the order read, those of lines let go of among them;
 *   "record_inspector", {"computer":ID,"seq":N,"sub":N}: one line, written so, and the matcher's opinion of it;
 *   "history_rows", {"first":N,"count":N,"computers":[ID,...],"categories":["checkpoint"|"fork"|"restore"|
 *     "boundary"|"lifecycle",...],"search":"..."}: each with the CALL that takes it back, if one does. One whose
 *     line was read has "time_ns", "line_seq", the line's number, and "record_of", the computer whose record it is
 *     of, null for the engine's own. "computer_names" is {"<ID>":"<name>",...}, the name of every computer of the
 *     history shown that the state or a line read names, whatever is listed: the numbers of an earlier history
 *     are other computers', which its entries name themselves;
 *   "diff", {"computer":ID,"from":CP,"to":CP}; "network", {"computer":ID}; "traffic"; and "aux", {"ask":ASK}:
 *     what the engine answered last to what the window shows;
 *   "job_result", {"id":N}: a job, which is forgotten once it ended and was read.
 *
 * The four below are asked at the pace the window draws, and allocate nothing but for a receipt. A computer of
 * which no record was read is RAVINE_UNKNOWN_COMPUTER, and a receipt that the lines held do not say where to
 * cut, one to checkpoint 0 among them, is RAVINE_UNKNOWN_RECEIPT. NULL with a cap over 0 is
 * RAVINE_INVALID_ARGUMENT.
 *
 * ravine_presenter_grain_project: fills the cap columns at cols with the bench asked for, cap in out_len.
 *
 * ravine_presenter_stratum_counts: what the aperture shows of a computer at now_ns: the lines of the last
 * five minutes by kind, and a particle for each of the last of them, those that must be seen first.
 * ravine_presenter_receipt_aperture: the same of a receipt, from a checkpoint, 0 for the one before, to
 * another, whose particles share out by its lines and are the same each time. Both write the first cap
 * particles, of RAVINE_APERTURE_SLOTS at most, and how many there are in out_len.
 *
 * ravine_presenter_feed_meta: what is held of a computer's record, by numbers that move on as it does. */
typedef uint64_t RavinePresenter;
/* What becomes of the engine of this Mac when the presenter closes. */
typedef enum RavineQuitMode {
    RAVINE_QUIT_DETACH = 0,
    RAVINE_QUIT_STOP_IDLE = 1,
    RAVINE_QUIT_STOP_ALL = 2
} RavineQuitMode;
/* The bits of dirty_mask. */
typedef enum RavineTopic {
    RAVINE_TOPIC_FLEET = 1,
    RAVINE_TOPIC_PROJECTION = 2,
    RAVINE_TOPIC_ACTIONS = 4,
    RAVINE_TOPIC_RECORD = 8,
    RAVINE_TOPIC_HISTORY = 16,
    RAVINE_TOPIC_AUX = 32,
    RAVINE_TOPIC_JOBS = 64
} RavineTopic;
typedef struct RavineVersions {
    uint64_t total; /* moves on with any of those below */
    uint64_t dirty_mask;
    uint64_t fleet;
    uint64_t projection;
    uint64_t actions;
    uint64_t record;
    uint64_t history;
    uint64_t aux;
    uint64_t jobs;
    uint64_t reserved[7];
} RavineVersions;
/* What a line is shown as. */
typedef enum RavineLineKind {
    RAVINE_LINE_MODEL = 0,
    RAVINE_LINE_TOOL = 1,
    RAVINE_LINE_FILE = 2,
    RAVINE_LINE_HOST = 3,
    RAVINE_LINE_DENIED = 4,
    RAVINE_LINE_REPORT = 5,
    RAVINE_LINE_GAP = 6,
    RAVINE_LINE_UNREADABLE = 7
} RavineLineKind;
/* The marks of a column: a refusal, a control or an event of the engine's, a line that does not read and a
 * gap in the record. */
typedef enum RavineGrainFlag {
    RAVINE_GRAIN_DENIED = 1,
    RAVINE_GRAIN_CONTROL = 2,
    RAVINE_GRAIN_UNREADABLE = 4,
    RAVINE_GRAIN_GAP = 8
} RavineGrainFlag;
#define RAVINE_APERTURE_SLOTS 12
typedef struct RavineGrainReq {
    uint64_t computer;
    int64_t t0_ns; /* the first moment drawn, and the last */
    int64_t t1_ns;
    uint64_t from_checkpoint; /* the receipt drawn; both 0 for the whole record */
    uint64_t to_checkpoint;
    uint32_t host;
    bool keeps_later; /* the last column holds what came after t1_ns too */
    uint8_t reserved[3];
} RavineGrainReq;
typedef struct RavineGrainCol {
    uint64_t counts[5]; /* of models, tools, files, hosts and reports */
    uint8_t flags;      /* RavineGrainFlag */
    uint8_t reserved[7];
} RavineGrainCol;
typedef struct RavineStratumCounts {
    uint32_t of_kind[8]; /* by RavineLineKind */
    uint64_t total;
    uint64_t overflow;      /* the lines no particle stands for */
    int64_t next_change_ns; /* when they are others with no line come; INT64_MAX for never */
    bool is_idle;
    bool has_gap; /* a recent one */
    uint8_t reserved[6];
} RavineStratumCounts;
typedef struct RavineApertureParticle {
    uint64_t seq; /* its line, or the one before a line that names no number */
    uint64_t computer;
    double u; /* its place, from -1 to 1 */
    double v;
    uint32_t kind; /* RavineLineKind */
    uint32_t summary_len;
    uint8_t summary[184]; /* UTF-8, with nothing in it that goes unseen */
} RavineApertureParticle;
typedef struct RavineReceiptSlot {
    float u;
    float v;
    uint32_t kind; /* RavineLineKind */
    uint32_t reserved;
} RavineReceiptSlot;
typedef struct RavineFeedMeta {
    uint64_t log_version;
    uint64_t grain_version;
    uint64_t last_seq; /* the highest line read; 0 for none */
    int64_t first_ns;  /* the first moment of every line read; INT64_MIN for none */
    uint64_t bad_seq;  /* the line the last check found wrong; 0 for none */
    uint32_t lines;    /* held, and the reports among them */
    uint32_t reports;
    uint32_t pulses; /* moves on when models, tools or files came: pulse_stratum, 0, 1 or 2 */
    uint32_t pulse_stratum;
    uint32_t denials;  /* moves on when a refusal came */
    bool is_bad;       /* the last check found the record wrong */
    bool is_unchecked; /* the last check could not run */
    bool may_lack_lines;
    uint8_t reserved;
} RavineFeedMeta;
int32_t ravine_presenter_open(const uint8_t *cfg, size_t cfg_len, RavinePresenter *out);
int32_t ravine_presenter_wake_fd(RavinePresenter p);
int32_t ravine_presenter_close(RavinePresenter p, int32_t quit_mode, uint32_t timeout_ms);
int32_t ravine_presenter_poll_versions(RavinePresenter p, RavineVersions *out);
int32_t ravine_presenter_show(RavinePresenter p, const uint8_t *view, size_t view_len);
int32_t ravine_presenter_act(RavinePresenter p, const uint8_t *action, size_t action_len, uint8_t *secret, size_t secret_len, uint64_t *out_id);
int32_t ravine_presenter_read(RavinePresenter p, const uint8_t *query, size_t query_len, uint8_t *out, size_t out_cap, size_t *out_len);
int32_t ravine_presenter_grain_project(RavinePresenter p, const RavineGrainReq *req, RavineGrainCol *cols, size_t cap, size_t *out_len);
int32_t ravine_presenter_stratum_counts(RavinePresenter p, uint32_t host_idx, uint64_t computer, int64_t now_ns,
                                        RavineStratumCounts *out, RavineApertureParticle *particles, size_t cap, size_t *out_len);
int32_t ravine_presenter_receipt_aperture(RavinePresenter p, uint32_t host_idx, uint64_t computer, uint64_t from_checkpoint, uint64_t to_checkpoint,
                                          RavineStratumCounts *out, RavineReceiptSlot *slots, size_t cap, size_t *out_len);
int32_t ravine_presenter_feed_meta(RavinePresenter p, uint32_t host_idx, uint64_t computer, RavineFeedMeta *out);

#ifdef __cplusplus
}
#endif

#endif /* RAVINE_CLIENT_H */
