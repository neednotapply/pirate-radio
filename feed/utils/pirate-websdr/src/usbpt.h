/* The USB pass-through (DESIGN.md, Part 5): one HackRF, for one client at a
   time, through libusb (usbpt.c) or, with --sim, a simulated one. This is
   only the device's side; who may have it, and what is said to the clients,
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

struct usb_entry {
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

/* sim: the simulated HackRF (no libusb, no sysfs). Nothing is opened here. */
int usbpt_init(int sim);
void usbpt_exit(void);

/* The HackRFs plugged in, and whether a PortaPack in Mayhem mode is: from
   sysfs (/sys/bus/usb/devices, or $PIRATE_SYSFS/bus/usb/devices), never by
   opening a device. 0, or -1 when it could not be looked at. */
int usbpt_scan(struct usb_scan *s);

/* Opens the (first) HackRF and claims interface 0; a device kept open since
   the last release is claimed again. 0, or -1 and why. */
int usbpt_open(struct usb_devinfo *info, char *err);
int usbpt_is_open(void);

/* Stops the stream, switches the transceiver and the antenna power off,
   releases interface 0; the device stays open. */
void usbpt_release(void);
/* Lets go of the device itself (releasing it first if need be). */
void usbpt_close(void);

/* The requests a client may make: libhackrf's numbers, receive only, each in
   the direction and with the length the app's driver sends (in: the length
   asked for, at most; out: the bytes of data, exactly). */
int usbpt_allowed(int in, int request, int value, int len);

/* What the open device is, as usbpt_open gave it (for a client that asks
   again). 0, or -1 when nothing is open. */
int usbpt_info(struct usb_devinfo *info);

/* One control transfer, type vendor, recipient device; synchronous, 1 s at
   most. For "in", buf has room for len bytes and *got is how many came; for
   "out", buf holds len bytes and *got is how many went. Not filtered: that
   is usbpt_allowed()'s. */
int usbpt_ctrl(int in, int request, int value, int idx, unsigned char *buf, int len,
	       int *got, char *err);

/* The bulk IN stream (endpoint 0x81): on after a transceiver-receive that
   went through, off after a transceiver-off. */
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
   transfer to fill again). */
int usbpt_next(const unsigned char **data, int *len, int *lost);
void usbpt_done(void);

/* Why the device was lost, as a client may be told ("the radio was unplugged"). */
const char *usbpt_error(void);

#endif
