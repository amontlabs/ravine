// See tlsglue.h. The settings are written here once and applied to every context
// (`ending-the-encrypted-connection`: "the versions and settings of the encryption are written
// down and tested, not left to defaults").

#include "tlsglue.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

// TLS 1.3 suites, all AEAD. BoringSSL fixes its own list of the same three and has no call to set
// them.
#define SUITES_13 "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256"
// TLS 1.2 suites: an ephemeral key exchange and an AEAD cipher, nothing else.
#define SUITES_12                                                                                       \
    "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:"          \
    "ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
// Key exchange groups. The hybrid with ML-KEM comes first where the library has it.
#define GROUPS_PQ "X25519MLKEM768:X25519:P-256:P-384"
#define GROUPS "X25519:P-256:P-384"

struct stls_ctx {
    SSL_CTX *ctx;
    int server;
    X509 *ca;
    EVP_PKEY *leaf_key;
    stls_root_finder finder;
};

// The most certificates of a host given to the finder, and the largest root it can name.
#define FINDER_CERTS 16
#define FINDER_ROOT 16384

struct stls_conn {
    SSL *ssl;
    int server;
    int alert_received;
    int alert_sent;
    int cert_sent;
    int hello_seen;
    int last_error;
    int eof;
    // What the connection reads once it has read the bytes given to it first, or null.
    BIO *socket_in;
    // The protocol the server side selects, with its length before it.
    uint8_t alpn[34];
    char detail[200];
};

static _Atomic int g_pq_groups = 0;

#if defined(OPENSSL_IS_BORINGSSL)
#define SUITES_13_NOTE " (fixed by the library)"
#else
#define SUITES_13_NOTE ""
#endif
#define SETTINGS_PREFIX                                                                                 \
    "versions TLS 1.2 to 1.3 (1.3 only towards the computer when asked); TLS 1.3 suites " SUITES_13     \
    SUITES_13_NOTE "; TLS 1.2 suites " SUITES_12 "; groups "
#define SETTINGS_SUFFIX                                                                                 \
    "; no compression; no renegotiation; no session tickets; no early data; "                           \
    "the host's certificate checked against one file of roots, or on a Mac the root of Apple's that macOS "  \
    "trusts it by, and for the host's name, partial wildcards refused"

const char *stls_library(void) {
#if defined(OPENSSL_IS_BORINGSSL)
    return "BoringSSL";
#elif defined(LIBRESSL_VERSION_TEXT)
    return LIBRESSL_VERSION_TEXT;
#else
    return OpenSSL_version(OPENSSL_VERSION);
#endif
}

const char *stls_settings(void) {
    return atomic_load_explicit(&g_pq_groups, memory_order_relaxed)
               ? SETTINGS_PREFIX GROUPS_PQ SETTINGS_SUFFIX
               : SETTINGS_PREFIX GROUPS SETTINGS_SUFFIX;
}

static void last_error_text(char *out, size_t len) {
    unsigned long e = ERR_peek_last_error();
    if (e == 0) {
        snprintf(out, len, "no library error");
        return;
    }
    ERR_error_string_n(e, out, len);
}

static void msg_cb(int write_p, int version, int content_type, const void *buf, size_t len, SSL *ssl, void *arg) {
    (void)version;
    (void)ssl;
    stls_conn *c = arg;
    const unsigned char *p = buf;
    if (content_type == 21 && len >= 2) {
        if (write_p) c->alert_sent = p[1]; else c->alert_received = p[1];
    } else if (content_type == 22 && len >= 1) {
        if (write_p && p[0] == 11) c->cert_sent = 1;
        if (!write_p && p[0] == 1) c->hello_seen = 1;
    }
}

static int alpn_select_cb(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                          const unsigned char *in, unsigned int inlen, void *arg) {
    (void)arg;
    stls_conn *c = SSL_get_ex_data(ssl, 0);
    if (!c || c->alpn[0] == 0) return SSL_TLSEXT_ERR_NOACK;
    // The one protocol decided before the handshake, if the program offers it.
    for (unsigned int i = 0; i < inlen;) {
        unsigned int n = in[i];
        if (i + 1 + n > inlen) break;
        if (n == c->alpn[0] && memcmp(in + i + 1, c->alpn + 1, n) == 0) {
            *out = in + i + 1;
            *outlen = (unsigned char)n;
            return SSL_TLSEXT_ERR_OK;
        }
        i += 1 + n;
    }
    // The program offers protocols and not this one: the handshake fails, as RFC 7301 says.
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

// Whether a check failed only because the host's certificate leads to no root of the file: its issuer is
// in neither the file nor what the host sent, or the host sent a root the file does not hold.
static int leads_to_no_root(int why) {
    return why == X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT || why == X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY ||
           why == X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN;
}

// The root the finder names for the certificates under check, or NULL.
static X509 *find_root(stls_root_finder finder, const char *host, int64_t at, X509 *leaf, STACK_OF(X509) *sent) {
    unsigned char *certs[FINDER_CERTS];
    size_t lens[FINDER_CERTS];
    size_t n = 0;
    X509 *root = NULL;
    uint8_t *der = malloc(FINDER_ROOT);
    int count = sent ? (int)sk_X509_num(sent) : 0;
    for (int i = -1; i < count && n < FINDER_CERTS; i++) {
        X509 *cert = i < 0 ? leaf : sk_X509_value(sent, (size_t)i);
        if (i >= 0 && cert == leaf) continue;
        certs[n] = NULL;
        int len = i2d_X509(cert, &certs[n]);
        if (len <= 0) break;
        lens[n++] = (size_t)len;
    }
    if (der && n > 0) {
        size_t len = finder(host, at, (const uint8_t *const *)certs, lens, n, der, FINDER_ROOT);
        const unsigned char *p = der;
        if (len > 0 && len <= FINDER_ROOT) root = d2i_X509(NULL, &p, (long)len);
    }
    for (size_t i = 0; i < n; i++) OPENSSL_free(certs[i]);
    free(der);
    return root;
}

// Checks a host's certificate against the file of roots. When it leads to none of them, the check is
// made again, with the same parameters, against the one root the finder names.
static int check_host(stls_ctx *ctx, X509_STORE_CTX *check, const char *host, int64_t at) {
    if (X509_verify_cert(check) == 1) return 1;
    if (!ctx->finder || !host || !leads_to_no_root(X509_STORE_CTX_get_error(check))) return 0;
    X509 *leaf = X509_STORE_CTX_get0_cert(check);
    STACK_OF(X509) *sent = X509_STORE_CTX_get0_untrusted(check);
    X509 *root = find_root(ctx->finder, host, at, leaf, sent);
    if (!root) {
        ERR_clear_error();
        return 0;
    }
    int passed = 0;
    X509_STORE *store = X509_STORE_new();
    X509_STORE_CTX *again = X509_STORE_CTX_new();
    if (store && again && X509_STORE_add_cert(store, root) == 1 && X509_STORE_CTX_init(again, store, leaf, sent) == 1 &&
        X509_VERIFY_PARAM_set1(X509_STORE_CTX_get0_param(again), X509_STORE_CTX_get0_param(check)) == 1) {
        passed = X509_verify_cert(again) == 1;
        // What is wrong with the certificate once its root is known is the reason to give. A check that
        // could not be made leaves the first reason.
        int why = X509_STORE_CTX_get_error(again);
        if (passed || why != X509_V_OK) X509_STORE_CTX_set_error(check, passed ? X509_V_OK : why);
    }
    X509_STORE_CTX_free(again);
    X509_STORE_free(store);
    X509_free(root);
    // The failure of the first check does not stand in for the next one's.
    if (passed) ERR_clear_error();
    return passed;
}

static int check_host_cb(X509_STORE_CTX *check, void *arg) {
    SSL *ssl = X509_STORE_CTX_get_ex_data(check, SSL_get_ex_data_X509_STORE_CTX_idx());
    return check_host(arg, check, ssl ? SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name) : NULL, 0);
}

stls_ctx *stls_ctx_new(int server, const char *roots_pem, int min_tls13, char *err, size_t err_len) {
    SSL_CTX *ctx = SSL_CTX_new(server ? TLS_server_method() : TLS_client_method());
    if (!ctx) {
        last_error_text(err, err_len);
        return NULL;
    }
    int ok = SSL_CTX_set_min_proto_version(ctx, min_tls13 ? TLS1_3_VERSION : TLS1_2_VERSION) &&
             SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) &&
             SSL_CTX_set_cipher_list(ctx, SUITES_12);
#if !defined(OPENSSL_IS_BORINGSSL)
    ok = ok && SSL_CTX_set_ciphersuites(ctx, SUITES_13);
#endif
    if (ok) {
        if (SSL_CTX_set1_groups_list(ctx, GROUPS_PQ) == 1) {
            atomic_store_explicit(&g_pq_groups, 1, memory_order_relaxed);
        } else {
            ERR_clear_error();
            ok = SSL_CTX_set1_groups_list(ctx, GROUPS) == 1;
        }
    }
    if (!ok) {
        last_error_text(err, err_len);
        SSL_CTX_free(ctx);
        return NULL;
    }
    SSL_CTX_set_mode(ctx, SSL_MODE_RELEASE_BUFFERS);
    SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_NO_TICKET
#ifdef SSL_OP_NO_RENEGOTIATION
                                 | SSL_OP_NO_RENEGOTIATION
#endif
    );
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
#if !defined(OPENSSL_IS_BORINGSSL) && !defined(LIBRESSL_VERSION_NUMBER)
    // No tickets after a TLS 1.3 handshake either.
    SSL_CTX_set_num_tickets(ctx, 0);
#endif
    if (server) {
        SSL_CTX_set_alpn_select_cb(ctx, alpn_select_cb, NULL);
    } else {
        // Hosts are held to keys and signatures of 112 bits of security at least: no RSA under
        // 2048 bits, no SHA-1 signature.
        SSL_CTX_set_security_level(ctx, 2);
        // Only the roots of this one file. The library's default locations are never loaded.
        if (!roots_pem || SSL_CTX_load_verify_locations(ctx, roots_pem, NULL) != 1) {
            last_error_text(err, err_len);
            SSL_CTX_free(ctx);
            return NULL;
        }
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    }
    stls_ctx *out = calloc(1, sizeof *out);
    if (!out) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    out->ctx = ctx;
    out->server = server;
    if (!server) SSL_CTX_set_cert_verify_callback(ctx, check_host_cb, out);
    return out;
}

int stls_ctx_set_server_creds(stls_ctx *ctx, const uint8_t *chain, size_t chain_len,
                              const uint8_t *key, size_t key_len) {
    if (!ctx || !ctx->server || !chain || !key) return 0;
    const unsigned char *p = chain;
    X509 *ca = d2i_X509(NULL, &p, (long)chain_len);
    p = key;
    EVP_PKEY *pkey = d2i_AutoPrivateKey(NULL, &p, (long)key_len);
    if (!ca || !pkey) {
        X509_free(ca);
        EVP_PKEY_free(pkey);
        return 0;
    }
    X509_free(ctx->ca);
    EVP_PKEY_free(ctx->leaf_key);
    ctx->ca = ca;
    ctx->leaf_key = pkey;
    return 1;
}

void stls_ctx_set_root_finder(stls_ctx *ctx, stls_root_finder finder) { ctx->finder = finder; }

void stls_ctx_free(stls_ctx *ctx) {
    if (!ctx) return;
    X509_free(ctx->ca);
    EVP_PKEY_free(ctx->leaf_key);
    SSL_CTX_free(ctx->ctx);
    free(ctx);
}

static stls_conn *conn_new(stls_ctx *ctx, int fd) {
    stls_conn *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->ssl = SSL_new(ctx->ctx);
    if (!c->ssl || SSL_set_fd(c->ssl, fd) != 1) {
        if (c->ssl) SSL_free(c->ssl);
        free(c);
        return NULL;
    }
    c->server = ctx->server;
    c->alert_received = -1;
    c->alert_sent = -1;
    SSL_set_ex_data(c->ssl, 0, c);
    SSL_set_msg_callback(c->ssl, msg_cb);
    SSL_set_msg_callback_arg(c->ssl, c);
    return c;
}

stls_conn *stls_server_new(stls_ctx *ctx, int fd, const uint8_t *leaf, size_t leaf_len,
                           const char *alpn) {
    stls_conn *c = conn_new(ctx, fd);
    if (!c) return NULL;
    const unsigned char *p = leaf;
    X509 *cert = d2i_X509(NULL, &p, (long)leaf_len);
    int ok = cert && ctx->ca && ctx->leaf_key && SSL_use_certificate(c->ssl, cert) == 1 &&
             SSL_use_PrivateKey(c->ssl, ctx->leaf_key) == 1 && SSL_add1_chain_cert(c->ssl, ctx->ca) == 1;
    X509_free(cert);
    if (!ok) {
        last_error_text(c->detail, sizeof c->detail);
        stls_free(c);
        return NULL;
    }
    if (alpn && strlen(alpn) < sizeof c->alpn - 1) {
        c->alpn[0] = (uint8_t)strlen(alpn);
        memcpy(c->alpn + 1, alpn, c->alpn[0]);
    }
    SSL_set_accept_state(c->ssl);
    return c;
}

// Makes `param` accept only a certificate for `host`.
static int hold_to_name(X509_VERIFY_PARAM *param, const char *host) {
    // A certificate with no DNS name is not checked against its common name: the name must be
    // a subject alternative name.
    X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
    // The name is checked through the verification parameters, the one call every library of the
    // family has under the same name.
    return X509_VERIFY_PARAM_set1_host(param, host, strlen(host)) == 1;
}

stls_conn *stls_client_new(stls_ctx *ctx, int fd, const char *host, const uint8_t *alpn_wire, size_t alpn_wire_len) {
    stls_conn *c = conn_new(ctx, fd);
    if (!c) return NULL;
    int ok = SSL_set_tlsext_host_name(c->ssl, host) == 1 && hold_to_name(SSL_get0_param(c->ssl), host);
    // SSL_set_alpn_protos answers 0 when it worked.
    if (ok && alpn_wire_len > 0) ok = SSL_set_alpn_protos(c->ssl, alpn_wire, (unsigned int)alpn_wire_len) == 0;
    if (!ok) {
        stls_free(c);
        return NULL;
    }
    SSL_set_connect_state(c->ssl);
    return c;
}

// Turns the library's answer to a call into the caller's cases.
static int classify(stls_conn *c, int rc, int want_read, int want_write, int failed, int zero_is_end) {
    int e = SSL_get_error(c->ssl, rc);
    if (zero_is_end && e == SSL_ERROR_ZERO_RETURN) return STLS_IO_END;
    c->last_error = e;
    if (e == SSL_ERROR_WANT_READ) return want_read;
    if (e == SSL_ERROR_WANT_WRITE) return want_write;
    if (e == SSL_ERROR_SYSCALL && ERR_peek_error() == 0) c->eof = 1;
    last_error_text(c->detail, sizeof c->detail);
#ifdef SSL_R_UNEXPECTED_EOF_WHILE_READING
    // The first error: the library then tries to send an alert, which a socket closed both ways
    // refuses, and that error comes after.
    if (e == SSL_ERROR_SSL && ERR_GET_REASON(ERR_peek_error()) == SSL_R_UNEXPECTED_EOF_WHILE_READING) c->eof = 1;
#endif
    ERR_clear_error();
    return failed;
}

int stls_read_first(stls_conn *c, const uint8_t *bytes, size_t len) {
    BIO *socket = SSL_get_rbio(c->ssl);
    BIO *first = BIO_new_mem_buf(bytes, (int)len);
    if (!socket || !first || BIO_up_ref(socket) != 1) {
        BIO_free(first);
        return 0;
    }
    // Read to its end, it asks to be tried again rather than say that the peer closed.
    BIO_set_mem_eof_return(first, -1);
    c->socket_in = socket;
    SSL_set0_rbio(c->ssl, first);
    return 1;
}

int stls_handshake(stls_conn *c) {
    ERR_clear_error();
    int rc = SSL_do_handshake(c->ssl);
    // Only a handshake that asks for more than the bytes given first goes on with the socket's: one
    // that failed on them keeps its error.
    if (rc != 1 && c->socket_in && SSL_get_error(c->ssl, rc) == SSL_ERROR_WANT_READ) {
        SSL_set0_rbio(c->ssl, c->socket_in);
        c->socket_in = NULL;
        ERR_clear_error();
        rc = SSL_do_handshake(c->ssl);
    }
    if (rc == 1) return STLS_DONE;
    return classify(c, rc, STLS_WANT_READ, STLS_WANT_WRITE, STLS_FAILED, 0);
}

int stls_read(stls_conn *c, void *buf, int len) {
    ERR_clear_error();
#ifdef SSL_OP_IGNORE_UNEXPECTED_EOF
    // A peer that ends its sending side without a goodbye may still read: the library would else
    // take that for the end of both ways. Set past the handshake, in which it is a failure.
    SSL_set_options(c->ssl, SSL_OP_IGNORE_UNEXPECTED_EOF);
#endif
    int rc = SSL_read(c->ssl, buf, len);
    if (rc > 0) return rc;
    if (SSL_get_error(c->ssl, rc) == SSL_ERROR_ZERO_RETURN && c->alert_received != SSL_AD_CLOSE_NOTIFY) {
        // The end, and no goodbye came before it.
        c->last_error = SSL_ERROR_ZERO_RETURN;
        c->eof = 1;
        return STLS_IO_FAILED;
    }
    return classify(c, rc, STLS_IO_WANT_READ, STLS_IO_WANT_WRITE, STLS_IO_FAILED, 1);
}

int stls_write(stls_conn *c, const void *buf, int len) {
    ERR_clear_error();
    int rc = SSL_write(c->ssl, buf, len);
    if (rc > 0) return rc;
    return classify(c, rc, STLS_IO_WANT_READ, STLS_IO_WANT_WRITE, STLS_IO_FAILED, 0);
}

int stls_pending(stls_conn *c) { return SSL_pending(c->ssl); }

int stls_shutdown(stls_conn *c) {
    ERR_clear_error();
    int rc = SSL_shutdown(c->ssl);
    int waits = rc < 0 && SSL_get_error(c->ssl, rc) == SSL_ERROR_WANT_WRITE;
    ERR_clear_error();
    return waits ? STLS_IO_WANT_WRITE : STLS_IO_END;
}

void stls_free(stls_conn *c) {
    if (!c) return;
    if (c->ssl) SSL_free(c->ssl);
    BIO_free(c->socket_in);
    free(c);
}

void stls_failure(stls_conn *c, stls_fail *out) {
    memset(out, 0, sizeof *out);
    out->ssl_error = c->last_error;
    out->alert_received = c->alert_received;
    out->alert_sent = c->alert_sent;
    out->verify = c->server ? 0 : SSL_get_verify_result(c->ssl);
    out->cert_sent = c->cert_sent;
    out->hello_seen = c->hello_seen;
    out->eof = c->eof;
    snprintf(out->detail, sizeof out->detail, "%s", c->detail);
}

const char *stls_version(stls_conn *c) { return SSL_get_version(c->ssl); }

const char *stls_cipher(stls_conn *c) {
    const SSL_CIPHER *cipher = SSL_get_current_cipher(c->ssl);
    return cipher ? SSL_CIPHER_get_name(cipher) : "";
}

size_t stls_alpn(stls_conn *c, const uint8_t **protocol) {
    unsigned int len = 0;
    SSL_get0_alpn_selected(c->ssl, protocol, &len);
    return len;
}

const char *stls_server_name(stls_conn *c) { return SSL_get_servername(c->ssl, TLSEXT_NAMETYPE_host_name); }

const char *stls_verify_text(long verify) { return X509_verify_cert_error_string(verify); }

long stls_check_chain(stls_ctx *ctx, const char *host, int64_t at, const uint8_t *const *certs, const size_t *lens, size_t n) {
    long verdict = -1;
    X509 *leaf = NULL;
    STACK_OF(X509) *sent = sk_X509_new_null();
    X509_STORE_CTX *check = X509_STORE_CTX_new();
    int ok = sent && check && !ctx->server;
    for (size_t i = 0; ok && i < n; i++) {
        const unsigned char *p = certs[i];
        X509 *cert = d2i_X509(NULL, &p, (long)lens[i]);
        ok = cert && sk_X509_push(sent, cert) > 0;
        if (!ok) X509_free(cert);
        if (ok && i == 0) leaf = cert;
    }
    // As the library sets a check up in a handshake.
    ok = ok && leaf && X509_STORE_CTX_init(check, SSL_CTX_get_cert_store(ctx->ctx), leaf, sent) == 1 &&
         X509_STORE_CTX_set_default(check, "ssl_server") == 1;
    if (ok) {
        X509_VERIFY_PARAM *param = X509_STORE_CTX_get0_param(check);
        X509_VERIFY_PARAM_set_auth_level(param, SSL_CTX_get_security_level(ctx->ctx));
        X509_VERIFY_PARAM_set_time(param, (time_t)at);
        if (hold_to_name(param, host)) {
            int passed = check_host(ctx, check, host, at);
            verdict = X509_STORE_CTX_get_error(check);
            if (passed != 1 && verdict == X509_V_OK) verdict = X509_V_ERR_UNSPECIFIED;
        }
    }
    X509_STORE_CTX_free(check);
    sk_X509_pop_free(sent, X509_free);
    ERR_clear_error();
    return verdict;
}
