/*
 * The USB pass-through's device side (DESIGN.md, Part 5): a HackRF or an
 * RTL-SDR, opened with libusb for one client's control transfers and its bulk
 * IN stream, or (--sim) a simulated one of either, which answers as the real
 * thing would and streams the same simulated band as the Listen page's --sim
 * radio. main.c decides who may have it and talks to the clients; this file
 * only knows the device.
 *
 * libusb in the poll() loop: its file descriptors are kept up to date through
 * the added/removed notifiers and handed to main.c to poll() with the
 * sockets; usbpt_service() runs libusb_handle_events_timeout_completed with a
 * zero timeout when one is ready. The bulk completion callback only queues the
 * finished transfer: main.c takes it with usbpt_next(), sends it, and gives
 * it back with usbpt_done(), which submits it again. So no client code, and no
 * synchronous libusb call, ever runs inside a libusb callback.
 *
 * This is free software, licensed under the MIT license.
 */
#define _POSIX_C_SOURCE 200809L

#include <dirent.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>

#ifdef WITH_USB
#include <libusb-1.0/libusb.h>
#endif

#include "clock.h"
#include "source.h"
#include "usbpt.h"

#define HACKRF_VID 0x1d50
#define PORTAPACK_PID 0x6018	/* a PortaPack running Mayhem: not a HackRF yet */
#define EP_IN 0x81
#define USB_XFERS 8		/* bulk transfers in flight */
#define CTRL_TIMEOUT_MS 1000
#define STOP_WAIT_MS 1000	/* for cancelled transfers to come back */
#define FAILS_MAX 20		/* transfers failing one after the other, then it has failed */
#define SIM_RATE_MAX 9600000.0	/* the simulated band's pattern is made for this much at most */
#define RTL_XTAL 28800000.0	/* the RTL2832U's crystal: the resampler's ratio is against this */
#define RTL_DEFAULT_RSAMP 0x03000000u	/* the ratio for 2.4 Msps */
#define RTL_SYSB 2		/* the system block, and the GPIO pins among it */
#define RTL_GPO 0x3001
#define RTL_GPOE 0x3003
#define RTL_GPD 0x3004
#define RTL_BIAS_PIN 0		/* the bias tee: GPIO 0, as in librtlsdr */

#ifdef WITH_USB
/* One bulk transfer: its own number, and the stream it was made for. */
struct bx {
	struct libusb_transfer *t;
	unsigned char *buf;
	unsigned gen;
	int i;
};
#endif

static struct {
	int sim;
	int kind;		/* USB_HACKRF or USB_RTLSDR: what is open (when open) */
	int open;		/* the device is held (claimed or kept open) */
	int claimed;
	int streaming;
	int gone;		/* it was unplugged: no more requests to it */
	int failed;		/* the stream broke: usbpt_next/usbpt_service say -1 */
	int holding;		/* a transfer is handed out, not yet done */
	int lost;		/* bytes were lost since the last one handed out */
	struct usb_devinfo info;
	char err[USB_ERR_LEN];

	/* the simulated HackRF: what it was told, and its stream */
	void *sh;		/* source_sim's radio, while receiving */
	double freq, rate;
	int lna, vga, amp, ant, mode;
	int fill, ready;
	unsigned char chunk[USB_CHUNK];

	/* an RTL-SDR, simulated or not: the resampler's ratio (28.8 MHz times 2^22
	   over it is the sample rate), the app's FIFO reset under way (between its
	   two writes), the bulk stream stopped for it (still "on" for main.c), and,
	   simulated, its pins */
	unsigned rs_hi, rs_lo;
	int fifo_reset;
	int paused;
	unsigned char gpo, gpoe, gpd;

#ifdef WITH_USB
	libusb_context *ctx;
	libusb_device_handle *h;
	struct bx *bx[USB_XFERS];	/* this stream's transfers */
	unsigned gen;		/* this stream's number; a transfer of an older one is freed, not counted */
	int orphans;		/* transfers of older streams still out there */
	int active[USB_XFERS];	/* submitted, its callback not yet run */
	int inflight;
	int ring[USB_XFERS];	/* finished, in order, waiting for usbpt_next */
	int rhead, rcount;
	int hold_idx;
	int fails;
	struct pollfd pfd[USB_MAX_POLLFDS];
	int npfd;
#endif
} u;

int usbpt_init(int sim)
{
	memset(&u, 0, sizeof(u));
	u.sim = sim;
	u.freq = 100e6;
	u.rate = 2e6;
	u.lna = 24;
	u.vga = 20;
	return 0;
}

const char *usbpt_kind_name(int kind)
{
	return kind == USB_RTLSDR ? "rtlsdr" : "hackrf";
}

const char *usbpt_error(void)
{
	return u.err;
}

static const char *kind_label(int kind)
{
	return kind == USB_RTLSDR ? "RTL-SDR" : "HackRF";
}

int usbpt_kind(void)
{
	return u.open ? u.kind : -1;
}

double usbpt_rate(void)
{
	return u.rate;
}

int usbpt_is_open(void)
{
	return u.open;
}

int usbpt_streaming(void)
{
	return u.streaming;
}

/* The USB block's registers the driver touches (USB_SYSCTL, USB_EPA_CTL,
   USB_EPA_MAXPKT), and the system block's (DEMOD_CTL, the GPIO pins GPO, GPOE
   and GPD, DEMOD_CTL_1): the register is in value. */
static int rtl_usb_reg(int value)
{
	return value == 0x2000 || value == 0x2148 || value == 0x2158;
}

static int rtl_sys_reg(int value)
{
	return value == 0x3000 || value == 0x3001 || value == 0x3003 || value == 0x3004 || value == 0x300b;
}

/* What the app's RTL-SDR driver (rtlsdr.ts, a port of librtlsdr) sends while
   receiving, and nothing else: request 0, the register block or demodulator
   page in index, the register (or the I2C address) in value. Above all not
   the I2C bus's other addresses (the EEPROM, 0xA0, keeps the dongle's USB ids
   and strings across power), nor the tuner, ROM and IR blocks (3, 4, 5), nor
   a register of the USB or system block the driver has no use for (the
   system block's reset and clock registers, the USB block's configuration). */
static int rtl_allowed(int in, int request, int value, int index, int len)
{
	if (request != 0)
		return 0;
	if (in) {
		if (index >= 0x0000 && index <= 0x000f)	/* a demodulator page: register * 256 + 0x20 */
			return (value & 0xff) == 0x20 && (len == 1 || len == 2);
		if (index == 0x0100)			/* the USB block */
			return rtl_usb_reg(value) && (len == 1 || len == 2);
		if (index == 0x0200)			/* the system block */
			return rtl_sys_reg(value) && (len == 1 || len == 2);
		if (index == 0x0600)			/* a read on the I2C bus: the tuner */
			return (value == 0x34 || value == 0x74) && len >= 1 && len <= 32;
		return 0;
	}
	if (index >= 0x0010 && index <= 0x001f)
		return (value & 0xff) == 0x20 && (len == 1 || len == 2);
	if (index == 0x0110)
		return rtl_usb_reg(value) && (len == 1 || len == 2);
	if (index == 0x0210)
		return rtl_sys_reg(value) && (len == 1 || len == 2);
	if (index == 0x0610)				/* a write on the I2C bus: the tuner */
		return (value == 0x34 || value == 0x74) && len >= 1 && len <= 8;
	return 0;
}

/* What the app's driver (hackrf.ts) sends while receiving, and nothing else:
   each request in one direction, with one length. The rest (SET_TXVGA_GAIN,
   firmware writes, anything unknown) is not let through. */
static int hackrf_allowed(int in, int request, int value, int len)
{
	if (len < 0)
		return 0;
	if (in) {
		switch (request) {
		case 14:			/* BOARD_ID_READ */
		case 19:			/* SET_LNA_GAIN (answers 1 byte) */
		case 20:			/* SET_VGA_GAIN */
		case 45:			/* BOARD_REV_READ */
			return len <= 1;
		case 15:			/* VERSION_STRING_READ */
			return len <= 255;
		case 18:			/* BOARD_PARTID_SERIALNO_READ */
			return len <= 24;
		default:
			return 0;
		}
	}
	switch (request) {
	case 1:				/* SET_TRANSCEIVER_MODE: off or receive, not transmit */
		return (value == 0 || value == 1) && len == 0;
	case 6:				/* SAMPLE_RATE_SET: frequency, divider */
	case 16:			/* SET_FREQ: MHz, Hz */
		return len == 8;
	case 7:				/* BASEBAND_FILTER_BANDWIDTH_SET */
	case 17:			/* AMP_ENABLE */
	case 23:			/* ANTENNA_ENABLE */
	case 29:			/* SET_HW_SYNC_MODE */
		return len == 0;
	default:
		return 0;
	}
}

int usbpt_allowed(int kind, int in, int request, int value, int index, int len)
{
	if (len < 0)
		return 0;
	if (kind == USB_RTLSDR)
		return rtl_allowed(in, request, value, index, len);
	return hackrf_allowed(in, request, value, len);
}

int usbpt_info(struct usb_devinfo *info)
{
	if (!u.open)
		return -1;
	*info = u.info;
	return 0;
}

static uint32_t le32(const unsigned char *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void put_le32(unsigned char *p, uint32_t v)
{
	p[0] = (unsigned char)(v & 0xff);
	p[1] = (unsigned char)((v >> 8) & 0xff);
	p[2] = (unsigned char)((v >> 16) & 0xff);
	p[3] = (unsigned char)((v >> 24) & 0xff);
}

/* ---------- looking, without opening ---------- */

#ifdef WITH_USB

static int hackrf_pid(long pid)
{
	return pid == 0x6089 || pid == 0x604b || pid == 0xcc15;
}

/* The ids the app's RTL-SDR driver knows (rtlsdr.ts, RTLSDR_FILTERS). */
static int rtl_ids(long vid, long pid)
{
	static const struct { long vid, pid; } ids[] = {
		{ 0x0bda, 0x2832 }, { 0x0bda, 0x2838 }, { 0x0ccd, 0x00a9 }, { 0x0ccd, 0x00b3 },
		{ 0x1554, 0x5020 }, { 0x185b, 0x0620 }, { 0x185b, 0x0650 }, { 0x1f4d, 0xb803 },
		{ 0x1f4d, 0xc803 },
	};
	size_t i;

	for (i = 0; i < sizeof(ids) / sizeof(ids[0]); i++)
		if (ids[i].vid == vid && ids[i].pid == pid)
			return 1;
	return 0;
}

/* The kind of radio these ids are, -1 for neither. */
static int kind_of(long vid, long pid)
{
	if (vid == HACKRF_VID && hackrf_pid(pid))
		return USB_HACKRF;
	if (rtl_ids(vid, pid))
		return USB_RTLSDR;
	return -1;
}

/* The first line of <dir>/<name>, trailing blanks off. 0, or -1 if not there. */
static int read_text(const char *dir, const char *name, char *out, size_t n)
{
	char path[600];
	FILE *f;
	size_t len;
	int w = snprintf(path, sizeof(path), "%s/%s", dir, name);

	if (w < 0 || (size_t)w >= sizeof(path))
		return -1;
	f = fopen(path, "r");
	if (!f)
		return -1;
	if (!fgets(out, (int)n, f)) {
		fclose(f);
		return -1;
	}
	fclose(f);
	len = strlen(out);
	while (len > 0 && (out[len - 1] == '\n' || out[len - 1] == '\r' || out[len - 1] == ' '))
		out[--len] = '\0';
	return 0;
}

static int scan_sysfs(struct usb_scan *s)
{
	const char *base = getenv("PIRATE_SYSFS");
	char devs[400];
	struct usb_entry found[USB_KINDS];
	struct dirent *e;
	int have[USB_KINDS] = { 0, 0 };
	DIR *d;
	int w, k;

	if (!base || !*base)
		base = "/sys";
	w = snprintf(devs, sizeof(devs), "%s/bus/usb/devices", base);
	if (w < 0 || (size_t)w >= sizeof(devs))
		return -1;
	d = opendir(devs);
	if (!d)
		return -1;
	while ((e = readdir(d)) != NULL) {
		char dir[700], text[64];
		struct usb_entry *en;
		long vid, pid;

		if (e->d_name[0] == '.' || strchr(e->d_name, ':'))	/* ':' is an interface, not a device */
			continue;
		w = snprintf(dir, sizeof(dir), "%s/%s", devs, e->d_name);
		if (w < 0 || (size_t)w >= sizeof(dir))
			continue;
		if (read_text(dir, "idVendor", text, sizeof(text)) != 0)
			continue;
		vid = strtol(text, NULL, 16);
		if (read_text(dir, "idProduct", text, sizeof(text)) != 0)
			continue;
		pid = strtol(text, NULL, 16);
		if (vid == HACKRF_VID && pid == PORTAPACK_PID) {
			s->portapack_mayhem = 1;
			continue;
		}
		k = kind_of(vid, pid);
		if (k < 0 || have[k])			/* at most one of each: the first found */
			continue;
		have[k] = 1;
		en = &found[k];
		memset(en, 0, sizeof(*en));
		en->kind = k;
		en->vendor = (int)vid;
		en->product = (int)pid;
		if (read_text(dir, "product", en->label, sizeof(en->label)) != 0 || !en->label[0])
			snprintf(en->label, sizeof(en->label), "%s", kind_label(k));
		if (read_text(dir, "serial", en->serial, sizeof(en->serial)) != 0)
			en->serial[0] = '\0';
	}
	closedir(d);
	for (k = 0; k < USB_KINDS; k++)			/* the HackRF first */
		if (have[k] && s->n < USB_MAX_LIST)
			s->dev[s->n++] = found[k];
	return 0;
}

#endif

int usbpt_scan(struct usb_scan *s)
{
	memset(s, 0, sizeof(*s));
	if (u.sim) {
		const char *absent = getenv("PIRATE_WEBSDR_SIM_ABSENT");
		struct usb_entry *en;

		if (!absent || strcmp(absent, "hackrf") != 0) {
			en = &s->dev[s->n++];
			en->kind = USB_HACKRF;
			en->vendor = HACKRF_VID;
			en->product = 0x6089;
			snprintf(en->label, sizeof(en->label), "HackRF One");
			snprintf(en->serial, sizeof(en->serial), "0000000000000000000000000000510a");
		}
		if (!absent || strcmp(absent, "rtlsdr") != 0) {
			en = &s->dev[s->n++];
			en->kind = USB_RTLSDR;
			en->vendor = 0x0bda;
			en->product = 0x2838;
			snprintf(en->label, sizeof(en->label), "RTL-SDR (sim)");
			snprintf(en->serial, sizeof(en->serial), "00000510");
		}
		return 0;
	}
#ifdef WITH_USB
	return scan_sysfs(s);
#else
	return 0;		/* nothing here can open one */
#endif
}

/* ---------- the simulated HackRF ---------- */

static void sim_apply_gains(void)
{
	char e[SRC_ERR_LEN];

	if (!u.sh)
		return;
	source_sim.set_gain(u.sh, "LNA", u.lna, e);
	source_sim.set_gain(u.sh, "VGA", u.vga, e);
	source_sim.set_gain(u.sh, "AMP", u.amp ? 14 : 0, e);
}

static double sim_rate(void)
{
	double r = u.rate;

	if (r > SIM_RATE_MAX)
		r = SIM_RATE_MAX;
	if (r < 200)
		r = 200;
	return r;
}

/* A control request, answered as a HackRF One would (libhackrf's numbers). A
   request in the wrong direction stalls, as on the device. */
static int sim_ctrl(int in, int req, int val, int idx, unsigned char *buf, int len, int *got)
{
	char e[SRC_ERR_LEN];
	int n;

	*got = 0;
	switch (req) {
	case 14:				/* BOARD_ID_READ: 2 is a HackRF One */
		if (!in)
			return USB_CTRL_STALL;
		if (len >= 1) {
			buf[0] = 2;
			*got = 1;
		}
		return USB_CTRL_OK;
	case 15: {				/* VERSION_STRING_READ */
		static const char ver[] = "sim";

		if (!in)
			return USB_CTRL_STALL;
		n = (int)sizeof(ver) - 1;
		if (n > len)
			n = len;
		memcpy(buf, ver, (size_t)n);
		*got = n;
		return USB_CTRL_OK;
	}
	case 18: {				/* BOARD_PARTID_SERIALNO_READ: 2 part id words, 4 serial words */
		unsigned char id[24];

		if (!in)
			return USB_CTRL_STALL;
		memset(id, 0, sizeof(id));
		put_le32(id, 0xa000cb3cu);
		put_le32(id + 4, 0x00000000u);
		put_le32(id + 20, 0x0000510au);	/* the serial's last word: ...510a */
		n = len < (int)sizeof(id) ? len : (int)sizeof(id);
		memcpy(buf, id, (size_t)n);
		*got = n;
		return USB_CTRL_OK;
	}
	case 45:				/* BOARD_REV_READ */
		if (!in)
			return USB_CTRL_STALL;
		if (len >= 1) {
			buf[0] = 0;
			*got = 1;
		}
		return USB_CTRL_OK;
	case 19:				/* SET_LNA_GAIN: answers 1 when it took it */
	case 20: {				/* SET_VGA_GAIN */
		int ok = req == 19 ? (idx >= 0 && idx <= 40) : (idx >= 0 && idx <= 62);

		if (!in)
			return USB_CTRL_STALL;
		if (ok) {
			if (req == 19)
				u.lna = idx & ~7;
			else
				u.vga = idx & ~1;
			sim_apply_gains();
		}
		if (len >= 1) {
			buf[0] = (unsigned char)(ok ? 1 : 0);
			*got = 1;
		}
		return USB_CTRL_OK;
	}
	default:
		break;
	}

	/* the rest are writes */
	if (in)
		return USB_CTRL_STALL;
	switch (req) {
	case 1:					/* SET_TRANSCEIVER_MODE */
		if (val != 0 && val != 1)
			return USB_CTRL_STALL;
		u.mode = val;
		break;
	case 6: {				/* SAMPLE_RATE_SET: frequency, divider */
		uint32_t fr, div;

		if (len != 8)
			return USB_CTRL_STALL;
		fr = le32(buf);
		div = le32(buf + 4);
		if (fr == 0 || div == 0)
			return USB_CTRL_STALL;
		u.rate = (double)fr / (double)div;
		if (u.sh && source_sim.set_rate(u.sh, sim_rate(), e) != 0)
			return USB_CTRL_STALL;
		break;
	}
	case 7:					/* BASEBAND_FILTER_BANDWIDTH_SET */
	case 29:				/* SET_HW_SYNC_MODE */
		break;
	case 16: {				/* SET_FREQ: MHz, Hz */
		double hz;

		if (len != 8)
			return USB_CTRL_STALL;
		hz = (double)le32(buf) * 1e6 + (double)le32(buf + 4);
		if (u.sh && source_sim.set_freq(u.sh, hz, e) != 0)
			return USB_CTRL_STALL;
		u.freq = hz;
		break;
	}
	case 17:				/* AMP_ENABLE */
		u.amp = val != 0;
		sim_apply_gains();
		break;
	case 23:				/* ANTENNA_ENABLE */
		u.ant = val != 0;
		break;
	default:
		return USB_CTRL_STALL;
	}
	*got = len;
	return USB_CTRL_OK;
}

/* The tuner's registers as the dongle returns them to a read (the R82xx hands
   its registers back bit-reversed): register 0 is 0x69 as it comes, the check
   value librtlsdr and the app's driver compare it with unreversed (a real
   R820T on the router answered 69 01 fd ff 07), the PLL says it has locked,
   the filter calibration came out as 8. */
static const unsigned char sim_tuner_regs[5] = { 0x69, 0x00, 0x02, 0x00, 0x10 };

/* A control request to the simulated RTL-SDR (its whitelist has been through):
   what the app's driver reads while it brings the dongle up is answered as an
   R820T and an idle RTL2832U would, the rest is taken. */
static int sim_rtl_ctrl(int in, int val, int idx, unsigned char *buf, int len, int *got)
{
	if (in) {
		memset(buf, 0, (size_t)len);
		if (idx == 0x0200) {			/* the system block: the pins are kept */
			if (val == RTL_GPO)
				buf[0] = u.gpo;
			else if (val == RTL_GPOE)
				buf[0] = u.gpoe;
			else if (val == RTL_GPD)
				buf[0] = u.gpd;
		} else if (idx == 0x0600 && val == 0x34) {	/* the tuner: an R820T */
			memcpy(buf, sim_tuner_regs, (size_t)len < sizeof(sim_tuner_regs) ? (size_t)len : sizeof(sim_tuner_regs));
		}
		*got = len;			/* (nothing at 0x74: zeros, which no probe takes for a tuner) */
		return USB_CTRL_OK;
	}
	if (idx == 0x0210 && len == 1) {
		if (val == RTL_GPO)
			u.gpo = buf[0];
		else if (val == RTL_GPOE)
			u.gpoe = buf[0];
		else if (val == RTL_GPD)
			u.gpd = buf[0];
	}
	*got = len;
	return USB_CTRL_OK;
}

static int sim_stream_start(char *err)
{
	u.sh = source_sim.open(usbpt_kind_name(u.kind), u.freq, sim_rate(), err);
	if (!u.sh)
		return -1;
	sim_apply_gains();
	if (source_sim.start(u.sh, err) != 0) {
		source_sim.close(u.sh);
		u.sh = NULL;
		return -1;
	}
	u.fill = u.ready = 0;
	return 0;
}

static void sim_stream_stop(void)
{
	if (u.sh) {
		source_sim.stop(u.sh);
		source_sim.close(u.sh);
		u.sh = NULL;
	}
	u.fill = u.ready = 0;
}

/* Reads what the simulated radio has made so far (it never waits) into the
   chunk being put together; a whole chunk is ready to be taken. */
static int sim_service(void)
{
	char e[SRC_ERR_LEN];
	int overflow = 0, n;

	if (!u.sh || u.ready)
		return 0;
	n = source_sim.read(u.sh, (int8_t *)(u.chunk + u.fill), (USB_CHUNK - u.fill) / 2, 0, &overflow, e);
	if (overflow)
		u.lost = 1;
	if (n < 0) {
		u.failed = 1;
		snprintf(u.err, sizeof(u.err), "the radio failed: %.100s", e);
		return -1;
	}
	if (n > 0 && u.kind == USB_RTLSDR) {
		int k;

		for (k = u.fill; k < u.fill + 2 * n; k++)	/* signed to offset binary: 0x80 is zero */
			u.chunk[k] ^= 0x80;
	}
	u.fill += 2 * n;
	if (u.fill >= USB_CHUNK)
		u.ready = 1;
	return 0;
}

/* ---------- libusb ---------- */

#ifdef WITH_USB

static void LIBUSB_CALL fd_added(int fd, short events, void *ud)
{
	int i;

	(void)ud;
	for (i = 0; i < u.npfd; i++) {
		if (u.pfd[i].fd == fd) {
			u.pfd[i].events = events;
			return;
		}
	}
	if (u.npfd < USB_MAX_POLLFDS) {
		u.pfd[u.npfd].fd = fd;
		u.pfd[u.npfd].events = events;
		u.pfd[u.npfd].revents = 0;
		u.npfd++;
	}
}

static void LIBUSB_CALL fd_removed(int fd, void *ud)
{
	int i;

	(void)ud;
	for (i = 0; i < u.npfd; i++) {
		if (u.pfd[i].fd == fd) {
			u.pfd[i] = u.pfd[--u.npfd];
			return;
		}
	}
}

static int real_init(char *err)
{
	const struct libusb_pollfd **list, **p;
	int rc;

	if (u.ctx)
		return 0;
	rc = libusb_init(&u.ctx);
	if (rc != 0) {
		u.ctx = NULL;
		snprintf(err, USB_ERR_LEN, "libusb: %s", libusb_strerror(rc));
		return -1;
	}
	/* the notifiers first, then what is there already (fd_added knows a fd it has) */
	libusb_set_pollfd_notifiers(u.ctx, fd_added, fd_removed, NULL);
	list = libusb_get_pollfds(u.ctx);
	if (list) {
		for (p = list; *p; p++)
			fd_added((*p)->fd, (*p)->events, NULL);
		libusb_free_pollfds(list);
	}
	return 0;
}

/* bcdDevice 0x0104 is "1.0.4"; bcdUSB 0x0200 is "2.0" */
static void bcd_text(unsigned bcd, int three, char *out, size_t n)
{
	unsigned major = ((bcd >> 12) & 0xf) * 10 + ((bcd >> 8) & 0xf);
	unsigned minor = (bcd >> 4) & 0xf, sub = bcd & 0xf;

	if (three)
		snprintf(out, n, "%u.%u.%u", major, minor, sub);
	else
		snprintf(out, n, "%u.%u", major, minor);
}

/* A string descriptor, ASCII only ("" if the device has none). */
static void get_string(libusb_device_handle *h, uint8_t idx, char *out, size_t n)
{
	unsigned char b[64];
	int r, i;

	out[0] = '\0';
	if (idx == 0)
		return;
	r = libusb_get_string_descriptor_ascii(h, idx, b, (int)sizeof(b));
	if (r <= 0)
		return;
	for (i = 0; i < r && (size_t)i + 1 < n; i++)
		out[i] = (b[i] >= 0x20 && b[i] < 0x7f) ? (char)b[i] : '?';
	out[i] = '\0';
}

static int real_open(int kind, char *err)
{
	libusb_device **list = NULL;
	libusb_device_handle *h = NULL;
	struct libusb_device_descriptor dd;
	ssize_t cnt, i;
	int rc = 0, found = 0, cfg = 0;

	if (real_init(err) != 0)
		return -1;
	cnt = libusb_get_device_list(u.ctx, &list);
	if (cnt < 0) {
		snprintf(err, USB_ERR_LEN, "libusb: %s", libusb_strerror((int)cnt));
		return -1;
	}
	memset(&dd, 0, sizeof(dd));
	for (i = 0; i < cnt && !found; i++) {
		struct libusb_device_descriptor d;

		if (libusb_get_device_descriptor(list[i], &d) != 0)
			continue;
		if (kind_of(d.idVendor, d.idProduct) != kind)
			continue;
		rc = libusb_open(list[i], &h);
		if (rc == 0) {
			dd = d;
			found = 1;
		} else {
			h = NULL;
		}
	}
	libusb_free_device_list(list, 1);
	if (!found) {
		if (rc != 0)
			snprintf(err, USB_ERR_LEN, "cannot open the %s: %s", kind_label(kind), libusb_strerror(rc));
		else
			snprintf(err, USB_ERR_LEN, "no %s found on the USB bus", kind_label(kind));
		return -1;
	}
	if (libusb_get_configuration(h, &cfg) == 0 && cfg != 1)
		libusb_set_configuration(h, 1);
	if (kind == USB_RTLSDR)		/* a kernel driver bound to the dongle (dvb_usb_rtl28xxu) is detached for the session */
		libusb_set_auto_detach_kernel_driver(h, 1);
	rc = libusb_claim_interface(h, 0);
	if (rc != 0) {
		snprintf(err, USB_ERR_LEN, "cannot claim the %s: %s (a job such as %s may have it)",
			kind_label(kind), libusb_strerror(rc), kind == USB_RTLSDR ? "rtl_tcp" : "ADS-B");
		libusb_close(h);
		return -1;
	}
	u.h = h;
	memset(&u.info, 0, sizeof(u.info));
	u.info.vendor = dd.idVendor;
	u.info.product = dd.idProduct;
	get_string(h, dd.iProduct, u.info.product_name, sizeof(u.info.product_name));
	get_string(h, dd.iManufacturer, u.info.manufacturer, sizeof(u.info.manufacturer));
	get_string(h, dd.iSerialNumber, u.info.serial, sizeof(u.info.serial));
	bcd_text(dd.bcdDevice, 1, u.info.version, sizeof(u.info.version));
	bcd_text(dd.bcdUSB, 0, u.info.usbver, sizeof(u.info.usbver));
	return 0;
}

static void note_gone(void)
{
	u.gone = 1;
	snprintf(u.err, sizeof(u.err), "the radio was unplugged");
}

static int real_ctrl(int in, int req, int val, int idx, unsigned char *buf, int len, int *got, char *err)
{
	uint8_t rt = (uint8_t)(LIBUSB_REQUEST_TYPE_VENDOR | LIBUSB_RECIPIENT_DEVICE |
			       (in ? LIBUSB_ENDPOINT_IN : LIBUSB_ENDPOINT_OUT));
	int rc = libusb_control_transfer(u.h, rt, (uint8_t)req, (uint16_t)val, (uint16_t)idx, buf,
					 (uint16_t)len, CTRL_TIMEOUT_MS);

	if (rc >= 0) {
		*got = rc;
		return USB_CTRL_OK;
	}
	if (rc == LIBUSB_ERROR_PIPE)
		return USB_CTRL_STALL;		/* the device stalled the request */
	if (rc == LIBUSB_ERROR_NO_DEVICE) {
		note_gone();
		snprintf(err, USB_ERR_LEN, "the radio was unplugged");
		return USB_CTRL_GONE;
	}
	snprintf(err, USB_ERR_LEN, "%s", libusb_strerror(rc));
	return USB_CTRL_ERROR;
}

static void free_bx(struct bx *x)
{
	if (!x)
		return;
	if (x->t)
		libusb_free_transfer(x->t);
	free(x->buf);
	free(x);
}

static void LIBUSB_CALL bulk_cb(struct libusb_transfer *t)
{
	struct bx *x = t->user_data;

	if (x->gen != u.gen) {
		/* one of a stream that was stopped, coming back late: nobody wants it */
		free_bx(x);
		u.orphans--;
		return;
	}
	/* only queued: main.c sends it from the loop, and submits it again */
	u.active[x->i] = 0;
	u.inflight--;
	if (u.rcount < USB_XFERS) {
		u.ring[(u.rhead + u.rcount) % USB_XFERS] = x->i;
		u.rcount++;
	}
}

static void free_transfers(void)
{
	int i;

	for (i = 0; i < USB_XFERS; i++) {
		free_bx(u.bx[i]);
		u.bx[i] = NULL;
	}
}

static int none_inflight(void)
{
	return u.inflight <= 0;
}

static int no_orphans(void)
{
	return u.orphans <= 0;
}

/* Handles libusb's events for up to ms, or until enough() says so. */
static void pump_events(int ms, int (*enough)(void))
{
	long long deadline = mono_ms() + ms;

	while (!enough() && mono_ms() < deadline) {
		struct timeval tv = { 0, 50000 };

		libusb_handle_events_timeout_completed(u.ctx, &tv, NULL);
	}
}

static void real_stream_stop(void)
{
	int i, late = 0;

	u.holding = 0;
	for (i = 0; i < USB_XFERS; i++)
		if (u.bx[i] && u.active[i])
			libusb_cancel_transfer(u.bx[i]->t);	/* NOT_FOUND: it had finished */
	pump_events(STOP_WAIT_MS, none_inflight);
	/* What has not come back is no stream's any more: the generation moves on, and
	   each of those is freed by its own callback whenever it comes (never reused,
	   never counted). The rest are freed here. */
	u.gen++;
	for (i = 0; i < USB_XFERS; i++) {
		if (u.bx[i] && u.active[i]) {
			u.bx[i] = NULL;
			late++;
		}
		u.active[i] = 0;
	}
	if (late) {
		fprintf(stderr, "hackrf: %d transfers did not come back after being cancelled\n", late);
		u.orphans += late;
	}
	free_transfers();
	u.inflight = 0;
	u.rhead = u.rcount = 0;
}

static int submit(int i)
{
	int rc = libusb_submit_transfer(u.bx[i]->t);

	if (rc == 0) {
		u.active[i] = 1;
		u.inflight++;
		return 0;
	}
	u.failed = 1;
	if (rc == LIBUSB_ERROR_NO_DEVICE)
		note_gone();
	else
		snprintf(u.err, sizeof(u.err), "the radio failed: %s", libusb_strerror(rc));
	return -1;
}

static int real_stream_start(char *err)
{
	int i;

	u.rhead = u.rcount = u.inflight = u.fails = 0;
	u.lost = u.failed = u.holding = 0;
	for (i = 0; i < USB_XFERS; i++) {
		struct bx *x = calloc(1, sizeof(*x));

		u.bx[i] = x;
		if (x) {
			x->i = i;
			x->gen = u.gen;
			x->buf = malloc(USB_CHUNK);
			x->t = libusb_alloc_transfer(0);
		}
		if (!x || !x->buf || !x->t) {
			snprintf(err, USB_ERR_LEN, "out of memory");
			free_transfers();
			return -1;
		}
		libusb_fill_bulk_transfer(x->t, u.h, EP_IN, x->buf, USB_CHUNK, bulk_cb, x, 0);
	}
	for (i = 0; i < USB_XFERS; i++) {
		if (submit(i) != 0) {
			snprintf(err, USB_ERR_LEN, "%s", u.err[0] ? u.err : "a transfer would not start");
			real_stream_stop();
			u.failed = 0;
			return -1;
		}
	}
	return 0;
}

static int real_service(const struct pollfd *fds, int n)
{
	struct timeval tv, zero = { 0, 0 };
	int i, ready = 0, rc;

	if (!u.ctx)
		return 0;
	for (i = 0; i < n; i++)
		if (fds[i].revents)
			ready = 1;
	if (!ready && libusb_get_next_timeout(u.ctx, &tv) == 1 && tv.tv_sec == 0 && tv.tv_usec == 0)
		ready = 1;
	if (ready) {
		rc = libusb_handle_events_timeout_completed(u.ctx, &zero, NULL);
		if (rc != 0 && rc != LIBUSB_ERROR_INTERRUPTED && rc != LIBUSB_ERROR_TIMEOUT) {
			u.failed = 1;
			if (rc == LIBUSB_ERROR_NO_DEVICE)
				note_gone();
			else
				snprintf(u.err, sizeof(u.err), "the radio failed: %s", libusb_strerror(rc));
		}
	}
	return u.failed ? -1 : 0;
}

static int real_next(const unsigned char **data, int *len, int *lost)
{
	if (u.failed)
		return -1;
	if (u.holding)
		return 0;
	while (u.rcount > 0) {
		int i = u.ring[u.rhead];
		struct libusb_transfer *t = u.bx[i]->t;

		u.rhead = (u.rhead + 1) % USB_XFERS;
		u.rcount--;
		if (t->status == LIBUSB_TRANSFER_COMPLETED) {
			u.fails = 0;
			if (t->actual_length > 0) {
				*data = t->buffer;
				*len = t->actual_length;
				*lost = u.lost;
				u.lost = 0;
				u.holding = 1;
				u.hold_idx = i;
				return 1;
			}
			if (submit(i) != 0)		/* a transfer of no bytes: not sent, read again */
				return -1;
		} else if (t->status == LIBUSB_TRANSFER_NO_DEVICE) {
			note_gone();
			u.failed = 1;
			return -1;
		} else if (t->status == LIBUSB_TRANSFER_CANCELLED) {
			continue;			/* only when stopping */
		} else {
			/* an error, a timeout, an overflow, a stall: bytes may be lost; read on */
			if (t->status == LIBUSB_TRANSFER_STALL)
				libusb_clear_halt(u.h, EP_IN);
			u.lost = 1;
			if (++u.fails > FAILS_MAX) {
				u.failed = 1;
				snprintf(u.err, sizeof(u.err), "the radio failed: its transfers keep failing");
				return -1;
			}
			if (submit(i) != 0)
				return -1;
		}
	}
	return 0;
}

#endif /* WITH_USB */

/* ---------- the calls ---------- */

/* One bit of one of the system block's GPIO registers, read and written back
   (whatever the device says: this is a safety, so a failed read is skipped). */
static void rtl_gpio_bit(int reg, int bit, int on)
{
	unsigned char b[1];
	char e[USB_ERR_LEN];
	int got;

	if (usbpt_ctrl(1, 0, reg, RTL_SYSB << 8, b, 1, &got, e) == USB_CTRL_OK && got == 1) {
		b[0] = (unsigned char)(on ? (b[0] | bit) : (b[0] & ~bit));
		usbpt_ctrl(0, 0, reg, (RTL_SYSB << 8) | 0x10, b, 1, &got, e);
	}
}

/* An RTL-SDR's bias tee off, as librtlsdr's rtlsdr_set_bias_tee(0) does it: GPIO 0
   made an output, its bit cleared. The bit is cleared first, and again at the end,
   so a pin that had a high bit latched is never driven high for an instant. */
static void rtl_bias_off(void)
{
	const int bit = 1 << RTL_BIAS_PIN;
	static const int steps[4][2] = {
		{ RTL_GPO, 0 }, { RTL_GPD, 0 }, { RTL_GPOE, 1 }, { RTL_GPO, 0 },
	};
	int i;

	for (i = 0; i < 4; i++) {
		rtl_gpio_bit(steps[i][0], bit, steps[i][1]);
		/* the simulated pin says so if it was ever driven high on the way */
		if (u.sim && (u.gpoe & bit) && !(u.gpd & bit) && (u.gpo & bit))
			fprintf(stderr, "rtlsdr (sim): the bias tee pin was driven high while being turned off\n");
	}
}

/* The bulk stream, stopped and started again for the app's FIFO reset: its
   transfers are cancelled (and waited for) before the first write of the pair
   goes out, so none fails and no completed one from before the reset is left
   to be sent after it. main.c still has the stream as running. */
static void rtl_stream_pause(void)
{
	if (u.sim) {
		sim_stream_stop();
	} else {
#ifdef WITH_USB
		real_stream_stop();
#endif
	}
	u.paused = 1;
}

static void rtl_stream_resume(void)
{
	char e[USB_ERR_LEN] = "";
	int rc = 0;

	u.paused = 0;
	if (u.sim) {
		rc = sim_stream_start(e);
	} else {
#ifdef WITH_USB
		rc = real_stream_start(e);
#endif
	}
	if (rc != 0) {
		u.failed = 1;
		snprintf(u.err, sizeof(u.err), "the radio's stream did not start again: %.100s", e);
	}
}

/* An RTL-SDR's FIFO reset is two writes to USB_EPA_CTL, 0x1002 and then 0x0000
   (the two bytes, big-endian). Before the first goes to the device: a bulk
   stream that runs is stopped. */
static int rtl_epa_write(int value, int idx, const unsigned char *buf, int len, int data)
{
	return idx == 0x0110 && value == 0x2148 && len == 2 && buf[0] == (unsigned char)(data >> 8) &&
	       buf[1] == (unsigned char)(data & 0xff);
}

static int rtl_before_write(int value, int idx, const unsigned char *buf, int len)
{
	if (!rtl_epa_write(value, idx, buf, len, 0x1002))
		return 0;
	u.fifo_reset = 1;
	if (!u.streaming || u.paused)
		return 0;
	rtl_stream_pause();
	return 1;
}

/* What a client wrote that the bridge itself has to know of: an RTL-SDR's
   resampler ratio (the stream's rate), and the end of its FIFO reset (the
   endpoint's halt cleared, the bulk stream that was on started again). */
static void rtl_note_write(int value, int idx, const unsigned char *buf, int len)
{
	if (idx == 0x0011 && len == 2 && ((value >> 8) == 0x9f || (value >> 8) == 0xa1)) {
		unsigned long long rsamp;

		if ((value >> 8) == 0x9f)
			u.rs_hi = ((unsigned)buf[0] << 8) | buf[1];
		else
			u.rs_lo = ((unsigned)buf[0] << 8) | buf[1];
		rsamp = ((unsigned long long)u.rs_hi << 16) | u.rs_lo;
		if (rsamp != 0) {
			char e[SRC_ERR_LEN];

			u.rate = RTL_XTAL * 4194304.0 / (double)rsamp;
			if (u.sim && u.sh)
				source_sim.set_rate(u.sh, sim_rate(), e);	/* (a rate it cannot do stays as it was) */
		}
	} else if (u.fifo_reset && rtl_epa_write(value, idx, buf, len, 0x0000)) {
		u.fifo_reset = 0;
#ifdef WITH_USB
		if (!u.sim && (!u.streaming || u.paused))	/* (not with transfers in flight) */
			libusb_clear_halt(u.h, EP_IN);
#endif
		if (u.paused)
			rtl_stream_resume();
	}
}

int usbpt_open(int kind, struct usb_devinfo *info, char *err)
{
	if (u.open && u.kind != kind) {
		snprintf(err, USB_ERR_LEN, "the %s is open: one radio at a time", kind_label(u.kind));
		return -1;
	}
	if (u.open) {
		/* kept open since the last release: claimed again */
		if (!u.claimed) {
#ifdef WITH_USB
			if (!u.sim) {
				int rc = libusb_claim_interface(u.h, 0);

				if (rc != 0) {
					snprintf(err, USB_ERR_LEN, "cannot claim the %s again: %s", kind_label(kind),
						libusb_strerror(rc));
					u.gone = 1;	/* it is not usable; let it go */
					usbpt_close();
					return -1;
				}
			}
#endif
			u.claimed = 1;
		}
		*info = u.info;
		return 0;
	}
	u.gone = u.failed = 0;
	u.err[0] = '\0';
	u.kind = kind;
	u.fifo_reset = u.paused = 0;
	u.rs_hi = RTL_DEFAULT_RSAMP >> 16;
	u.rs_lo = RTL_DEFAULT_RSAMP & 0xffff;
	u.gpo = u.gpoe = u.gpd = 0;
	if (u.sim) {
		const char *absent = getenv("PIRATE_WEBSDR_SIM_ABSENT");

		if (absent && strcmp(absent, usbpt_kind_name(kind)) == 0) {
			snprintf(err, USB_ERR_LEN, "no %s found (simulated)", usbpt_kind_name(kind));
			return -1;
		}
		memset(&u.info, 0, sizeof(u.info));
		if (kind == USB_RTLSDR) {
			u.info.vendor = 0x0bda;
			u.info.product = 0x2838;
			snprintf(u.info.product_name, sizeof(u.info.product_name), "RTL-SDR (sim)");
			snprintf(u.info.manufacturer, sizeof(u.info.manufacturer), "Realtek");
			snprintf(u.info.serial, sizeof(u.info.serial), "00000510");
			snprintf(u.info.version, sizeof(u.info.version), "1.0.0");
			u.freq = 100e6;
			u.rate = RTL_XTAL * 4194304.0 / (double)RTL_DEFAULT_RSAMP;
		} else {
			u.info.vendor = HACKRF_VID;
			u.info.product = 0x6089;
			snprintf(u.info.product_name, sizeof(u.info.product_name), "HackRF One");
			snprintf(u.info.manufacturer, sizeof(u.info.manufacturer), "Great Scott Gadgets");
			snprintf(u.info.serial, sizeof(u.info.serial), "0000000000000000000000000000510a");
			snprintf(u.info.version, sizeof(u.info.version), "1.0.4");
			u.freq = 100e6;
			u.rate = 2e6;
		}
		snprintf(u.info.usbver, sizeof(u.info.usbver), "2.0");
		u.lna = 24;
		u.vga = 20;
		u.amp = u.ant = u.mode = 0;
	} else {
#ifdef WITH_USB
		if (real_open(kind, err) != 0)
			return -1;
		u.rate = kind == USB_RTLSDR ? RTL_XTAL * 4194304.0 / (double)RTL_DEFAULT_RSAMP : 2e6;
#else
		snprintf(err, USB_ERR_LEN, "this build has no libusb (USB=0): only --sim has a HackRF to give");
		return -1;
#endif
	}
	u.open = u.claimed = 1;
	*info = u.info;
	if (kind == USB_RTLSDR) {
		/* ... and an RTL-SDR may have been left with its bias tee on: off */
		rtl_bias_off();
	} else if (!u.sim) {
		/* Freshly opened, so what it was doing before is not known (a crash, a kill or
		   a wedge may have left it receiving, or with DC on the antenna port): off,
		   before anybody is handed it. */
		unsigned char none[1];
		char e[USB_ERR_LEN];
		int got;

		usbpt_ctrl(0, 1, 0, 0, none, 0, &got, e);
		usbpt_ctrl(0, 23, 0, 0, none, 0, &got, e);
	}
	return 0;
}

int usbpt_ctrl(int in, int request, int value, int idx, unsigned char *buf, int len,
	       int *got, char *err)
{
	int rc, paused_here = 0;

	*got = 0;
	if (!u.open || !u.claimed) {
		snprintf(err, USB_ERR_LEN, "no device is open");
		return USB_CTRL_ERROR;
	}
	if (!in && u.kind == USB_RTLSDR)
		paused_here = rtl_before_write(value, idx, buf, len);
	if (u.sim) {
		rc = u.kind == USB_RTLSDR ? sim_rtl_ctrl(in, value, idx, buf, len, got)
					  : sim_ctrl(in, request, value, idx, buf, len, got);
	} else {
#ifdef WITH_USB
		rc = real_ctrl(in, request, value, idx, buf, len, got, err);
#else
		snprintf(err, USB_ERR_LEN, "no device is open");
		return USB_CTRL_ERROR;
#endif
	}
	if (!in && u.kind == USB_RTLSDR) {
		if (rc == USB_CTRL_OK)
			rtl_note_write(value, idx, buf, len);
		else if (paused_here && u.paused && rc != USB_CTRL_GONE)
			rtl_stream_resume();	/* the reset did not start: the stream goes on */
	}
	return rc;
}

int usbpt_stream_start(char *err)
{
	if (!u.open || !u.claimed) {
		snprintf(err, USB_ERR_LEN, "no device is open");
		return -1;
	}
	if (u.streaming)
		return 0;
	u.lost = u.failed = u.holding = 0;
	if (u.sim) {
		if (sim_stream_start(err) != 0)
			return -1;
	} else {
#ifdef WITH_USB
		if (real_stream_start(err) != 0)
			return -1;
#else
		return -1;
#endif
	}
	u.streaming = 1;
	return 0;
}

void usbpt_stream_stop(void)
{
	if (!u.streaming)
		return;
	u.streaming = 0;
	u.holding = 0;
	u.paused = 0;
	if (u.sim) {
		sim_stream_stop();
		return;
	}
#ifdef WITH_USB
	real_stream_stop();
#endif
}

void usbpt_release(void)
{
	unsigned char none[1];
	char err[USB_ERR_LEN];
	int got;

	if (!u.open || !u.claimed)
		return;
	usbpt_stream_stop();
	if (!u.gone) {
		if (u.kind == USB_RTLSDR) {
			rtl_bias_off();		/* always, whatever the client did */
		} else {
			/* always, whatever the client did: receiving off, antenna power off */
			usbpt_ctrl(0, 1, 0, 0, none, 0, &got, err);
			usbpt_ctrl(0, 23, 0, 0, none, 0, &got, err);
		}
#ifdef WITH_USB
		if (!u.sim && u.h)
			libusb_release_interface(u.h, 0);
#endif
	}
	u.claimed = 0;
}

void usbpt_close(void)
{
	if (!u.open)
		return;
	usbpt_release();
#ifdef WITH_USB
	if (!u.sim && u.h) {
		if (u.orphans > 0 && u.ctx)
			pump_events(STOP_WAIT_MS / 5, no_orphans);	/* cancelled long ago: should be back */
		libusb_close(u.h);
		u.h = NULL;
	}
#endif
	u.open = u.claimed = 0;
	u.gone = u.failed = 0;
}

void usbpt_exit(void)
{
	usbpt_close();
#ifdef WITH_USB
	if (u.ctx) {
		libusb_exit(u.ctx);
		u.ctx = NULL;
	}
#endif
}

int usbpt_pollfds(struct pollfd *out, int max)
{
#ifdef WITH_USB
	int i, n = 0;

	if (u.sim)
		return 0;
	for (i = 0; i < u.npfd && n < max; i++) {
		out[n].fd = u.pfd[i].fd;
		out[n].events = u.pfd[i].events;
		out[n].revents = 0;
		n++;
	}
	return n;
#else
	(void)out;
	(void)max;
	return 0;
#endif
}

int usbpt_wait_ms(void)
{
	if (!u.streaming)
		return -1;
	if (u.sim)
		return 4;		/* it has no descriptor to wait on: looked at often */
	return 100;			/* the descriptors wake the loop; this is a safety net */
}

int usbpt_service(const struct pollfd *fds, int n)
{
	if (!u.streaming)
		return 0;
	if (u.sim)
		return sim_service();
#ifdef WITH_USB
	return real_service(fds, n);
#else
	(void)fds;
	(void)n;
	return 0;
#endif
}

int usbpt_next(const unsigned char **data, int *len, int *lost)
{
	if (!u.streaming)
		return 0;
	if (u.sim) {
		if (u.failed)
			return -1;
		if (!u.ready || u.holding)
			return 0;
		*data = u.chunk;
		*len = USB_CHUNK;
		*lost = u.lost;
		u.lost = 0;
		u.holding = 1;
		return 1;
	}
#ifdef WITH_USB
	return real_next(data, len, lost);
#else
	return 0;
#endif
}

void usbpt_done(void)
{
	if (!u.holding)
		return;
	u.holding = 0;
	if (u.sim) {
		u.ready = 0;
		u.fill = 0;
		return;
	}
#ifdef WITH_USB
	submit(u.hold_idx);			/* a failure is flagged: usbpt_next says so */
#endif
}
