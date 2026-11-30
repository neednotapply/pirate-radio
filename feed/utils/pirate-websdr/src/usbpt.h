/* The USB pass-through (DESIGN.md, Part 5): one radio, a HackRF or an
   RTL-SDR, for one client at a time, through libusb (usbpt.c) or, with --sim,
   a simulated one of each. This is only the device's side; who may have it, and what is said to the clients,
   is main.c's. Single-threaded: everything is called from the poll() loop. */
#ifndef PIRATE_WEBSDR_USBPT_H
#define PIRATE_WEBSDR_USBPT_H

#include <poll.h>

#define USB_ERR_LEN 160		/* every err argument has room for this */
#define USB_MAX_LIST 4
#define USB_MAX_POLLFDS 16
#define USB_CHUNK 65536		/* a bulk transfer, and so a frame's payload */
#define USB_CTRL_IN_MAX 256
#define USB_CTRL_OUT_MAX 64

/* The two kinds of radio the pass-through knows. */
enum { USB_HACKRF, USB_RTLSDR };
#define USB_KINDS 2

struct usb_entry {
	int kind;		/* USB_HACKRF, USB_RTLSDR */
	int vendor, product;
	char label[48];
	char serial[48];
};

struct usb_scan {
	int n;
	struct usb_entry dev[USB_MAX_LIST];
	int portapack_mayhem;	/* a PortaPack in Mayhem mode (1d50:6018) is plugged in */
};

struct usb_devinfo {
	int vendor, product;
	char product_name[64], manufacturer[64], serial[48];
	char version[16];	/* "1.0.4" */
	char usbver[8];		/* "2.0" */
};

/* What a control transfer came to. */
enum { USB_CTRL_OK, USB_CTRL_STALL, USB_CTRL_ERROR, USB_CTRL_GONE };

/* "hackrf" or "rtlsdr". */
const char *usbpt_kind_name(int kind);

/* sim: the simulated radios (no libusb, no sysfs). Nothing is opened here. */
int usbpt_init(int sim);
void usbpt_exit(void);

/* The radios plugged in (a HackRF, then an RTL-SDR: at most one of each, the
   first found), and whether a PortaPack in Mayhem mode is: from sysfs
   (/sys/bus/usb/devices, or $PIRATE_SYSFS/bus/usb/devices), never by opening
   a device. 0, or -1 when it could not be looked at. */
int usbpt_scan(struct usb_scan *s);

/* Opens the (first) radio of that kind and claims interface 0; a device kept
   open since the last release is claimed again (the caller closes one of
   the other kind first). 0, or -1 and why. A radio opened fresh is made safe
   before it is handed over: a HackRF's transceiver and antenna power off, an
   RTL-SDR's bias tee off. */
int usbpt_open(int kind, struct usb_devinfo *info, char *err);
int usbpt_is_open(void);
/* The kind of the open device (kept open or not), -1 when none. */
int usbpt_kind(void);

/* Stops the stream and makes the device safe (a HackRF: transceiver and
   antenna power off; an RTL-SDR: bias tee off), releases interface 0; the
   device stays open. */
void usbpt_release(void);
/* Lets go of the device itself (releasing it first if need be). */
void usbpt_close(void);

/* The requests a client may make of a radio of that kind, receive only, each
   in the direction and with the length the app's driver sends. A HackRF's:
   libhackrf's numbers (in: the length asked for, at most; out: the bytes of
   data, exactly; the index is the request's own business). An RTL-SDR's:
   request 0, and the register block, or I2C address, in index and value
   (Part 5). */
int usbpt_allowed(int kind, int in, int request, int value, int index, int len);

/* An RTL-SDR's sample rate as its resampler registers say (what a client that
   wrote them has asked for; 2.4 Msps until it does). */
double usbpt_rate(void);

/* What the open device is, as usbpt_open gave it (for a client that asks
   again). 0, or -1 when nothing is open. */
int usbpt_info(struct usb_devinfo *info);

/* One control transfer, type vendor, recipient device; synchronous, 1 s at
   most. For "in", buf has room for len bytes and *got is how many came; for
   "out", buf holds len bytes and *got is how many went. Not filtered: that
   is usbpt_allowed()'s. */
int usbpt_ctrl(int in, int request, int value, int idx, unsigned char *buf, int len,
	       int *got, char *err);

/* The bulk IN stream (endpoint 0x81): a HackRF's is on after a
   transceiver-receive that went through, off after a transceiver-off; an
   RTL-SDR's is on from a `bulk` on until a `bulk` off. */
int usbpt_stream_start(char *err);
void usbpt_stream_stop(void);
int usbpt_streaming(void);

/* For the poll() loop. usbpt_pollfds adds libusb's file descriptors (none
   for the simulated one) and returns how many; usbpt_wait_ms is the longest
   poll() may sleep for the stream's sake (-1: no limit); usbpt_service runs
   what is ready (fds, n: the same descriptors after poll(); may be NULL, 0)
   and returns -1 when the device failed (usbpt_error says why). */
int usbpt_pollfds(struct pollfd *out, int max);
int usbpt_wait_ms(void);
int usbpt_service(const struct pollfd *fds, int n);

/* The next completed transfer with data: 1 and its bytes (valid until
   usbpt_done), *lost set when bytes were lost before it; 0 for none; -1 when
   the device failed. usbpt_done gives it back (a real device is given the
   transfer to fill again). An RTL-SDR's bytes are as the dongle gave them
   (offset binary). */
int usbpt_next(const unsigned char **data, int *len, int *lost);
void usbpt_done(void);

/* Why the device was lost, as a client may be told ("the radio was unplugged"). */
const char *usbpt_error(void);

#endif
