/*
 * pirate-websdr: the radio behind the web UI's Listen page.
 *
 * Moves the raw 8-bit IQ samples of the HackRF or the RTL-SDR (through
 * SoapySDR) into a WebSocket, and takes the tuning back. No signal
 * processing: the browser does that, the router could not. DESIGN.md has
 * the protocol (Part 1) and the rules kept here (Part 3).
 *
 * One process, one thread, poll(). Sockets never block; a client too slow
 * for the stream loses frames, it never holds up the others or the radio.
 *
 * Besides that stream (Part 1 and 3), a client of the TLS port or the plain
 * one may take the USB of the HackRF or the RTL-SDR for itself, for Mayhem
 * Mobile (Part 5): the device side of that is usbpt.c, who may have it and
 * what is said about it is here.
 *
 * This is free software, licensed under the MIT license.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>

#include "clock.h"
#include "json.h"
#include "source.h"
#include "tls.h"
#include "usbpt.h"
#include "ws.h"

#define VERSION "0.1.1"
#define PROTO 1

#define DEFAULT_PORT 8073
#define DEFAULT_FREQ 98000000.0
#define DEFAULT_RATE 2400000.0

#define MAX_CLIENTS_LIMIT 8		/* --max-clients, at most */
#define MAX_SLOTS (MAX_CLIENTS_LIMIT + 2)	/* sockets: two more, to turn the extra away politely */
#define RX_SIZE 4096			/* a handshake's request, or a few commands */
#define TEXT_MAX 512			/* a command, at most */
#define FRAME_SAMPLES_MAX 48000
#define IQ_HEADER 8
#define TX_SIZE (WS_MAX_HEADER + IQ_HEADER + 2 * FRAME_SAMPLES_MAX)
#define MSG_MAX 1280			/* a text message to a client, at most */
#define MSG_QUEUE 12

#define TLS_MS 10000			/* to finish the TLS handshake */
#define HANDSHAKE_MS 5000		/* to send the request */
#define CLOSING_MS 1000			/* to hang up after being told to */
#define STALL_MS 10000			/* a socket that takes nothing for this long is dead */
#define STATUS_MS 1000
#define WATCHDOG_MS 3000		/* the radio, silent this long, has failed */
#define REOPEN_GAP_MS 2000		/* between closing a device and opening one */
#define RESTART_GAP_MS 500		/* between stopping its stream and starting it */
#define READ_MS 20			/* the longest wait for samples: the loop's beat */
#define IDLE_MS 250			/* the same, when nothing streams */
#define USB_LIST_MS 2000		/* how often the radios on the bus are looked for */
#define SWITCH_GAP_MS 30000		/* between two asks of a PortaPack to leave Mayhem mode */
#define HANDED_MS 15000			/* after SIGUSR1 the radio is a job's: no usb_open for this long */
#define USB_PUMP_MAX 8			/* bulk transfers sent in one turn of the loop, at most */

/* ---------- options ---------- */

static int opt_port = DEFAULT_PORT;
static int opt_tls_port;		/* 0: no TLS listener */
static const char *opt_cert_dir;
static const char *opt_bind;
static const char *opt_state_file;
static const char *opt_usb_radio_file;	/* which radio Mayhem Mobile gets (Part 5) */
static int opt_sim;
static long opt_linger_ms = 5000;
static int opt_max_clients = 4;
static int opt_any_origin;
static int opt_verbose;

static char my_name[65];		/* this machine's host name: a page under it is ours */

static volatile sig_atomic_t got_term, got_release;

/* ---------- clients ---------- */

struct msg {
	unsigned char op;
	unsigned short len;
	char data[MSG_MAX];
};

struct bufs {
	unsigned char tx[TX_SIZE];	/* the message on its way out, as on the wire */
	struct msg q[MSG_QUEUE];	/* text (and control) messages waiting, in order */
};

enum { ST_FREE, ST_TLS, ST_HTTP, ST_OPEN, ST_CLOSING };

struct client {
	int state;
	int fd;
	struct tls_conn *tls;		/* a client of the TLS port: its connection */
	int hs_out;			/* the handshake waits for the socket to take something */
	int wr_want, rd_want;		/* what the last write / read that had to wait waits for */
	int tls_bad;			/* the TLS connection broke: no goodbye to send */
	int usb_list;			/* gets usb_list messages */
	int ws;				/* got as far as a WebSocket */
	char addr[INET6_ADDRSTRLEN];
	long long t_state;		/* when it came into this state */
	long long t_progress;		/* when the socket last took something */
	unsigned char rx[RX_SIZE];
	size_t rxlen;
	struct bufs *b;
	size_t txlen, txoff;
	int qhead, qcount;
	int tail_status;		/* the last message queued is a status: a newer one replaces it */
	int close_after;		/* nothing more will be said: hang up once tx is out */
	int streaming;			/* gets IQ frames */
	int discont;			/* its next frame follows a gap */
	unsigned long dropped;		/* frames it missed since it opened */
};

static struct client clients[MAX_SLOTS];
static int n_slots;
static int n_streaming;

/* ---------- the radio ---------- */

static struct {
	const struct source_ops *ops;
	void *h;			/* NULL: no device open */
	char radio[8];			/* "hackrf" or "rtlsdr" */
	struct src_info info;
	int active;			/* the stream runs */
	int frame;			/* samples in a frame */
	int filled;			/* samples in the frame being put together */
	uint32_t seq;
	int discont_all;		/* the next frame follows a change, for everybody */
	unsigned long overflows;
	long long idle_since;		/* nobody has listened since (0: somebody does) */
	long long last_data;		/* samples last came */
	long long closed_at;		/* a device was last closed (0: never) */
	long long stopped_at;		/* its stream was last stopped (0: never) */
	unsigned long frames;		/* frames made since the log last said */
	long long said_at;		/* the log last said how it goes (--verbose) */
} dev;

static int8_t framebuf[2 * FRAME_SAMPLES_MAX];
static long long last_status;

/* The USB pass-through (Part 5): who has the radio's USB, and how it goes.
   The device itself, open or kept open, is usbpt's (usbpt_is_open()). */
static struct {
	int owner;			/* the slot of the client that has it (-1: none) */
	int pending;			/* the slot whose usb_open waits for the 2 s gap (-1: none) */
	int pending_kind;		/* the radio it waits for */
	long long pending_due;		/* when it may open */
	int mayhem;			/* the radio Mayhem Mobile is set to: USB_HACKRF, USB_RTLSDR, -1: either */
	int streaming;			/* bulk IN is read and sent */
	uint32_t seq;			/* the next frame's number */
	long long idle_since;		/* open, and nobody has it, since (0: never mind) */
	long long last_data;		/* a transfer last completed */
	long long list_at;		/* the bus was last looked at */
	struct usb_scan scan;		/* what it showed */
	char last_list[MSG_MAX];	/* the usb_list message the subscribers have */
	long long switch_at;		/* a PortaPack was last asked to switch (0: never) */
	long long handed_at;		/* SIGUSR1 last handed the radio to a job (0: never) */
	long long handed_ms;		/* for how long that holds (HANDED_MS; the tests shorten it) */
	pid_t switch_pid;		/* that ubus, until it is reaped */
} usbs;					/* owner and pending are set to -1 in main() */

static void client_pump(struct client *c);
static void client_drop(struct client *c, const char *why);
static void device_close(const char *why);
static void usb_client_gone(struct client *c);
static void usb_device_close(const char *why);
static void usb_drop(const char *reason);

/* ---------- log: stderr, which procd sends to the system log ---------- */

#ifdef __GNUC__
static void logmsg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#endif

static void logmsg(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

static const char *radio_name(const char *radio)
{
	return strcmp(radio, "hackrf") == 0 ? "HackRF" : "RTL-SDR";
}

/* A pass-through radio, as a person says it ("HackRF", "RTL-SDR"). */
static const char *kind_name_long(int kind)
{
	return kind == USB_RTLSDR ? "RTL-SDR" : "HackRF";
}

static int same_hz(double a, double b)
{
	return a - b < 0.5 && b - a < 0.5;
}

/* ---------- writing JSON ---------- */

struct sbuf {
	char *p;
	size_t cap, len;
	int bad;			/* it did not fit */
};

static void sb_init(struct sbuf *b, char *p, size_t cap)
{
	b->p = p;
	b->cap = cap;
	b->len = 0;
	b->bad = 0;
	p[0] = '\0';
}

static void sb_puts(struct sbuf *b, const char *s)
{
	size_t n = strlen(s);

	if (b->bad || b->len + n + 1 > b->cap) {
		b->bad = 1;
		return;
	}
	memcpy(b->p + b->len, s, n + 1);
	b->len += n;
}

/* A text as a JSON string. Only ASCII goes through: a text frame has to be
   valid UTF-8, and what a driver calls itself is not ours to vouch for. */
static void sb_str(struct sbuf *b, const char *s)
{
	char tmp[8];

	sb_puts(b, "\"");
	for (; *s; s++) {
		unsigned char ch = (unsigned char)*s;

		if (ch == '"' || ch == '\\') {
			tmp[0] = '\\';
			tmp[1] = (char)ch;
			tmp[2] = '\0';
		} else if (ch < 0x20) {
			snprintf(tmp, sizeof(tmp), "\\u%04x", (unsigned)ch);
		} else {
			tmp[0] = ch < 0x7f ? (char)ch : '?';
			tmp[1] = '\0';
		}
		sb_puts(b, tmp);
	}
	sb_puts(b, "\"");
}

/* A number: whole ones without a fraction, the others with as few digits
   as give the same number back (49.6, not 49.600000000000001). */
static void sb_num(struct sbuf *b, double v)
{
	char tmp[40];

	if (!(v == v) || v > 1e300 || v < -1e300)
		v = 0;
	if (v > -1e15 && v < 1e15 && v == (double)(long long)v) {
		snprintf(tmp, sizeof(tmp), "%.0f", v);
	} else {
		snprintf(tmp, sizeof(tmp), "%.15g", v);
		if (strtod(tmp, NULL) != v)
			snprintf(tmp, sizeof(tmp), "%.17g", v);
	}
	sb_puts(b, tmp);
}

static void sb_int(struct sbuf *b, unsigned long v)
{
	char tmp[24];

	snprintf(tmp, sizeof(tmp), "%lu", v);
	sb_puts(b, tmp);
}

/* ---------- messages out ---------- */

/* Queues a message for a client, behind what it is still being sent; text
   is never dropped, so one that lets its queue fill up is let go of. A
   status waiting at the end of the queue is replaced by a newer one. */
static void queue_msg(struct client *c, int op, const void *data, size_t len, int is_status)
{
	struct msg *m;

	if (c->state != ST_OPEN || c->close_after)
		return;
	if (len > MSG_MAX) {
		logmsg("%s: a message of %u bytes does not fit", c->addr, (unsigned)len);
		return;
	}
	if (is_status && c->qcount > 0 && c->tail_status) {
		m = &c->b->q[(c->qhead + c->qcount - 1) % MSG_QUEUE];
	} else {
		if (c->qcount == MSG_QUEUE) {
			client_drop(c, "it reads nothing");
			return;
		}
		m = &c->b->q[(c->qhead + c->qcount) % MSG_QUEUE];
		c->qcount++;
	}
	m->op = (unsigned char)op;
	m->len = (unsigned short)len;
	memcpy(m->data, data, len);
	c->tail_status = is_status;
	client_pump(c);
}

static void send_json(struct client *c, struct sbuf *b, int is_status)
{
	if (b->bad) {
		logmsg("%s: a message did not fit, and was not sent", c->addr);
		return;
	}
	queue_msg(c, WS_OP_TEXT, b->p, b->len, is_status);
}

static void send_hello(struct client *c)
{
	char buf[MSG_MAX];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"hello\",\"proto\":");
	sb_int(&b, PROTO);
	sb_puts(&b, ",\"server\":\"pirate-websdr " VERSION "\",\"sim\":");
	sb_puts(&b, opt_sim ? "true" : "false");
	sb_puts(&b, ",\"open\":");
	/* a device only kept open for a while, with nobody on it, is nobody's */
	if (dev.h && n_streaming > 0)
		sb_str(&b, dev.radio);
	else
		sb_puts(&b, "null");
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

static void send_info(struct client *c)
{
	char buf[MSG_MAX];
	struct sbuf b;
	int i;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"info\",\"radio\":");
	sb_str(&b, dev.radio);
	sb_puts(&b, ",\"label\":");
	sb_str(&b, dev.info.label);
	sb_puts(&b, ",\"freq\":");
	sb_num(&b, dev.info.freq);
	sb_puts(&b, ",\"rate\":");
	sb_num(&b, dev.info.rate);
	sb_puts(&b, ",\"frame\":");
	sb_int(&b, (unsigned long)dev.frame);
	sb_puts(&b, ",\"rates\":[");
	for (i = 0; i < dev.info.nrates; i++) {
		if (i)
			sb_puts(&b, ",");
		sb_num(&b, dev.info.rates[i]);
	}
	sb_puts(&b, "],\"range\":[");
	sb_num(&b, dev.info.range_lo);
	sb_puts(&b, ",");
	sb_num(&b, dev.info.range_hi);
	sb_puts(&b, "],\"gains\":[");
	for (i = 0; i < dev.info.ngains; i++) {
		const struct src_gain *g = &dev.info.gains[i];

		sb_puts(&b, i ? ",{\"name\":" : "{\"name\":");
		sb_str(&b, g->name);
		sb_puts(&b, ",\"min\":");
		sb_num(&b, g->min);
		sb_puts(&b, ",\"max\":");
		sb_num(&b, g->max);
		sb_puts(&b, ",\"step\":");
		sb_num(&b, g->step);
		sb_puts(&b, ",\"value\":");
		sb_num(&b, g->value);
		sb_puts(&b, "}");
	}
	sb_puts(&b, "]}");
	send_json(c, &b, 0);
}

static void send_status(struct client *c)
{
	char buf[MSG_MAX];
	struct sbuf b;
	int i;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"status\",\"freq\":");
	sb_num(&b, dev.info.freq);
	sb_puts(&b, ",\"rate\":");
	sb_num(&b, dev.info.rate);
	sb_puts(&b, ",\"gains\":{");
	for (i = 0; i < dev.info.ngains; i++) {
		if (i)
			sb_puts(&b, ",");
		sb_str(&b, dev.info.gains[i].name);
		sb_puts(&b, ":");
		sb_num(&b, dev.info.gains[i].value);
	}
	sb_puts(&b, "},\"clients\":");
	sb_int(&b, (unsigned long)n_streaming);
	sb_puts(&b, ",\"dropped\":");
	sb_int(&b, c->dropped);
	sb_puts(&b, ",\"overflows\":");
	sb_int(&b, dev.overflows);
	sb_puts(&b, "}");
	send_json(c, &b, 1);
}

static void send_error(struct client *c, const char *code, const char *message)
{
	char buf[MSG_MAX];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"error\",\"code\":");
	sb_str(&b, code);
	sb_puts(&b, ",\"message\":");
	sb_str(&b, message);
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

static void send_closed(struct client *c, const char *reason)
{
	char buf[MSG_MAX];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"closed\",\"reason\":");
	sb_str(&b, reason);
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

/* To every client that gets the stream. */
static void info_all(void)
{
	int i;

	for (i = 0; i < n_slots; i++)
		if (clients[i].state == ST_OPEN && clients[i].streaming)
			send_info(&clients[i]);
}

static void status_all(void)
{
	int i;

	for (i = 0; i < n_slots; i++)
		if (clients[i].state == ST_OPEN && clients[i].streaming)
			send_status(&clients[i]);
	last_status = mono_ms();
}

/* ---------- sockets out ---------- */

/* The kernel's buffer for a client that gets the stream: about 150 ms of
   it. What does not fit there is not sent (see send_frame). */
static void size_sndbuf_rate(const struct client *c, double rate)
{
	long long want = (long long)rate * 2 * 150 / 1000;
	int v;

	if (want < 262144)
		want = 262144;
	if (want > 2097152)
		want = 2097152;
	v = (int)want;
	setsockopt(c->fd, SOL_SOCKET, SO_SNDBUF, &v, sizeof(v));
}

static void size_sndbuf(const struct client *c)
{
	size_sndbuf_rate(c, dev.info.rate);
}

/* The socket, plain or through TLS, as send() and recv() have it: bytes, 0
   for the end of the stream (recv), or -1 with errno (EAGAIN: wait for
   poll()). A TLS write that had to wait is retried by client_pump with the
   same bytes. */
static ssize_t cio_send(struct client *c, const void *p, size_t n)
{
	if (c->tls) {
		ssize_t r = tls_write(c->tls, p, n, &c->wr_want);

		if (r < 0 && errno != EAGAIN)
			c->tls_bad = 1;
		return r;
	}
	return send(c->fd, p, n, MSG_NOSIGNAL);
}

static ssize_t cio_recv(struct client *c, void *p, size_t n)
{
	if (c->tls) {
		ssize_t r = tls_read(c->tls, p, n, &c->rd_want);

		if (r < 0 && errno != EAGAIN)
			c->tls_bad = 1;
		return r;
	}
	return recv(c->fd, p, n, 0);
}

/* What poll() is to wait for on a client's socket. */
static short client_events(const struct client *c)
{
	if (c->state == ST_TLS)
		return c->hs_out ? POLLOUT : POLLIN;
	/* a TLS write that waits to read needs no POLLOUT (it would never wait) */
	return (short)(POLLIN | (((c->txlen > 0 && c->wr_want != TLS_WANT_READ) ||
				  c->rd_want == TLS_WANT_WRITE) ? POLLOUT : 0));
}

/* Sends what is waiting for a client, as far as its socket takes it. */
static void client_pump(struct client *c)
{
	while (c->state != ST_FREE) {
		ssize_t n;

		if (c->txlen == 0) {
			const struct msg *m;
			size_t h;

			if (c->qcount == 0)
				break;
			m = &c->b->q[c->qhead];
			h = ws_write_header(c->b->tx, m->op, m->len);
			memcpy(c->b->tx + h, m->data, m->len);
			c->txlen = h + m->len;
			c->txoff = 0;
			c->qhead = (c->qhead + 1) % MSG_QUEUE;
			if (--c->qcount == 0)
				c->tail_status = 0;
			c->t_progress = mono_ms();
		}
		n = cio_send(c, c->b->tx + c->txoff, c->txlen - c->txoff);
		if (n > 0) {
			c->txoff += (size_t)n;
			c->t_progress = mono_ms();
			if (c->txoff >= c->txlen)
				c->txlen = c->txoff = 0;
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		if (n == 0 || errno == EAGAIN || errno == EWOULDBLOCK)
			return;				/* full: poll() says when to go on */
		client_drop(c, "the connection broke");
		return;
	}
	if (c->state != ST_FREE && c->state != ST_CLOSING && c->close_after &&
	    c->txlen == 0 && c->qcount == 0) {
		/* all said: our side is done, the other end hangs up (or is hung up on) */
		if (c->tls && !c->tls_bad)
			tls_shutdown(c->tls);
		shutdown(c->fd, SHUT_WR);
		c->state = ST_CLOSING;
		c->t_state = mono_ms();
	}
}

/* ---------- who listens ---------- */

/* A client stops getting frames. With the last one gone the stream stops,
   and the device stays open a while (--linger) for whoever comes back. */
static void stream_leave(struct client *c)
{
	if (!c->streaming)
		return;
	c->streaming = 0;
	n_streaming--;
	if (n_streaming == 0 && dev.h) {
		if (dev.active) {
			dev.ops->stop(dev.h);
			dev.active = 0;
			dev.stopped_at = mono_ms();
		}
		dev.idle_since = mono_ms();
		logmsg("%s: nobody is listening", dev.radio);
	}
}

static void client_drop(struct client *c, const char *why)
{
	if (c->state == ST_FREE)
		return;
	if (c->ws || opt_verbose)
		logmsg("%s: gone (%s)", c->addr, why);
	if (c->tls) {
		if (!c->tls_bad && (c->state == ST_OPEN || c->state == ST_CLOSING))
			tls_shutdown(c->tls);		/* a goodbye, if the socket takes it */
		tls_free(c->tls);
		c->tls = NULL;
	}
	close(c->fd);
	free(c->b);
	c->b = NULL;
	c->fd = -1;
	c->state = ST_FREE;
	c->rxlen = 0;
	c->txlen = c->txoff = 0;
	c->qcount = 0;
	stream_leave(c);
	usb_client_gone(c);
}

/* Everybody off the stream, each told why. */
static void kick_all(const char *reason)
{
	int i;

	for (i = 0; i < n_slots; i++) {
		struct client *c = &clients[i];

		if (c->state != ST_OPEN || !c->streaming)
			continue;
		c->streaming = 0;
		n_streaming--;
		send_closed(c, reason);
	}
}

/* ---------- the device ---------- */

static int frame_samples(double rate)
{
	int n = (int)(rate / 50 + 0.5);		/* 20 ms */

	if (n > FRAME_SAMPLES_MAX)
		n = FRAME_SAMPLES_MAX;
	if (n < 1)
		n = 1;
	return n;
}

static void state_write(const char *radio)
{
	FILE *f;

	if (!opt_state_file)
		return;
	f = fopen(opt_state_file, "w");
	if (!f) {
		logmsg("cannot write %s: %s", opt_state_file, strerror(errno));
		return;
	}
	fprintf(f, "%s\n", radio);
	fclose(f);
}

static void state_clear(void)
{
	if (opt_state_file)
		unlink(opt_state_file);
}

/* Waits until gap_ms have passed since <since> (0: nothing to wait for).
   Nothing streams meanwhile: this is only ever between a stop and a start. */
static void wait_out(long long since, long gap_ms)
{
	long long left;

	if (!since)
		return;
	while (!got_term && (left = since + gap_ms - mono_ms()) > 0)
		sleep_ns((left > 50 ? 50 : left) * 1000000LL);
}

/* Opens a radio, not sooner than 2 s after one was closed: a HackRF opened
   and closed in quick succession can drop off USB until it is replugged. */
static int device_open(const char *radio, double freq, double rate, char *err)
{
	wait_out(dev.closed_at, REOPEN_GAP_MS);
	dev.h = dev.ops->open(radio, freq, rate, err);
	if (!dev.h) {
		dev.closed_at = mono_ms();	/* it may have been opened for a moment */
		logmsg("%s: %s", radio, err);
		return -1;
	}
	snprintf(dev.radio, sizeof(dev.radio), "%.7s", radio);
	dev.info = *dev.ops->info(dev.h);
	dev.active = 0;
	dev.frame = frame_samples(dev.info.rate);
	dev.filled = 0;
	dev.seq = 0;
	dev.discont_all = 1;
	dev.overflows = 0;
	dev.idle_since = mono_ms();
	dev.stopped_at = 0;
	state_write(radio);
	logmsg("%s: open (%s), %.0f samples a second at %.0f Hz", radio, dev.info.label,
		dev.info.rate, dev.info.freq);
	return 0;
}

static void device_close(const char *why)
{
	if (!dev.h)
		return;
	if (dev.active)
		dev.ops->stop(dev.h);
	dev.ops->close(dev.h);
	dev.h = NULL;
	dev.active = 0;
	dev.idle_since = 0;
	dev.closed_at = mono_ms();
	state_clear();
	logmsg("%s: closed (%s)", dev.radio, why);
}

/* The radio failed, or is wanted elsewhere: the listeners are told, and it
   is closed at once. It is not opened again until a client asks. */
static void device_drop(const char *reason)
{
	if (!dev.h)
		return;
	kick_all(reason);
	device_close(reason);
}

/* A new centre or rate holds: what was read before it is no longer a frame. */
static void device_changed(void)
{
	dev.info = *dev.ops->info(dev.h);
	dev.frame = frame_samples(dev.info.rate);
	dev.filled = 0;
	dev.discont_all = 1;
	dev.last_data = mono_ms();
}

/* 0, or -1 with the error sent to c */
static int apply_freq(struct client *c, double hz)
{
	char err[SRC_ERR_LEN];

	if (hz < dev.info.range_lo || hz > dev.info.range_hi) {
		send_error(c, "failed", "that frequency is outside what the radio tunes");
		return -1;
	}
	if (dev.ops->set_freq(dev.h, hz, err) != 0) {
		send_error(c, "failed", err);
		return -1;
	}
	device_changed();
	return 0;
}

static int apply_rate(struct client *c, double hz)
{
	char err[SRC_ERR_LEN];
	int i, rc = dev.ops->set_rate(dev.h, hz, err);

	device_changed();
	if (rc != 0) {
		send_error(c, "failed", err);
		return -1;
	}
	for (i = 0; i < n_slots; i++)
		if (clients[i].state == ST_OPEN && clients[i].streaming)
			size_sndbuf(&clients[i]);
	return 0;
}

/* ---------- commands ---------- */

static int rate_offered(const double *rates, int n, double hz)
{
	int i;

	for (i = 0; i < n; i++)
		if (same_hz(rates[i], hz))
			return 1;
	return 0;
}

static void cmd_open(struct client *c, const struct json_obj *o)
{
	const struct json_field *radio = json_get(o, "radio");
	const struct json_field *ffreq = json_get(o, "freq");
	const struct json_field *frate = json_get(o, "rate");
	double rates[SRC_MAX_RATES], freq = 0, rate = 0;
	char err[SRC_ERR_LEN], text[SRC_ERR_LEN + 64];
	int others;

	if (!radio || radio->type != JSON_STRING ||
	    (strcmp(radio->str, "hackrf") != 0 && strcmp(radio->str, "rtlsdr") != 0)) {
		send_error(c, "badrequest", "open: radio is \"hackrf\" or \"rtlsdr\"");
		return;
	}
	if (ffreq) {
		/* (no radio here goes anywhere near 100 GHz: a number beyond it
		   is not handed to a driver to make something of) */
		if (ffreq->type != JSON_NUMBER || ffreq->num < 1 || ffreq->num > 1e11) {
			send_error(c, "badrequest", "open: freq is a frequency in Hz");
			return;
		}
		freq = ffreq->num;
	}
	if (frate) {
		if (frate->type != JSON_NUMBER ||
		    !rate_offered(rates, src_rates_for(radio->str, rates), frate->num)) {
			send_error(c, "badrequest", "open: rate is not one that radio offers");
			return;
		}
		rate = frate->num;
	}
	/* the HackRF's USB is somebody's (Mayhem Mobile), or was and is kept open
	   for a while: it is let go, and the gap before it is opened again is the
	   same 2 s as ever */
	if (usbs.owner >= 0 || usbs.pending >= 0) {
		snprintf(text, sizeof(text), "Mayhem Mobile has the %s",
			kind_name_long(usbs.owner >= 0 ? usbpt_kind() : usbs.pending_kind));
		send_error(c, "busy", text);
		return;
	}
	if (usbpt_is_open())
		usb_device_close("the Listen page asks for a radio");
	others = n_streaming - (c->streaming ? 1 : 0);

	if (dev.h && strcmp(dev.radio, radio->str) != 0) {
		if (others > 0) {
			snprintf(text, sizeof(text), "the %s is in use here: one radio at a time",
				radio_name(dev.radio));
			send_error(c, "busy", text);
			return;
		}
		/* nobody else is on the other radio (this client's own, or one
		   kept open for a while): it goes, the one asked for comes */
		if (c->streaming) {
			c->streaming = 0;
			n_streaming--;
		}
		device_close("the other radio is asked for");
	}

	if (!dev.h) {
		if (device_open(radio->str, freq > 0 ? freq : DEFAULT_FREQ,
				rate > 0 ? rate : DEFAULT_RATE, err) != 0) {
			snprintf(text, sizeof(text), "the %s: %s", radio_name(radio->str), err);
			send_error(c, "nodevice", text);
			return;
		}
		/* what it tunes is only known now: a centre asked for outside
		   of it becomes the nearest it has */
		if (dev.info.freq < dev.info.range_lo || dev.info.freq > dev.info.range_hi) {
			double hz = dev.info.freq < dev.info.range_lo ? dev.info.range_lo : dev.info.range_hi;

			if (dev.ops->set_freq(dev.h, hz, err) == 0)
				dev.info = *dev.ops->info(dev.h);
		}
	} else if (others == 0) {
		/* open, and nobody else on it: this client's to set */
		if (rate > 0 && !same_hz(rate, dev.info.rate))
			apply_rate(c, rate);
		if (freq > 0 && !same_hz(freq, dev.info.freq))
			apply_freq(c, freq);
	}

	if (!c->streaming) {
		c->streaming = 1;
		n_streaming++;
		c->dropped = 0;
	}
	c->discont = 1;
	dev.idle_since = 0;
	size_sndbuf(c);
	send_info(c);
	if (c->state != ST_OPEN)
		return;				/* it went while being answered */
	if (!dev.active) {
		/* a listener who stops and starts in a hurry does not have the
		   radio's receiver switched off and on as fast */
		wait_out(dev.stopped_at, RESTART_GAP_MS);
		if (dev.ops->start(dev.h, err) != 0) {
			logmsg("%s: %s", dev.radio, err);
			send_error(c, "failed", err);
			device_drop("the radio's stream did not start");
			return;
		}
		dev.active = 1;
		dev.filled = 0;
		dev.discont_all = 1;
		dev.last_data = mono_ms();
		dev.frames = 0;
		dev.said_at = mono_ms();
	}
	logmsg("%s: %s listens (%d in all)", dev.radio, c->addr, n_streaming);
	status_all();
}

static void cmd_freq(struct client *c, const struct json_obj *o)
{
	const struct json_field *hz = json_get(o, "hz");

	if (!c->streaming) {
		send_error(c, "badrequest", "freq: open a radio first");
		return;
	}
	if (!hz || hz->type != JSON_NUMBER) {
		send_error(c, "badrequest", "freq: hz is a frequency in Hz");
		return;
	}
	if (apply_freq(c, hz->num) == 0)
		status_all();
}

static void cmd_rate(struct client *c, const struct json_obj *o)
{
	const struct json_field *hz = json_get(o, "hz");

	if (!c->streaming) {
		send_error(c, "badrequest", "rate: open a radio first");
		return;
	}
	if (!hz || hz->type != JSON_NUMBER ||
	    !rate_offered(dev.info.rates, dev.info.nrates, hz->num)) {
		send_error(c, "badrequest", "rate: hz is one of the radio's rates");
		return;
	}
	if (same_hz(hz->num, dev.info.rate)) {
		status_all();
		return;
	}
	if (apply_rate(c, hz->num) == 0) {
		info_all();
		status_all();
	}
}

static void cmd_gain(struct client *c, const struct json_obj *o)
{
	const struct json_field *name = json_get(o, "name");
	const struct json_field *value = json_get(o, "value");
	char err[SRC_ERR_LEN];
	int i;

	if (!c->streaming) {
		send_error(c, "badrequest", "gain: open a radio first");
		return;
	}
	if (!name || name->type != JSON_STRING || !value || value->type != JSON_NUMBER) {
		send_error(c, "badrequest", "gain: name is a gain element, value its dB");
		return;
	}
	for (i = 0; i < dev.info.ngains; i++)
		if (strcmp(dev.info.gains[i].name, name->str) == 0)
			break;
	if (i == dev.info.ngains) {
		send_error(c, "badrequest", "gain: the radio has no such gain element");
		return;
	}
	if (dev.ops->set_gain(dev.h, name->str, value->num, err) != 0) {
		send_error(c, "failed", err);
		return;
	}
	dev.info = *dev.ops->info(dev.h);
	status_all();
}

static void cmd_close(struct client *c)
{
	if (c->streaming)
		logmsg("%s: %s stops listening", dev.radio, c->addr);
	stream_leave(c);
	send_closed(c, "closed, as asked");
	if (n_streaming > 0)
		status_all();
}

static void cmd_ping(struct client *c, const struct json_obj *o)
{
	const struct json_field *t = json_get(o, "t");
	char buf[96];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"pong\",\"t\":");
	sb_num(&b, (t && t->type == JSON_NUMBER) ? t->num : 0);
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

/* ---------- the USB pass-through (Part 5) ---------- */

static int slot_of(const struct client *c)
{
	return (int)(c - clients);
}

static void sb_hex(struct sbuf *b, const unsigned char *p, int n)
{
	static const char digits[] = "0123456789abcdef";
	char tmp[3];
	int i;

	tmp[2] = '\0';
	for (i = 0; i < n; i++) {
		tmp[0] = digits[p[i] >> 4];
		tmp[1] = digits[p[i] & 15];
		sb_puts(b, tmp);
	}
}

static int hex_digit(char ch)
{
	if (ch >= '0' && ch <= '9')
		return ch - '0';
	if (ch >= 'a' && ch <= 'f')
		return ch - 'a' + 10;
	if (ch >= 'A' && ch <= 'F')
		return ch - 'A' + 10;
	return -1;
}

/* A whole number 0..65535, as a request's value, index or request number. */
static int json_u16(const struct json_field *f, int *out)
{
	if (!f || f->type != JSON_NUMBER || f->num < 0 || f->num > 65535 || f->num != (double)(int)f->num)
		return -1;
	*out = (int)f->num;
	return 0;
}

static void send_usb_gone(struct client *c, const char *reason)
{
	char buf[MSG_MAX];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"usb_gone\",\"reason\":");
	sb_str(&b, reason);
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

/* The radio Mayhem Mobile is set to (--usb-radio-file: `hackrf` or `rtlsdr` and
   a newline; no file, or anything else, is either). Read again every time it
   is wanted, so a choice made on the Receivers page holds within a scan. */
static int usb_mayhem_setting(void)
{
	char line[32];
	size_t n;
	FILE *f;

	if (!opt_usb_radio_file)
		return -1;
	f = fopen(opt_usb_radio_file, "r");
	if (!f)
		return -1;
	if (!fgets(line, sizeof(line), f))
		line[0] = '\0';
	fclose(f);
	n = strlen(line);
	while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r' || line[n - 1] == ' ' ||
			 line[n - 1] == '\t'))
		line[--n] = '\0';
	if (strcmp(line, "hackrf") == 0)
		return USB_HACKRF;
	if (strcmp(line, "rtlsdr") == 0)
		return USB_RTLSDR;
	return -1;
}

/* Looks at the bus (and at which radio Mayhem Mobile is set to): the radios of
   the other kind are not in the list when it is set to one. A page that has
   (or waits for) a radio the setting now excludes loses it, as it does when it
   is unplugged: told, the radio made safe and closed. */
static void usb_scan_now(void)
{
	int i, k = 0;

	usbpt_scan(&usbs.scan);
	usbs.mayhem = usb_mayhem_setting();
	if (usbs.mayhem >= 0) {
		for (i = 0; i < usbs.scan.n; i++)
			if (usbs.scan.dev[i].kind == usbs.mayhem)
				usbs.scan.dev[k++] = usbs.scan.dev[i];
		usbs.scan.n = k;
	}
	usbs.list_at = mono_ms();
	if (usbs.mayhem >= 0 &&
	    ((usbs.owner >= 0 && usbpt_is_open() && usbpt_kind() != usbs.mayhem) ||
	     (usbs.owner < 0 && usbs.pending >= 0 && usbs.pending_kind != usbs.mayhem)))
		usb_drop("Mayhem Mobile is set to the other radio");
}

static int usb_scan_has(int kind)
{
	int i;

	for (i = 0; i < usbs.scan.n; i++)
		if (usbs.scan.dev[i].kind == kind)
			return 1;
	return 0;
}

/* The list as the subscribers have it: the radios the latest look at the bus
   found, each busy when the bridge has the radio for anybody (the Listen page
   on either radio, or Mayhem Mobile). */
static int usb_handed(void)
{
	return usbs.handed_at && mono_ms() - usbs.handed_at < usbs.handed_ms;
}

static void usb_list_build(struct sbuf *b)
{
	int busy = usbs.owner >= 0 || usbs.pending >= 0 || n_streaming > 0 || usb_handed();
	int i;

	sb_puts(b, "{\"type\":\"usb_list\",\"devices\":[");
	for (i = 0; i < usbs.scan.n; i++) {
		if (i)
			sb_puts(b, ",");
		sb_puts(b, "{\"radio\":\"");
		sb_puts(b, usbpt_kind_name(usbs.scan.dev[i].kind));
		sb_puts(b, "\",\"label\":");
		sb_str(b, usbs.scan.dev[i].label);
		sb_puts(b, ",\"serial\":");
		sb_str(b, usbs.scan.dev[i].serial);
		sb_puts(b, ",\"busy\":");
		sb_puts(b, busy ? "true" : "false");
		sb_puts(b, ",\"vendorId\":");
		sb_int(b, (unsigned long)usbs.scan.dev[i].vendor);
		sb_puts(b, ",\"productId\":");
		sb_int(b, (unsigned long)usbs.scan.dev[i].product);
		sb_puts(b, "}");
	}
	sb_puts(b, "],\"portapack_mayhem\":");
	sb_puts(b, usbs.scan.portapack_mayhem ? "true" : "false");
	sb_puts(b, ",\"mayhem_radio\":");
	if (usbs.mayhem >= 0)
		sb_str(b, usbpt_kind_name(usbs.mayhem));
	else
		sb_puts(b, "null");
	sb_puts(b, "}");
}

/* Sends the list to the clients that asked for it, when it is not the one
   they have; <only> gets it whatever (it has just asked). rescan: look at the
   bus first. */
static void usb_list_send(int rescan, struct client *only)
{
	char buf[MSG_MAX];
	struct sbuf b;
	int i, changed;

	if (rescan)
		usb_scan_now();
	sb_init(&b, buf, sizeof(buf));
	usb_list_build(&b);
	if (b.bad) {
		logmsg("the usb_list message did not fit, and was not sent");
		return;
	}
	changed = strcmp(buf, usbs.last_list) != 0;
	if (changed)
		snprintf(usbs.last_list, sizeof(usbs.last_list), "%s", buf);
	if (only)
		send_json(only, &b, 0);
	if (!changed)
		return;
	for (i = 0; i < n_slots; i++) {
		struct client *c = &clients[i];

		if (c != only && c->state == ST_OPEN && c->usb_list)
			send_json(c, &b, 0);
	}
}

/* Lets go of the radio itself. Never while somebody has it: usb_drop or
   usb_release_owner come first. */
static void usb_device_close(const char *why)
{
	const char *name;

	if (!usbpt_is_open())
		return;
	name = usbpt_kind_name(usbpt_kind());
	usbs.streaming = 0;
	usbpt_close();			/* made safe, interface released, closed */
	dev.closed_at = mono_ms();	/* the 2 s before any device is opened start here */
	usbs.idle_since = 0;
	state_clear();
	logmsg("%s: closed (%s)", name, why);
	usb_list_send(0, NULL);
}

/* The device is gone (unplugged, wanted elsewhere, stopped answering): the
   client that had it is told, one waiting for it is turned away, and it is
   closed at once. */
static void usb_drop(const char *reason)
{
	int owner = usbs.owner, pending = usbs.pending;
	const char *name = usbpt_kind_name(usbpt_is_open() ? usbpt_kind() : usbs.pending_kind);

	usbs.owner = usbs.pending = -1;
	usbs.streaming = 0;
	if (owner >= 0 && clients[owner].state == ST_OPEN)
		send_usb_gone(&clients[owner], reason);
	if (pending >= 0 && clients[pending].state == ST_OPEN)
		send_error(&clients[pending], "nodevice", reason);
	logmsg("%s: %s", name, reason);
	usb_device_close(reason);
	usb_list_send(0, NULL);
}

/* The client that had the device lets go (usb_close, or it left): the device
   is left safe (a HackRF with the transceiver and antenna power off, an
   RTL-SDR with its bias tee off) and kept open for --linger seconds, for a
   page that comes back. */
static void usb_release_owner(const char *why)
{
	if (usbs.owner < 0)
		return;
	usbs.owner = -1;
	usbs.streaming = 0;
	usbpt_release();
	usbs.idle_since = mono_ms();
	logmsg("%s: let go (%s), kept open", usbpt_kind_name(usbpt_kind()), why);
	usb_list_send(0, NULL);
}

static void usb_client_gone(struct client *c)
{
	int me = slot_of(c);

	c->usb_list = 0;
	if (usbs.pending == me)
		usbs.pending = -1;
	if (usbs.owner == me)
		usb_release_owner("the client left");
}

/* Closes every descriptor from <lo> up (in the child, before exec: the sockets
   and libusb's must not be inherited). */
static void close_fds_from(int lo)
{
	long max = sysconf(_SC_OPEN_MAX);
	int fd;

	if (max < 0 || max > 65536)
		max = 65536;
	for (fd = lo; fd < max; fd++)
		close(fd);
}

/* A PortaPack in Mayhem mode is asked to become a HackRF: `ubus call
   pirate.portapack hackrf`, without a shell and with nothing of ours open,
   and not again for 30 s. 1: asked; 0: it was asked a moment ago (or that
   ubus is still running); -1: it could not be run. */
static int portapack_switch(void)
{
	static char a0[] = "ubus", a1[] = "call", a2[] = "pirate.portapack", a3[] = "hackrf";
	char *argv[] = { a0, a1, a2, a3, NULL };
	long long now = mono_ms();
	pid_t pid;

	if (usbs.switch_pid > 0 && waitpid(usbs.switch_pid, NULL, WNOHANG) != 0)
		usbs.switch_pid = 0;
	if (usbs.switch_pid > 0 || (usbs.switch_at && now - usbs.switch_at < SWITCH_GAP_MS))
		return 0;			/* asked a moment ago: it is on its way */
	usbs.switch_at = now;
	pid = fork();
	if (pid < 0) {
		logmsg("hackrf: cannot run ubus: %s", strerror(errno));
		return -1;
	}
	if (pid == 0) {
		int nul = open("/dev/null", O_RDWR);

		signal(SIGPIPE, SIG_DFL);
		if (nul >= 0) {
			dup2(nul, 0);
			dup2(nul, 1);
			dup2(nul, 2);
		}
		close_fds_from(3);
		execvp("ubus", argv);
		_exit(127);
	}
	usbs.switch_pid = pid;		/* reaped by usb_timers */
	logmsg("hackrf: a PortaPack in Mayhem mode is asked to switch to HackRF mode");
	return 1;
}

/* What the device is, said to the client that has it. */
static void usb_send_open(struct client *c, const struct usb_devinfo *dip)
{
	const struct usb_devinfo di = *dip;
	char buf[MSG_MAX];
	struct sbuf b;

	sb_init(&b, buf, sizeof(buf));
	sb_puts(&b, "{\"type\":\"usb_open\",\"vendorId\":");
	sb_int(&b, (unsigned long)di.vendor);
	sb_puts(&b, ",\"productId\":");
	sb_int(&b, (unsigned long)di.product);
	sb_puts(&b, ",\"productName\":");
	sb_str(&b, di.product_name);
	sb_puts(&b, ",\"manufacturerName\":");
	sb_str(&b, di.manufacturer);
	sb_puts(&b, ",\"serialNumber\":");
	sb_str(&b, di.serial);
	sb_puts(&b, ",\"deviceVersion\":");
	sb_str(&b, di.version);
	sb_puts(&b, ",\"usbVersion\":");
	sb_str(&b, di.usbver);
	sb_puts(&b, "}");
	send_json(c, &b, 0);
}

/* The device is opened for c: answered with what it is. */
static void usb_finish_open(struct client *c, int kind)
{
	struct usb_devinfo di;
	char err[USB_ERR_LEN], text[USB_ERR_LEN + 32];

	if (usbpt_open(kind, &di, err) != 0) {
		dev.closed_at = mono_ms();	/* it may have been open for a moment */
		logmsg("%s: %s", usbpt_kind_name(kind), err);
		snprintf(text, sizeof(text), "the %s: %s", kind_name_long(kind), err);
		send_error(c, "nodevice", text);
		return;
	}
	usbs.owner = slot_of(c);
	usbs.streaming = 0;
	usbs.idle_since = 0;
	state_write(usbpt_kind_name(kind));
	size_sndbuf_rate(c, kind == USB_RTLSDR ? usbpt_rate() : 2e6);
	usb_send_open(c, &di);
	logmsg("%s: %s has it (%s)", usbpt_kind_name(kind), c->addr, di.serial);
	usb_list_send(0, NULL);
}

static void cmd_usb_list(struct client *c)
{
	c->usb_list = 1;
	usb_list_send(1, c);
}

static void cmd_usb_open(struct client *c, const struct json_obj *o)
{
	const struct json_field *radio = json_get(o, "radio");
	char text[160];
	long long due;
	int me = slot_of(c), kind;

	if (!radio || radio->type != JSON_STRING ||
	    (strcmp(radio->str, "hackrf") != 0 && strcmp(radio->str, "rtlsdr") != 0)) {
		send_error(c, "badrequest", "usb_open: radio is \"hackrf\" or \"rtlsdr\"");
		return;
	}
	kind = strcmp(radio->str, "rtlsdr") == 0 ? USB_RTLSDR : USB_HACKRF;
	if (usbs.owner == me) {
		struct usb_devinfo di;

		/* it is this client's already: the same answer again, and nothing changes
		   (a stream that runs goes on running) */
		if (usbpt_info(&di) != 0) {
			send_error(c, "nodevice", "the radio is not open");
		} else if (usbpt_kind() != kind) {
			snprintf(text, sizeof(text), "this client has the %s already: one radio at a time",
				kind_name_long(usbpt_kind()));
			send_error(c, "busy", text);
		} else {
			usb_send_open(c, &di);
		}
		return;
	}
	usbs.mayhem = usb_mayhem_setting();
	if (usbs.mayhem >= 0 && usbs.mayhem != kind) {
		snprintf(text, sizeof(text), "Mayhem Mobile is set to use the %s: change it on the Receivers page",
			kind_name_long(usbs.mayhem));
		send_error(c, "nodevice", text);
		return;
	}
	if (usb_handed()) {
		send_error(c, "busy", "the radio was handed to another job");
		return;
	}
	if (usbs.owner >= 0) {
		snprintf(text, sizeof(text), "another Mayhem Mobile has the %s", kind_name_long(usbpt_kind()));
		send_error(c, "busy", text);
		return;
	}
	if (usbs.pending >= 0) {
		snprintf(text, sizeof(text), "the %s is being opened for somebody else",
			kind_name_long(usbs.pending_kind));
		send_error(c, "busy", text);
		return;
	}
	if (n_streaming > 0) {
		snprintf(text, sizeof(text), "the Listen page has the %s", radio_name(dev.radio));
		send_error(c, "busy", text);
		return;
	}

	usb_scan_now();
	/* a radio kept open for a page that comes back, and gone from the bus since or not
	   the one asked for: let go of (the 2 s before the next open are kept) */
	if (usbpt_is_open() && (usbpt_kind() != kind || !usb_scan_has(usbpt_kind())))
		usb_device_close(usbpt_kind() != kind ? "the other radio is asked for" : "it was unplugged");
	if (usbpt_is_open()) {
		usb_finish_open(c, kind);	/* kept open for a page that comes back: at once */
		return;
	}
	if (!usb_scan_has(kind)) {
		if (kind == USB_HACKRF && usbs.scan.portapack_mayhem) {
			(void)portapack_switch();
			send_error(c, "switching", "a PortaPack in Mayhem mode is plugged in: it is being "
				"switched to HackRF mode; the list shows the HackRF when it is back");
		} else {
			snprintf(text, sizeof(text), "no %s is plugged into the router", kind_name_long(kind));
			send_error(c, "nodevice", text);
		}
		return;
	}
	if (dev.h)
		device_close("Mayhem Mobile takes the radio");	/* only kept open: nobody listens */

	/* at least 2 s since any device was closed; the answer is given when it opens */
	due = dev.closed_at ? dev.closed_at + REOPEN_GAP_MS : 0;
	if (due <= mono_ms()) {
		usb_finish_open(c, kind);
	} else {
		usbs.pending = me;
		usbs.pending_kind = kind;
		usbs.pending_due = due;
	}
}

/* usb_switch: the page's CONNECT was tapped with no HackRF in the list. A
   PortaPack in Mayhem mode, with no HackRF plugged in, is asked to switch. */
static void cmd_usb_switch(struct client *c)
{
	const char *state = "none";

	usb_scan_now();
	/* (set to the RTL-SDR, a PortaPack is not switched: nobody asked for a HackRF) */
	if (usbs.scan.n == 0 && usbs.scan.portapack_mayhem && usbs.mayhem != USB_RTLSDR) {
		int r = portapack_switch();

		if (r < 0) {
			send_error(c, "nodevice", "the PortaPack could not be asked to switch");
			return;
		}
		state = r ? "switching" : "wait";
	}
	{
		char buf[96];
		struct sbuf b;

		sb_init(&b, buf, sizeof(buf));
		sb_puts(&b, "{\"type\":\"usb_switch\",\"state\":\"");
		sb_puts(&b, state);
		sb_puts(&b, "\"}");
		send_json(c, &b, 0);
	}
}

static void cmd_usb_close(struct client *c)
{
	int me = slot_of(c);

	if (usbs.pending == me)
		usbs.pending = -1;
	else if (usbs.owner == me)
		usb_release_owner("closed, as asked");
	/* else: it has nothing to let go of */
}

static void cmd_ctrl(struct client *c, const struct json_obj *o)
{
	const struct json_field *fid = json_get(o, "id"), *fdir = json_get(o, "dir");
	const struct json_field *flen = json_get(o, "length"), *fdata = json_get(o, "data");
	unsigned char buf[USB_CTRL_IN_MAX];
	char err[USB_ERR_LEN] = "", out[MSG_MAX];
	struct sbuf b;
	int in, request, value, windex, len = 0, got = 0, rc, me = slot_of(c);

	if (usbs.owner != me || !usbpt_is_open()) {
		send_error(c, "badrequest", "ctrl: open a radio first (usb_open)");
		return;
	}
	if (!fid || fid->type != JSON_NUMBER) {
		send_error(c, "badrequest", "ctrl: id is the client's own number for the request");
		return;
	}
	if (!fdir || fdir->type != JSON_STRING || (strcmp(fdir->str, "in") != 0 && strcmp(fdir->str, "out") != 0)) {
		send_error(c, "badrequest", "ctrl: dir is \"in\" or \"out\"");
		return;
	}
	in = strcmp(fdir->str, "in") == 0;
	if (json_u16(json_get(o, "request"), &request) != 0 || json_u16(json_get(o, "value"), &value) != 0 ||
	    json_u16(json_get(o, "index"), &windex) != 0) {
		send_error(c, "badrequest", "ctrl: request, value and index are numbers from 0 to 65535");
		return;
	}
	if (in) {
		if (flen && (flen->type != JSON_NUMBER || flen->num < 0 || flen->num > USB_CTRL_IN_MAX ||
			     flen->num != (double)(int)flen->num)) {
			send_error(c, "badrequest", "ctrl: length is 0 to 256");
			return;
		}
		len = flen ? (int)flen->num : 0;
	} else if (fdata) {
		size_t hl = fdata->type == JSON_STRING ? strlen(fdata->str) : 0;
		size_t i;

		if (fdata->type != JSON_STRING || hl % 2 != 0 || hl > 2 * USB_CTRL_OUT_MAX) {
			send_error(c, "badrequest", "ctrl: data is hex, 64 bytes at most");
			return;
		}
		for (i = 0; i < hl; i += 2) {
			int hi = hex_digit(fdata->str[i]), lo = hex_digit(fdata->str[i + 1]);

			if (hi < 0 || lo < 0) {
				send_error(c, "badrequest", "ctrl: data is hex, 64 bytes at most");
				return;
			}
			buf[i / 2] = (unsigned char)(hi * 16 + lo);
		}
		len = (int)(hl / 2);
	}

	sb_init(&b, out, sizeof(out));
	sb_puts(&b, "{\"type\":\"ctrl\",\"id\":");
	sb_num(&b, fid->num);
	if (!usbpt_allowed(usbpt_kind(), in, request, value, windex, len)) {
		/* never sent to the device */
		if (usbpt_kind() == USB_RTLSDR)
			sb_puts(&b, ",\"status\":\"refused\",\"message\":\"not let through: only receiving is allowed "
				"here, and the dongle's EEPROM and ROM are off limits\"}");
		else
			sb_puts(&b, ",\"status\":\"refused\",\"message\":\"not let through: transmitting, and writing "
				"the radio's firmware, are off here\"}");
		send_json(c, &b, 0);
		return;
	}
	rc = usbpt_ctrl(in, request, value, windex, buf, len, &got, err);
	if (rc == USB_CTRL_OK) {
		sb_puts(&b, ",\"status\":\"ok\"");
		if (in) {
			sb_puts(&b, ",\"data\":\"");
			sb_hex(&b, buf, got);
			sb_puts(&b, "\"");
		} else {
			sb_puts(&b, ",\"written\":");
			sb_int(&b, (unsigned long)got);
		}
	} else if (rc == USB_CTRL_STALL) {
		sb_puts(&b, ",\"status\":\"stall\"");
	} else {
		sb_puts(&b, ",\"status\":\"error\",\"message\":");
		sb_str(&b, err);
	}
	sb_puts(&b, "}");
	send_json(c, &b, 0);
	if (usbs.owner != me)
		return;				/* it went while being answered */

	if (rc == USB_CTRL_GONE) {
		char why[USB_ERR_LEN];

		snprintf(why, sizeof(why), "%s", err);
		usb_drop(why);
	} else if (rc == USB_CTRL_OK && !in && usbpt_kind() == USB_HACKRF && request == 1) {
		/* the transceiver switched: the stream starts after the request went
		   through, and stops (its transfers cancelled) after it did */
		if (value == 1 && !usbs.streaming) {
			if (usbpt_stream_start(err) != 0) {
				char why[USB_ERR_LEN + 40];

				snprintf(why, sizeof(why), "the radio's stream did not start: %s", err);
				usb_drop(why);
			} else {
				usbs.streaming = 1;
				usbs.seq = 0;
				usbs.last_data = mono_ms();
				c->discont = 0;
			}
		} else if (value == 0 && usbs.streaming) {
			usbpt_stream_stop();
			usbs.streaming = 0;
		}
	} else if (rc == USB_CTRL_OK && !in && usbpt_kind() == USB_RTLSDR && windex == 0x0011 && len == 2) {
		/* the resampler's ratio, perhaps: the socket's room follows the stream's rate */
		size_sndbuf_rate(c, usbpt_rate());
	} else if (rc == USB_CTRL_OK && !in && usbpt_kind() == USB_HACKRF && request == 6 && len == 8) {
		/* SAMPLE_RATE_SET: frequency and divider, little-endian; the socket's
		   room follows the stream's rate */
		uint32_t fr = (uint32_t)buf[0] | ((uint32_t)buf[1] << 8) | ((uint32_t)buf[2] << 16) |
			((uint32_t)buf[3] << 24);
		uint32_t div = (uint32_t)buf[4] | ((uint32_t)buf[5] << 8) | ((uint32_t)buf[6] << 16) |
			((uint32_t)buf[7] << 24);

		if (div != 0)
			size_sndbuf_rate(c, (double)fr / (double)div);
	}
}

/* bulk: an RTL-SDR's stream has no start among the requests let through, so
   the client says when. (A HackRF's follows its transceiver mode: ignored.) */
static void cmd_bulk(struct client *c, const struct json_obj *o)
{
	const struct json_field *on = json_get(o, "on");
	char err[USB_ERR_LEN] = "";

	if (usbs.owner != slot_of(c) || !usbpt_is_open()) {
		send_error(c, "badrequest", "bulk: open a radio first (usb_open)");
		return;
	}
	if (!on || on->type != JSON_BOOL) {
		send_error(c, "badrequest", "bulk: on is true or false");
		return;
	}
	if (usbpt_kind() != USB_RTLSDR)
		return;
	if (on->num != 0) {
		if (usbs.streaming)
			return;
		if (usbpt_stream_start(err) != 0) {
			char why[USB_ERR_LEN + 40];

			snprintf(why, sizeof(why), "the radio's stream did not start: %s", err);
			usb_drop(why);
			return;
		}
		usbs.streaming = 1;
		usbs.seq = 0;
		usbs.last_data = mono_ms();
		c->discont = 0;
	} else if (usbs.streaming) {
		usbpt_stream_stop();
		usbs.streaming = 0;
	}
}

/* A transfer completed: to the client that has the device, as a frame of
   kind 0x02, unless its socket is still busy with the one before. */
static void usb_send_chunk(const unsigned char *d, int len, int lost)
{
	struct client *c;
	size_t payload, h;
	unsigned char *p;
	uint32_t seq = usbs.seq++;

	if (usbs.owner < 0 || len <= 0)
		return;
	c = &clients[usbs.owner];
	if (c->state != ST_OPEN)
		return;
	if (c->txlen != 0 || c->qcount != 0) {
		c->dropped++;
		c->discont = 1;
		return;
	}
	if ((size_t)len > TX_SIZE - WS_MAX_HEADER - IQ_HEADER)
		len = (int)(TX_SIZE - WS_MAX_HEADER - IQ_HEADER);
	payload = IQ_HEADER + (size_t)len;
	p = c->b->tx;
	h = ws_write_header(p, WS_OP_BINARY, payload);
	p[h] = 0x02;				/* USB bulk IN, as the device gave it */
	p[h + 1] = (c->discont || lost) ? 0x01 : 0x00;
	p[h + 2] = 0;
	p[h + 3] = 0;
	p[h + 4] = (unsigned char)(seq & 0xff);
	p[h + 5] = (unsigned char)((seq >> 8) & 0xff);
	p[h + 6] = (unsigned char)((seq >> 16) & 0xff);
	p[h + 7] = (unsigned char)((seq >> 24) & 0xff);
	memcpy(p + h + IQ_HEADER, d, (size_t)len);
	c->txlen = h + payload;
	c->txoff = 0;
	c->t_progress = mono_ms();
	c->discont = 0;
	client_pump(c);
}

/* One turn of the loop for the HackRF's stream: libusb runs what is ready,
   what completed goes to the client, and the transfers are read again. */
static void usb_pump(const struct pollfd *p, int n)
{
	char why[USB_ERR_LEN];
	int k;

	if (!usbs.streaming)
		return;
	if (usbpt_service(p, n) < 0) {
		snprintf(why, sizeof(why), "%s", usbpt_error());
		usb_drop(why);
		return;
	}
	for (k = 0; k < USB_PUMP_MAX && usbs.streaming; k++) {
		const unsigned char *d = NULL;
		int len = 0, lost = 0, r = usbpt_next(&d, &len, &lost);

		if (r < 0) {
			snprintf(why, sizeof(why), "%s", usbpt_error());
			usb_drop(why);
			return;
		}
		if (r == 0)
			break;
		usbs.last_data = mono_ms();
		usb_send_chunk(d, len, lost);	/* (this may be the end of the owner: then usbpt_done is a no-op) */
		usbpt_done();
		if (usbs.streaming && usbpt_service(NULL, 0) < 0) {	/* the simulated radio: the next one's samples */
			snprintf(why, sizeof(why), "%s", usbpt_error());
			usb_drop(why);
			return;
		}
	}
}

/* Once a turn: the open that waits for the gap, the linger, the list, the watchdog. */
static void usb_timers(long long now)
{
	int i, subscribed = 0;

	if (usbs.switch_pid > 0 && waitpid(usbs.switch_pid, NULL, WNOHANG) != 0)
		usbs.switch_pid = 0;
	if (usbs.pending >= 0 && now >= usbs.pending_due) {
		struct client *c = &clients[usbs.pending];

		usbs.pending = -1;
		if (c->state == ST_OPEN)
			usb_finish_open(c, usbs.pending_kind);
	}
	if (usbpt_is_open() && usbs.owner < 0 && usbs.pending < 0) {
		if (!usbs.idle_since)
			usbs.idle_since = now;
		if (now - usbs.idle_since >= opt_linger_ms)
			usb_device_close("nobody came back");
	}
	for (i = 0; i < n_slots; i++)
		if (clients[i].state == ST_OPEN && clients[i].usb_list)
			subscribed = 1;
	if (subscribed && now - usbs.list_at >= USB_LIST_MS)
		usb_list_send(1, NULL);
	if (usbs.streaming && now - usbs.last_data > WATCHDOG_MS) {
		logmsg("%s: no transfer completed for %d s", usbpt_kind_name(usbpt_kind()), WATCHDOG_MS / 1000);
		usb_drop("the radio stopped answering");
	}
}

/* The longest the loop may sleep for the USB side's sake. */
static int usb_wait_ms(long long now)
{
	int w = usbpt_wait_ms();

	if (usbs.pending >= 0) {
		long long left = usbs.pending_due - now;

		if (left < 0)
			left = 0;
		if (w < 0 || left < w)
			w = (int)left;
	}
	return w;
}

static void handle_command(struct client *c, const char *text, size_t len)
{
	struct json_obj o;
	const struct json_field *cmd;

	if (json_parse_flat(text, len, &o) != 0) {
		send_error(c, "badrequest", "a command is one flat JSON object");
		return;
	}
	cmd = json_get(&o, "cmd");
	if (!cmd || cmd->type != JSON_STRING) {
		send_error(c, "badrequest", "a command has a cmd");
		return;
	}
	if (strcmp(cmd->str, "open") == 0)
		cmd_open(c, &o);
	else if (strcmp(cmd->str, "freq") == 0)
		cmd_freq(c, &o);
	else if (strcmp(cmd->str, "rate") == 0)
		cmd_rate(c, &o);
	else if (strcmp(cmd->str, "gain") == 0)
		cmd_gain(c, &o);
	else if (strcmp(cmd->str, "close") == 0)
		cmd_close(c);
	else if (strcmp(cmd->str, "ping") == 0)
		cmd_ping(c, &o);
	else if (strcmp(cmd->str, "usb_list") == 0)
		cmd_usb_list(c);
	else if (strcmp(cmd->str, "usb_open") == 0)
		cmd_usb_open(c, &o);
	else if (strcmp(cmd->str, "ctrl") == 0)
		cmd_ctrl(c, &o);
	else if (strcmp(cmd->str, "usb_switch") == 0)
		cmd_usb_switch(c);
	else if (strcmp(cmd->str, "usb_close") == 0)
		cmd_usb_close(c);
	else if (strcmp(cmd->str, "bulk") == 0)
		cmd_bulk(c, &o);
	else
		send_error(c, "badrequest", "unknown cmd");
}

/* ---------- WebSocket frames in ---------- */

/* Says goodbye (a Close frame with that payload) and hangs up once it is out. */
static void ws_shut(struct client *c, const unsigned char *payload, size_t len)
{
	stream_leave(c);
	queue_msg(c, WS_OP_CLOSE, payload, len, 0);
	if (c->state == ST_FREE)
		return;
	c->close_after = 1;
	client_pump(c);
}

static void ws_fail(struct client *c, int code, const char *reason)
{
	unsigned char p[2 + 64];
	size_t n = strlen(reason);

	if (n > 64)
		n = 64;
	p[0] = (unsigned char)((code >> 8) & 0xff);
	p[1] = (unsigned char)(code & 0xff);
	memcpy(p + 2, reason, n);
	logmsg("%s: %s (closing with %d)", c->addr, reason, code);
	ws_shut(c, p, 2 + n);
}

static void handle_frames(struct client *c)
{
	while (c->state == ST_OPEN && !c->close_after && c->rxlen > 0) {
		struct ws_frame f;
		int used = ws_parse_frame(c->rx, c->rxlen, TEXT_MAX, &f);

		if (used == WS_NEED_MORE)
			return;
		if (used == WS_ERR_TOO_BIG) {
			ws_fail(c, 1009, "a message is 512 bytes at most");
			break;
		}
		if (used < 0) {
			ws_fail(c, 1002, "not a frame a client may send");
			break;
		}
		if (f.opcode >= 0x8 && (!f.fin || f.len > 125)) {
			ws_fail(c, 1002, "a control frame is whole, and 125 bytes at most");
			break;
		}
		switch (f.opcode) {
		case WS_OP_TEXT:
			if (!f.fin) {
				ws_fail(c, 1009, "messages in pieces are not taken");
				break;
			}
			handle_command(c, (const char *)f.payload, f.len);
			break;
		case WS_OP_CONT:
			ws_fail(c, 1009, "messages in pieces are not taken");
			break;
		case WS_OP_BINARY:
			ws_fail(c, 1003, "only text is taken");
			break;
		case WS_OP_PING:
			queue_msg(c, WS_OP_PONG, f.payload, f.len, 0);
			break;
		case WS_OP_PONG:
			break;
		case WS_OP_CLOSE:
			/* its goodbye: ours back, with its status code if it gave one */
			ws_shut(c, f.payload, f.len >= 2 ? 2 : 0);
			break;
		default:
			ws_fail(c, 1002, "not a frame a client may send");
			break;
		}
		if (c->state != ST_OPEN || c->close_after)
			break;
		memmove(c->rx, c->rx + used, c->rxlen - (size_t)used);
		c->rxlen -= (size_t)used;
	}
	if (c->state != ST_OPEN || c->close_after)
		c->rxlen = 0;			/* whatever else it sent is not read */
}

/* ---------- the handshake ---------- */

static void http_reply(struct client *c, const char *status, const char *extra, const char *body)
{
	int n = snprintf((char *)c->b->tx, TX_SIZE,
		"HTTP/1.1 %s\r\n%sContent-Type: text/plain; charset=utf-8\r\n"
		"Content-Length: %u\r\nConnection: close\r\n\r\n%s",
		status, extra, (unsigned)strlen(body), body);

	if (n < 0 || n >= TX_SIZE) {
		client_drop(c, "no answer could be made");
		return;
	}
	c->txlen = (size_t)n;
	c->txoff = 0;
	c->t_progress = mono_ms();
	c->close_after = 1;
	c->rxlen = 0;
	client_pump(c);
}

static int ws_clients(void)
{
	int i, n = 0;

	for (i = 0; i < n_slots; i++)
		if (clients[i].state == ST_OPEN)
			n++;
	return n;
}

/* The names Mayhem Mobile's copy is opened at: mayhem.lan, and mayhem. and
   the user's domain (the first line of <cert-dir>/domain, read each time, so
   that a domain set later is taken at the next handshake). */
static int host_is_mayhem(const char *host, size_t hlen)
{
	char path[600], line[160], name[200];
	FILE *f;
	size_t n;
	int w;

	if (ws_host_is(host, hlen, "mayhem.lan"))
		return 1;
	if (!opt_cert_dir)
		return 0;
	w = snprintf(path, sizeof(path), "%s/domain", opt_cert_dir);
	if (w < 0 || (size_t)w >= sizeof(path))
		return 0;
	f = fopen(path, "r");
	if (!f)
		return 0;
	if (!fgets(line, (int)sizeof(line), f))
		line[0] = '\0';
	fclose(f);
	n = strlen(line);
	while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r' || line[n - 1] == ' ' || line[n - 1] == '\t'))
		line[--n] = '\0';
	for (w = 0; line[w] == ' ' || line[w] == '\t'; w++)
		;
	if (line[w] == '\0')
		return 0;
	snprintf(name, sizeof(name), "mayhem.%s", line + w);
	return ws_host_is(host, hlen, name);
}

static void handle_http(struct client *c)
{
	static const char what[] =
		"This is pirate-websdr: the radio's stream for the Listen page of the router's\n"
		"web interface, a WebSocket. There is nothing to see here: open the web interface.\n";
	char *req = (char *)c->rx, *end;
	const char *v, *host;
	char key[WS_KEY_MAX + 1], accept[WS_ACCEPT_LEN + 1];
	size_t vlen, hlen, head;
	int n;

	if (c->close_after) {
		c->rxlen = 0;
		return;
	}
	req[c->rxlen] = '\0';			/* rx keeps a byte for this */
	end = strstr(req, "\r\n\r\n");
	if (!end) {
		if (c->rxlen >= RX_SIZE - 1)
			http_reply(c, "400 Bad Request", "", "The request is too long.\n");
		return;				/* more to come */
	}
	head = (size_t)(end - req) + 4;
	end[2] = '\0';				/* the head, its last line's CRLF included */

	if (strncmp(req, "GET ", 4) != 0) {
		http_reply(c, "400 Bad Request", "", what);
		return;
	}
	v = ws_http_header(req, "Upgrade", &vlen);
	if (!v || !ws_has_token(v, vlen, "websocket") ||
	    !(v = ws_http_header(req, "Connection", &vlen)) || !ws_has_token(v, vlen, "upgrade")) {
		http_reply(c, "426 Upgrade Required", "Upgrade: websocket\r\n", what);
		return;
	}
	v = ws_http_header(req, "Sec-WebSocket-Version", &vlen);
	if (!v || vlen != 2 || memcmp(v, "13", 2) != 0) {
		http_reply(c, "426 Upgrade Required", "Sec-WebSocket-Version: 13\r\n",
			"WebSocket version 13 is the one spoken here.\n");
		return;
	}
	v = ws_http_header(req, "Sec-WebSocket-Key", &vlen);
	if (!v || vlen < 16 || vlen > WS_KEY_MAX) {
		http_reply(c, "400 Bad Request", "", "No usable Sec-WebSocket-Key.\n");
		return;
	}
	memcpy(key, v, vlen);
	key[vlen] = '\0';

	/* a page of another site may not use the radio through its visitor's
	   browser: a browser always says which page asks (Origin) */
	v = ws_http_header(req, "Origin", &vlen);
	if (v && !opt_any_origin) {
		host = ws_http_header(req, "Host", &hlen);
		if (!host || !ws_same_host(v, vlen, host, hlen)) {
			logmsg("%s: refused, the page that asks is not this router's", c->addr);
			http_reply(c, "403 Forbidden", "", "Only the router's own web interface may use this.\n");
			return;
		}
		/* nor a page under a name that somebody else's DNS has pointed at
		   this router (DNS rebinding), where page and request do agree: the
		   router is reached by an address, or by its own name */
		if (!ws_host_is_address(host, hlen) && !ws_host_is_name(host, hlen, my_name) &&
		    !host_is_mayhem(host, hlen)) {
			logmsg("%s: refused, the page that asks is under a name that is not this router's", c->addr);
			http_reply(c, "403 Forbidden", "", "Only the router's own web interface may use this.\n");
			return;
		}
	}
	if (ws_clients() >= opt_max_clients) {
		http_reply(c, "503 Service Unavailable", "", "Too many listeners already.\n");
		return;
	}

	ws_accept_key(key, accept);
	n = snprintf((char *)c->b->tx, TX_SIZE,
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
		"Connection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept);
	c->txlen = (size_t)n;
	c->txoff = 0;
	c->t_progress = mono_ms();
	c->state = ST_OPEN;
	c->t_state = mono_ms();
	c->ws = 1;
	/* what came after the request is the first frames */
	memmove(c->rx, c->rx + head, c->rxlen - head);
	c->rxlen -= head;
	logmsg("%s: connected", c->addr);
	send_hello(c);
	if (c->state == ST_OPEN)
		handle_frames(c);
}

/* ---------- sockets in ---------- */

static int set_nonblock(int fd)
{
	int fl = fcntl(fd, F_GETFL, 0);

	if (fl < 0)
		return -1;
	return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static void addr_text(const struct sockaddr_storage *ss, char *out, size_t n)
{
	char host[INET6_ADDRSTRLEN] = "?";

	if (ss->ss_family == AF_INET6) {
		const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)ss;

		inet_ntop(AF_INET6, &a->sin6_addr, host, sizeof(host));
		if (strncmp(host, "::ffff:", 7) == 0)	/* IPv4 on the IPv6 socket */
			memmove(host, host + 7, strlen(host + 7) + 1);
	} else if (ss->ss_family == AF_INET) {
		const struct sockaddr_in *a = (const struct sockaddr_in *)ss;

		inet_ntop(AF_INET, &a->sin_addr, host, sizeof(host));
	}
	snprintf(out, n, "%s", host);
}

static int listen_on(const char *addr, int port)
{
	int fd, on = 1, off = 0;

	if (!addr || strchr(addr, ':')) {
		/* every address, IPv4 too, through the IPv6 socket; or the IPv6 one given */
		struct sockaddr_in6 a6;

		memset(&a6, 0, sizeof(a6));
		a6.sin6_family = AF_INET6;
		a6.sin6_port = htons((uint16_t)port);
		if (!addr)
			a6.sin6_addr = in6addr_any;
		else if (inet_pton(AF_INET6, addr, &a6.sin6_addr) != 1) {
			errno = EINVAL;
			return -1;
		}
		fd = socket(AF_INET6, SOCK_STREAM, 0);
		if (fd >= 0) {
			setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
			if (!addr)
				setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
			if (bind(fd, (struct sockaddr *)&a6, sizeof(a6)) == 0 && listen(fd, 8) == 0)
				return fd;
			close(fd);
		}
		if (addr)
			return -1;
		/* no IPv6 here: IPv4 alone */
	}
	{
		struct sockaddr_in a4;

		memset(&a4, 0, sizeof(a4));
		a4.sin_family = AF_INET;
		a4.sin_port = htons((uint16_t)port);
		if (!addr)
			a4.sin_addr.s_addr = htonl(INADDR_ANY);
		else if (inet_pton(AF_INET, addr, &a4.sin_addr) != 1) {
			errno = EINVAL;
			return -1;
		}
		fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0)
			return -1;
		setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
		if (bind(fd, (struct sockaddr *)&a4, sizeof(a4)) != 0 || listen(fd, 8) != 0) {
			close(fd);
			return -1;
		}
		return fd;
	}
}

static void accept_clients(int lfd, int tls)
{
	for (;;) {
		struct sockaddr_storage ss;
		socklen_t slen = sizeof(ss);
		struct client *c = NULL;
		struct bufs *b;
		struct tls_conn *t = NULL;
		int fd, i, on = 1;

		memset(&ss, 0, sizeof(ss));
		fd = accept(lfd, (struct sockaddr *)&ss, &slen);
		if (fd < 0) {
			if (errno == EINTR)
				continue;
			return;			/* none waiting */
		}
		for (i = 0; i < n_slots; i++) {
			if (clients[i].state == ST_FREE) {
				c = &clients[i];
				break;
			}
		}
		b = c ? malloc(sizeof(*b)) : NULL;
		if (!c || !b || set_nonblock(fd) != 0) {
			free(b);
			close(fd);		/* no room for it */
			continue;
		}
		if (tls) {
			/* the pair on disk is looked at now; with none, nobody is served */
			t = tls_new(fd);
			if (!t) {
				free(b);
				close(fd);
				continue;
			}
		}
		memset(c, 0, sizeof(*c));
		c->fd = fd;
		c->b = b;
		c->tls = t;
		c->state = t ? ST_TLS : ST_HTTP;
		c->t_state = c->t_progress = mono_ms();
		addr_text(&ss, c->addr, sizeof(c->addr));
		setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
		/* a listener whose machine went away without a word is noticed */
		setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof(on));
#if defined(TCP_KEEPIDLE) && defined(TCP_KEEPINTVL) && defined(TCP_KEEPCNT)
		{
			int idle = 30, intvl = 10, cnt = 3;

			setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
			setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
			setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
		}
#endif
	}
}

/* One read. 1 when it took something in (and there may be more), else 0. */
static int client_read_once(struct client *c)
{
	size_t room = RX_SIZE - 1 - c->rxlen;
	ssize_t n;

	if (room == 0) {
		client_drop(c, "it sent too much");
		return 0;
	}
	n = cio_recv(c, c->rx + c->rxlen, room);
	if (n == 0) {
		client_drop(c, "it hung up");
		return 0;
	}
	if (n < 0) {
		if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
			return 0;
		client_drop(c, "the connection broke");
		return 0;
	}
	c->rxlen += (size_t)n;
	if (c->state == ST_HTTP)
		handle_http(c);
	else if (c->state == ST_OPEN)
		handle_frames(c);
	else
		c->rxlen = 0;			/* told to go: not listened to any more */
	return 1;
}

static void client_read(struct client *c)
{
	/* what TLS has decrypted already is not something poll() can see */
	while (client_read_once(c) && c->state != ST_FREE && c->tls && tls_pending(c->tls))
		;
}

/* A client of the TLS port, still in its handshake: one more step, as far as
   the socket lets it. When it is through, the request (which may have come
   with the last of it) is read. */
static void tls_step(struct client *c)
{
	char err[160];
	int want = 0, r = tls_handshake(c->tls, &want, err, sizeof(err));

	if (r == 0) {
		c->hs_out = want == TLS_WANT_WRITE;
		return;
	}
	if (r < 0) {
		logmsg("%s: TLS handshake failed: %s", c->addr, err);
		client_drop(c, "no TLS handshake");
		return;
	}
	c->state = ST_HTTP;
	c->t_state = c->t_progress = mono_ms();
	if (opt_verbose)
		logmsg("%s: TLS, %s", c->addr, tls_cipher(c->tls));
	client_read(c);
}

/* ---------- the stream ---------- */

/* A whole frame is in framebuf: to every listener whose socket is free for
   it. One still busy with the frame before misses this one. */
static void send_frame(void)
{
	size_t payload = IQ_HEADER + 2 * (size_t)dev.frame;
	int i;

	for (i = 0; i < n_slots; i++) {
		struct client *c = &clients[i];
		unsigned char *p;
		size_t h;

		if (c->state != ST_OPEN || !c->streaming)
			continue;
		if (c->txlen != 0 || c->qcount != 0) {
			c->dropped++;
			c->discont = 1;
			continue;
		}
		p = c->b->tx;
		h = ws_write_header(p, WS_OP_BINARY, payload);
		p[h] = 0x01;				/* IQ, signed 8-bit */
		p[h + 1] = (c->discont || dev.discont_all) ? 0x01 : 0x00;
		p[h + 2] = 0;
		p[h + 3] = 0;
		p[h + 4] = (unsigned char)(dev.seq & 0xff);
		p[h + 5] = (unsigned char)((dev.seq >> 8) & 0xff);
		p[h + 6] = (unsigned char)((dev.seq >> 16) & 0xff);
		p[h + 7] = (unsigned char)((dev.seq >> 24) & 0xff);
		memcpy(p + h + IQ_HEADER, framebuf, 2 * (size_t)dev.frame);
		c->txlen = h + payload;
		c->txoff = 0;
		c->t_progress = mono_ms();
		c->discont = 0;
		client_pump(c);
	}
	dev.discont_all = 0;
	dev.seq++;
	dev.frames++;
}

/* Takes what the radio has, for at most READ_MS; sends every frame that fills. */
static void pump_radio(void)
{
	char err[SRC_ERR_LEN], text[SRC_ERR_LEN + 32];
	int overflow = 0, n;

	n = dev.ops->read(dev.h, framebuf + 2 * dev.filled, dev.frame - dev.filled, READ_MS, &overflow, err);
	if (overflow) {
		dev.overflows++;
		dev.discont_all = 1;
	}
	if (n < 0) {
		snprintf(text, sizeof(text), "the radio failed: %s", err);
		logmsg("%s: %s", dev.radio, text);
		device_drop(text);
		return;
	}
	if (n == 0) {
		if (mono_ms() - dev.last_data > WATCHDOG_MS) {
			logmsg("%s: no samples for %d s", dev.radio, WATCHDOG_MS / 1000);
			device_drop("the radio stopped answering");
		}
		return;
	}
	dev.last_data = mono_ms();
	dev.filled += n;
	if (dev.filled >= dev.frame) {
		dev.filled = 0;
		send_frame();
	}
}

/* ---------- the rest ---------- */

static void on_term(int sig)
{
	(void)sig;
	got_term = 1;
}

static void on_release(int sig)
{
	(void)sig;
	got_release = 1;
}

static void timers(void)
{
	long long now = mono_ms();
	int i;

	for (i = 0; i < n_slots; i++) {
		struct client *c = &clients[i];

		if (c->state == ST_TLS && now - c->t_state > TLS_MS)
			client_drop(c, "no TLS handshake in time");
		else if (c->state == ST_HTTP && now - c->t_state > HANDSHAKE_MS)
			client_drop(c, "no request came");
		else if (c->state == ST_CLOSING && now - c->t_state > CLOSING_MS)
			client_drop(c, "told to go");
		else if (c->state != ST_FREE && c->txlen > 0 && now - c->t_progress > STALL_MS)
			client_drop(c, "it takes nothing");
	}
	if (dev.h && n_streaming == 0) {
		if (!dev.idle_since)
			dev.idle_since = now;
		if (now - dev.idle_since >= opt_linger_ms)
			device_close("nobody came back");
	}
	usb_timers(now);
	if (n_streaming > 0 && now - last_status >= STATUS_MS)
		status_all();
	if (opt_verbose && dev.h && dev.active && now - dev.said_at >= 10000) {
		unsigned long dropped = 0;

		for (i = 0; i < n_slots; i++)
			if (clients[i].state == ST_OPEN && clients[i].streaming)
				dropped += clients[i].dropped;
		logmsg("%s: %lu frames in %ld s to %d, %lu not sent so far, %lu overflows", dev.radio,
			dev.frames, (long)((now - dev.said_at) / 1000), n_streaming, dropped, dev.overflows);
		dev.frames = 0;
		dev.said_at = now;
	}
}

static void usage(FILE *f)
{
	fputs("usage: pirate-websdr [--port 8073] [--tls-port N --cert-dir DIR] [--bind ADDR]\n"
	      "                     [--usb-radio-file PATH] [--state-file PATH] [--sim]\n"
	      "                     [--linger SEC] [--max-clients N] [--any-origin] [--verbose]\n"
	      "\n"
	      "The radio's samples for the web interface's Listen page, over a WebSocket,\n"
	      "and the USB of the HackRF or the RTL-SDR for Mayhem Mobile.\n"
	      "  --port N          the port to listen on (8073)\n"
	      "  --tls-port N      also listen for WebSockets over TLS on this port (needs --cert-dir)\n"
	      "  --cert-dir DIR    server.crt and server.key (PEM) are in DIR, and domain, if there is\n"
	      "                    one: the user's domain, whose mayhem. name is a page of ours\n"
	      "  --bind ADDR       one address to listen on (every address)\n"
	      "  --usb-radio-file PATH  the radio Mayhem Mobile gets: hackrf or rtlsdr and a newline\n"
	      "                    (no file: either), read again whenever it is wanted\n"
	      "  --state-file PATH while a radio is open: a file holding its kind\n"
	      "  --sim             a simulated radio stands in for the real ones\n"
	      "  --linger SEC      keep the radio open this long after the last listener (5)\n"
	      "  --max-clients N   listeners at a time, 1 to 8 (4)\n"
	      "  --any-origin      take pages of other hosts and names too (for trying things\n"
	      "                    out, or a router reached by a name that is not its own)\n"
	      "  --verbose         say more in the log\n"
	      "SIGUSR1 makes it let go of the radio at once.\n", f);
}

static int parse_args(int argc, char **argv)
{
	int i;

	for (i = 1; i < argc; i++) {
		const char *a = argv[i], *v = (i + 1 < argc) ? argv[i + 1] : NULL;
		char *e;

		if (strcmp(a, "--sim") == 0) {
			opt_sim = 1;
		} else if (strcmp(a, "--verbose") == 0) {
			opt_verbose = 1;
		} else if (strcmp(a, "--any-origin") == 0) {
			opt_any_origin = 1;
		} else if (strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0) {
			usage(stdout);
			exit(0);
		} else if (strcmp(a, "--version") == 0) {
			puts("pirate-websdr " VERSION);
			exit(0);
		} else if (!v) {
			return -1;			/* the rest take a value */
		} else if (strcmp(a, "--port") == 0) {
			long p = strtol(v, &e, 10);

			if (*e || p < 1 || p > 65535)
				return -1;
			opt_port = (int)p;
			i++;
		} else if (strcmp(a, "--tls-port") == 0) {
			long p = strtol(v, &e, 10);

			if (*e || p < 1 || p > 65535)
				return -1;
			opt_tls_port = (int)p;
			i++;
		} else if (strcmp(a, "--cert-dir") == 0) {
			opt_cert_dir = v;
			i++;
		} else if (strcmp(a, "--bind") == 0) {
			opt_bind = v;
			i++;
		} else if (strcmp(a, "--state-file") == 0) {
			opt_state_file = v;
			i++;
		} else if (strcmp(a, "--usb-radio-file") == 0) {
			opt_usb_radio_file = v;
			i++;
		} else if (strcmp(a, "--linger") == 0) {
			double s = strtod(v, &e);

			if (*e || !(s >= 0) || s > 3600)
				return -1;
			opt_linger_ms = (long)(s * 1000 + 0.5);
			i++;
		} else if (strcmp(a, "--max-clients") == 0) {
			long m = strtol(v, &e, 10);

			if (*e || m < 1 || m > MAX_CLIENTS_LIMIT)
				return -1;
			opt_max_clients = (int)m;
			i++;
		} else {
			return -1;
		}
	}
	return 0;
}

int main(int argc, char **argv)
{
	struct sigaction sa;
	int lfd, tfd = -1, i;

	if (parse_args(argc, argv) != 0 || (opt_tls_port && (!opt_cert_dir || opt_tls_port == opt_port))) {
		usage(stderr);
		return 2;
	}

#ifdef WITH_SOAPY
	dev.ops = opt_sim ? &source_sim : &source_soapy;
#else
	if (!opt_sim)
		logmsg("built without SoapySDR: the radio is a simulated one");
	opt_sim = 1;
	dev.ops = &source_sim;
#endif
	usbpt_init(opt_sim);			/* the simulated HackRF too, with --sim */
	usbs.owner = usbs.pending = -1;
	usbs.mayhem = -1;
	usbs.handed_ms = HANDED_MS;
	if (getenv("PIRATE_WEBSDR_HANDED_MS"))		/* for the tests */
		usbs.handed_ms = atoll(getenv("PIRATE_WEBSDR_HANDED_MS"));

	memset(&sa, 0, sizeof(sa));
	sigemptyset(&sa.sa_mask);
	sa.sa_handler = on_term;
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	sa.sa_handler = on_release;
	sigaction(SIGUSR1, &sa, NULL);
	sa.sa_handler = SIG_IGN;
	sigaction(SIGPIPE, &sa, NULL);

	if (gethostname(my_name, sizeof(my_name) - 1) != 0)
		my_name[0] = '\0';
	my_name[sizeof(my_name) - 1] = '\0';

	n_slots = opt_max_clients + 2;
	for (i = 0; i < MAX_SLOTS; i++) {
		clients[i].state = ST_FREE;
		clients[i].fd = -1;
	}
	state_clear();				/* one left behind by a run that was killed */

	lfd = listen_on(opt_bind, opt_port);
	if (lfd < 0 || set_nonblock(lfd) != 0) {
		logmsg("cannot listen on %s%sport %d: %s", opt_bind ? opt_bind : "", opt_bind ? ", " : "",
			opt_port, strerror(errno));
		return 1;
	}
	/* A TLS port that cannot be had costs the TLS port only: the Listen page, on the
	   plain one, goes on. */
	if (opt_tls_port) {
		if (tls_init(opt_cert_dir) != 0) {
			logmsg("no TLS: --tls-port needs a build with TLS (make TLS=1), and a usable --cert-dir; "
				"serving the plain port only");
		} else {
			tfd = listen_on(opt_bind, opt_tls_port);
			if (tfd >= 0 && set_nonblock(tfd) != 0) {
				close(tfd);
				tfd = -1;
			}
			if (tfd < 0)
				logmsg("no TLS: cannot listen on %s%sport %d: %s; serving the plain port only",
					opt_bind ? opt_bind : "", opt_bind ? ", " : "", opt_tls_port, strerror(errno));
		}
	}
	logmsg("pirate-websdr " VERSION ": listening on port %d%s", opt_port,
		opt_sim ? ", with a simulated radio" : "");
	if (tfd >= 0)
		logmsg("and, with TLS, on port %d", opt_tls_port);

	while (!got_term) {
		struct pollfd fds[2 + MAX_SLOTS + USB_MAX_POLLFDS];
		int slot[2 + MAX_SLOTS];
		int nfds = 2, ubase, nusb = 0, timeout, uwait, pr;

		if (got_release) {
			got_release = 0;
			usbs.handed_at = mono_ms();
			if (dev.h)
				device_drop("the radio was handed to another job");
			if (usbpt_is_open() || usbs.pending >= 0)
				usb_drop("the radio was handed to another job");
		}

		fds[0].fd = lfd;
		fds[0].events = POLLIN;
		fds[0].revents = 0;
		fds[1].fd = tfd;		/* -1: poll() skips it */
		fds[1].events = tfd >= 0 ? POLLIN : 0;
		fds[1].revents = 0;
		for (i = 0; i < n_slots; i++) {
			if (clients[i].state == ST_FREE)
				continue;
			fds[nfds].fd = clients[i].fd;
			fds[nfds].events = client_events(&clients[i]);
			fds[nfds].revents = 0;
			slot[nfds] = i;
			nfds++;
		}
		ubase = nfds;
		if (usbs.streaming) {
			nusb = usbpt_pollfds(&fds[nfds], USB_MAX_POLLFDS);
			nfds += nusb;
		}

		/* while the stream runs, waiting for samples (pump_radio) is the pause */
		timeout = (dev.h && dev.active) ? 0 : IDLE_MS;
		uwait = usb_wait_ms(mono_ms());
		if (uwait >= 0 && uwait < timeout)
			timeout = uwait;
		pr = poll(fds, (nfds_t)nfds, timeout);
		if (pr > 0) {
			for (i = 2; i < ubase; i++) {
				struct client *c = &clients[slot[i]];

				if (c->state == ST_TLS) {
					if (fds[i].revents)
						tls_step(c);
					continue;
				}
				/* a TLS read that waits for the socket to take bytes (a renegotiation, say) is
				   tried again on POLLOUT, or poll() would return at once for ever */
				if (c->state != ST_FREE && ((fds[i].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) ||
				    (c->tls && c->rd_want == TLS_WANT_WRITE && (fds[i].revents & POLLOUT))))
					client_read(c);
				/* a TLS write that waited for the peer is tried again whenever the
				   socket stirs, not only when it can take bytes */
				if (c->state != ST_FREE && c->txlen > 0 &&
				    ((fds[i].revents & POLLOUT) || (c->tls && fds[i].revents)))
					client_pump(c);
			}
			if (fds[0].revents & POLLIN)
				accept_clients(lfd, 0);
			if (fds[1].revents & POLLIN)
				accept_clients(tfd, 1);
		} else {
			for (i = ubase; i < nfds; i++)
				fds[i].revents = 0;
		}

		timers();
		if (dev.h && dev.active)
			pump_radio();
		usb_pump(&fds[ubase], nusb);
	}

	/* told to stop: the radio first, in order; then the listeners */
	if (dev.h) {
		kick_all("the receiver's stream is shutting down");
		device_close("shutting down");
	}
	if (usbpt_is_open()) {
		int owner = usbs.owner;

		usbs.owner = usbs.pending = -1;
		if (owner >= 0 && clients[owner].state == ST_OPEN)
			send_usb_gone(&clients[owner], "the receiver's stream is shutting down");
		usb_device_close("shutting down");
	}
	usbpt_exit();
	for (i = 0; i < n_slots; i++) {
		if (clients[i].state != ST_FREE) {
			if (clients[i].tls)
				tls_free(clients[i].tls);
			close(clients[i].fd);
			free(clients[i].b);
		}
	}
	close(lfd);
	if (tfd >= 0)
		close(tfd);
	state_clear();
	logmsg("stopped");
	return 0;
}
