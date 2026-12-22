// The TLS the boundary needs from a library, and nothing else: a server side that presents a
// certificate made elsewhere, a client side that checks the host against one file of roots, and
// what went wrong when a handshake fails. One implementation, tlsglue.c, compiles against
// OpenSSL 3 and 4, BoringSSL and LibreSSL.
#ifndef RAVINE_TLSGLUE_H
#define RAVINE_TLSGLUE_H

#include <stddef.h>
#include <stdint.h>

typedef struct stls_ctx stls_ctx;
typedef struct stls_conn stls_conn;

// What a handshake or a connection failed on.
typedef struct stls_fail {
    int ssl_error;      // the library's error class (SSL_get_error)
    int alert_received; // the alert the peer sent, or -1
    int alert_sent;     // the alert this side sent, or -1
    long verify;        // why the peer's certificate was refused, 0 when it was not
    int cert_sent;      // server side: whether the certificate went out before the failure
    int hello_seen;     // server side: whether a ClientHello was read
    int eof;            // the peer closed without saying so in TLS
    char detail[200];   // the library's own words
} stls_fail;

enum { STLS_DONE = 1, STLS_WANT_READ = 0, STLS_WANT_WRITE = -1, STLS_FAILED = -2 };
enum { STLS_IO_END = 0, STLS_IO_WANT_READ = -1, STLS_IO_WANT_WRITE = -2, STLS_IO_FAILED = -3 };

const char *stls_library(void);
// The settings every context is made with, as text, for the record.
const char *stls_settings(void);

// A context for the side that faces the computer (server = 1) or the host (server = 0).
// `roots_pem` is the one file of authorities the client side trusts; nothing else is loaded.
stls_ctx *stls_ctx_new(int server, const char *roots_pem, int min_tls13, char *err, size_t err_len);
// Gives a server context the authority's certificate and the private key of every host's
// certificate, both DER, parsed once for every connection. Returns 1 on success, 0 on failure.
int stls_ctx_set_server_creds(stls_ctx *ctx, const uint8_t *chain, size_t chain_len,
                              const uint8_t *key, size_t key_len);
void stls_ctx_free(stls_ctx *ctx);

// Towards the computer: presents `leaf` (DER), and after it the authority given to `ctx` with
// `stls_ctx_set_server_creds`, which comes first. Selects `alpn` if the program offers it; with NULL, no protocol is selected.
stls_conn *stls_server_new(stls_ctx *ctx, int fd, const uint8_t *leaf, size_t leaf_len,
                           const char *alpn);
// Towards the host: names `host`, checks its certificate for that name, and offers `alpn_wire`
// (each protocol with its length before it).
stls_conn *stls_client_new(stls_ctx *ctx, int fd, const char *host, const uint8_t *alpn_wire, size_t alpn_wire_len);

// Has the connection read `bytes` before what its socket holds: a hello already taken from it.
// Called before the handshake; `bytes` stay where they are until it ends. 0 when it cannot.
int stls_read_first(stls_conn *c, const uint8_t *bytes, size_t len);
int stls_handshake(stls_conn *c);
int stls_read(stls_conn *c, void *buf, int len);
int stls_write(stls_conn *c, const void *buf, int len);
int stls_pending(stls_conn *c);
// Says the connection ends, in TLS. Best effort: the socket is closed by the caller.
// Says goodbye in TLS. `STLS_IO_WANT_WRITE` when the socket has no room for it yet: call it again
// once it has. Anything else is as far as it goes.
int stls_shutdown(stls_conn *c);
void stls_free(stls_conn *c);

void stls_failure(stls_conn *c, stls_fail *out);
const char *stls_version(stls_conn *c);
const char *stls_cipher(stls_conn *c);
// The protocol agreed after the handshake, or length 0.
size_t stls_alpn(stls_conn *c, const uint8_t **protocol);
// Server side: the name the library read in the ClientHello, or NULL.
const char *stls_server_name(stls_conn *c);
const char *stls_verify_text(long verify);

#endif
