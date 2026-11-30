/* TLS for the WebSocket port (DESIGN.md, Part 5): OpenSSL, ChaCha20-Poly1305
   only, every call non-blocking. Without WITH_TLS (make TLS=0) the calls are
   stubs that fail, and nothing else changes. */
#ifndef PIRATE_WEBSDR_TLS_H
#define PIRATE_WEBSDR_TLS_H

#include <stddef.h>
#include <sys/types.h>

struct tls_conn;			/* one connection; opaque here */

/* What a call that did not finish is waiting for (the poll() events to use). */
#define TLS_WANT_READ 1
#define TLS_WANT_WRITE 2

#ifdef WITH_TLS

/* Remembers where the certificate pair is (<dir>/server.crt, server.key) and
   tries to load it. 0 even when it is not there yet: handshakes then fail
   until it appears. -1 only when TLS cannot be set up at all. */
int tls_init(const char *cert_dir);

/* A connection for an accepted socket (not yet handshaken), after looking
   whether the pair on disk has changed. NULL when there is no certificate to
   serve, or no memory. */
struct tls_conn *tls_new(int fd);

/* 1 done; 0 not yet (*want says what for); -1 failed (err says why). */
int tls_handshake(struct tls_conn *t, int *want, char *err, size_t errsz);

/* Like recv() and send(): bytes; 0 for the peer's end of stream (read only);
   -1 with errno EAGAIN when it must wait (*want says for what), or EIO. */
ssize_t tls_read(struct tls_conn *t, void *buf, size_t n, int *want);
ssize_t tls_write(struct tls_conn *t, const void *buf, size_t n, int *want);

/* Bytes already decrypted and not yet read: poll() cannot see those. */
int tls_pending(struct tls_conn *t);

/* Says goodbye (close_notify), once, without waiting for the answer. */
void tls_shutdown(struct tls_conn *t);

/* Frees it; the socket is the caller's to close. */
void tls_free(struct tls_conn *t);

const char *tls_cipher(struct tls_conn *t);

#else

static inline int tls_init(const char *d) { (void)d; return -1; }
static inline struct tls_conn *tls_new(int fd) { (void)fd; return NULL; }
static inline int tls_handshake(struct tls_conn *t, int *want, char *err, size_t errsz)
{
	(void)t; (void)want; (void)err; (void)errsz;
	return -1;
}
static inline ssize_t tls_read(struct tls_conn *t, void *buf, size_t n, int *want)
{
	(void)t; (void)buf; (void)n; (void)want;
	return -1;
}
static inline ssize_t tls_write(struct tls_conn *t, const void *buf, size_t n, int *want)
{
	(void)t; (void)buf; (void)n; (void)want;
	return -1;
}
static inline int tls_pending(struct tls_conn *t) { (void)t; return 0; }
static inline void tls_shutdown(struct tls_conn *t) { (void)t; }
static inline void tls_free(struct tls_conn *t) { (void)t; }
static inline const char *tls_cipher(struct tls_conn *t) { (void)t; return ""; }

#endif

#endif
