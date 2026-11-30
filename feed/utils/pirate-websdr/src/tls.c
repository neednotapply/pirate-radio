/*
 * TLS for the WebSocket port (DESIGN.md, Part 5), with OpenSSL.
 *
 * ChaCha20-Poly1305 only: the router has no AES hardware, and measured on it
 * ChaCha20-Poly1305 does 22 MB/s where AES-128-GCM does 8, with a HackRF's
 * stream at 4. Everything here is non-blocking: main.c drives the handshake
 * and the reads and writes from its poll() loop, and this file says what each
 * call that did not finish is waiting for.
 *
 * The certificate pair is looked at as each connection comes in, and loaded
 * again when either file's mtime or size has changed (the certificate is
 * renewed from time to time, by pirate-cert). A pair that does not load is
 * logged and the one before kept; with none yet, handshakes fail until a
 * pair appears.
 *
 * This is free software, licensed under the MIT license.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#include <openssl/err.h>
#include <openssl/ssl.h>

#include "tls.h"

/* TLS 1.2 (the cipher list) and TLS 1.3 (the cipher suites) are set apart */
#define CIPHERS_12 "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
#define CIPHERS_13 "TLS_CHACHA20_POLY1305_SHA256"

struct filesig {
	int ok;				/* the file is there */
	long long sec, nsec, size;
};

static SSL_CTX *ctx;			/* NULL: nothing to serve yet */
static char cert_file[512], key_file[512];
static struct filesig sig_cert, sig_key;
static int sig_known;

#ifdef __GNUC__
static void tls_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#endif

/* The same place main.c's log goes: stderr, which procd sends to the system log */
static void tls_log(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

/* The newest error OpenSSL has queued, as text; empties the queue. */
static void ssl_error_text(char *out, size_t n)
{
	unsigned long e = ERR_peek_last_error();

	if (e)
		ERR_error_string_n(e, out, n);
	else
		snprintf(out, n, "unknown error");
	ERR_clear_error();
}

static void file_sig(const char *path, struct filesig *s)
{
	struct stat st;

	memset(s, 0, sizeof(*s));
	if (stat(path, &st) != 0)
		return;
	s->ok = 1;
#ifdef __APPLE__
	s->sec = (long long)st.st_mtimespec.tv_sec;
	s->nsec = (long long)st.st_mtimespec.tv_nsec;
#else
	s->sec = (long long)st.st_mtim.tv_sec;
	s->nsec = (long long)st.st_mtim.tv_nsec;
#endif
	s->size = (long long)st.st_size;
}

static int sig_same(const struct filesig *a, const struct filesig *b)
{
	return a->ok == b->ok && a->sec == b->sec && a->nsec == b->nsec && a->size == b->size;
}

/* A context with the cipher rules and the pair on disk, or NULL and why. */
static SSL_CTX *make_ctx(char *err, size_t errsz)
{
	SSL_CTX *c = SSL_CTX_new(TLS_server_method());
	uint64_t opts;

	if (!c) {
		ssl_error_text(err, errsz);
		return NULL;
	}
	SSL_CTX_set_min_proto_version(c, TLS1_2_VERSION);
	if (SSL_CTX_set_cipher_list(c, CIPHERS_12) != 1 || SSL_CTX_set_ciphersuites(c, CIPHERS_13) != 1) {
		ssl_error_text(err, errsz);
		SSL_CTX_free(c);
		return NULL;
	}
	opts = SSL_OP_NO_COMPRESSION | SSL_OP_CIPHER_SERVER_PREFERENCE | SSL_OP_NO_TICKET;
#ifdef SSL_OP_NO_RENEGOTIATION
	opts |= SSL_OP_NO_RENEGOTIATION;
#endif
#ifdef SSL_OP_IGNORE_UNEXPECTED_EOF
	opts |= SSL_OP_IGNORE_UNEXPECTED_EOF;	/* a page that closes the socket is not an error */
#endif
	SSL_CTX_set_options(c, opts);
	SSL_CTX_set_session_cache_mode(c, SSL_SESS_CACHE_OFF);
	SSL_CTX_set_num_tickets(c, 0);		/* TLS 1.3 sends none: nothing is resumed here */
	/* a write that took part of what it was given says so; a retry may come
	   from the same bytes (main.c keeps them where they were); RELEASE_BUFFERS
	   gives an idle connection's buffers back (the router has little RAM) */
	SSL_CTX_set_mode(c, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER |
		SSL_MODE_RELEASE_BUFFERS);
	if (SSL_CTX_use_certificate_chain_file(c, cert_file) != 1 ||
	    SSL_CTX_use_PrivateKey_file(c, key_file, SSL_FILETYPE_PEM) != 1 ||
	    SSL_CTX_check_private_key(c) != 1) {
		ssl_error_text(err, errsz);
		SSL_CTX_free(c);
		return NULL;
	}
	return c;
}

/* Looks at the pair; loads it again when it is not the one loaded last. The
   files are looked at before they are read, so a pair replaced meanwhile
   shows up as changed at the next connection. A try that fails is not made
   again until a file changes (a renewal replaces the certificate and the key
   one after the other, so the first try can fail and the second not). */
static void reload_if_changed(void)
{
	struct filesig c, k;
	SSL_CTX *fresh, *old;
	char err[160];

	file_sig(cert_file, &c);
	file_sig(key_file, &k);
	if (sig_known && sig_same(&c, &sig_cert) && sig_same(&k, &sig_key))
		return;
	sig_known = 1;
	sig_cert = c;
	sig_key = k;
	if (!c.ok || !k.ok) {
		if (!ctx)
			tls_log("TLS: no certificate yet (%s, %s)", cert_file, key_file);
		return;
	}
	fresh = make_ctx(err, sizeof(err));
	if (!fresh) {
		tls_log("TLS: cannot load %s and %s: %s%s", cert_file, key_file, err,
			ctx ? " (keeping the pair before)" : "");
		return;
	}
	old = ctx;
	ctx = fresh;
	SSL_CTX_free(old);		/* connections made from it keep it alive */
	tls_log("TLS: certificate loaded from %s", cert_file);
}

int tls_init(const char *cert_dir)
{
	int n1 = snprintf(cert_file, sizeof(cert_file), "%s/server.crt", cert_dir);
	int n2 = snprintf(key_file, sizeof(key_file), "%s/server.key", cert_dir);

	if (n1 < 0 || n2 < 0 || (size_t)n1 >= sizeof(cert_file) || (size_t)n2 >= sizeof(key_file))
		return -1;
	if (OPENSSL_init_ssl(OPENSSL_INIT_LOAD_SSL_STRINGS | OPENSSL_INIT_LOAD_CRYPTO_STRINGS, NULL) != 1)
		return -1;
	reload_if_changed();
	return 0;
}

struct tls_conn *tls_new(int fd)
{
	SSL *s;

	reload_if_changed();
	if (!ctx)
		return NULL;
	ERR_clear_error();
	s = SSL_new(ctx);
	if (!s)
		return NULL;
	if (SSL_set_fd(s, fd) != 1) {
		SSL_free(s);
		return NULL;
	}
	SSL_set_accept_state(s);
	return (struct tls_conn *)s;
}

int tls_handshake(struct tls_conn *t, int *want, char *err, size_t errsz)
{
	SSL *s = (SSL *)t;
	int r, e;

	*want = 0;
	ERR_clear_error();
	r = SSL_accept(s);
	if (r == 1)
		return 1;
	e = SSL_get_error(s, r);
	if (e == SSL_ERROR_WANT_READ) {
		*want = TLS_WANT_READ;
		return 0;
	}
	if (e == SSL_ERROR_WANT_WRITE) {
		*want = TLS_WANT_WRITE;
		return 0;
	}
	if (e == SSL_ERROR_SYSCALL && ERR_peek_error() == 0)
		snprintf(err, errsz, "the peer hung up during the handshake");
	else
		ssl_error_text(err, errsz);
	ERR_clear_error();
	return -1;
}

ssize_t tls_read(struct tls_conn *t, void *buf, size_t n, int *want)
{
	SSL *s = (SSL *)t;
	int r, e;

	*want = 0;
	ERR_clear_error();
	r = SSL_read(s, buf, n > INT_MAX ? INT_MAX : (int)n);
	if (r > 0)
		return r;
	e = SSL_get_error(s, r);
	if (e == SSL_ERROR_ZERO_RETURN)
		return 0;			/* close_notify */
	if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) {
		*want = e == SSL_ERROR_WANT_READ ? TLS_WANT_READ : TLS_WANT_WRITE;
		errno = EAGAIN;
		return -1;
	}
	if (e == SSL_ERROR_SYSCALL && r == 0) {
		ERR_clear_error();
		return 0;			/* the socket closed without a close_notify */
	}
	ERR_clear_error();
	errno = EIO;
	return -1;
}

ssize_t tls_write(struct tls_conn *t, const void *buf, size_t n, int *want)
{
	SSL *s = (SSL *)t;
	int r, e;

	*want = 0;
	ERR_clear_error();
	r = SSL_write(s, buf, n > INT_MAX ? INT_MAX : (int)n);
	if (r > 0)
		return r;
	e = SSL_get_error(s, r);
	if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) {
		*want = e == SSL_ERROR_WANT_READ ? TLS_WANT_READ : TLS_WANT_WRITE;
		errno = EAGAIN;
		return -1;
	}
	ERR_clear_error();
	errno = EIO;
	return -1;
}

int tls_pending(struct tls_conn *t)
{
	return SSL_pending((SSL *)t) > 0;
}

void tls_shutdown(struct tls_conn *t)
{
	ERR_clear_error();
	SSL_shutdown((SSL *)t);
	ERR_clear_error();
}

void tls_free(struct tls_conn *t)
{
	SSL_free((SSL *)t);
}

const char *tls_cipher(struct tls_conn *t)
{
	const char *c = SSL_get_cipher_name((SSL *)t);

	return c ? c : "";
}
