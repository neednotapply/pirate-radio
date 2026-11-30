# pirate-websdr, by itself (the OpenWrt package's Makefile is one directory up).
#
#   make            with SoapySDR: the real radios, and the simulated one (--sim)
#   make SOAPY=0    without: the simulated radio only. Builds with any C99
#                   compiler on a POSIX system, for the tests (tests/websdr/).
#   make TLS=0      without OpenSSL: no TLS port (--tls-port is refused)
#   make USB=0      without libusb: the USB pass-through has only its
#                   simulated HackRF (--sim)

SOAPY ?= 1
TLS ?= 1
USB ?= 1

CC ?= cc
CFLAGS ?= -O2
WARN := -std=c99 -Wall -Wextra

OBJS := main.o ws.o json.o source_sim.o usbpt.o
HDRS := clock.h json.h source.h tls.h usbpt.h ws.h
DEFS :=
LIBS :=

ifeq ($(SOAPY),1)
OBJS += source_soapy.o
DEFS += -DWITH_SOAPY
LIBS += -lSoapySDR
endif

ifeq ($(TLS),1)
OBJS += tls.o
DEFS += -DWITH_TLS
LIBS += -lssl -lcrypto
endif

ifeq ($(USB),1)
DEFS += -DWITH_USB
LIBS += -lusb-1.0
endif

LDLIBS := $(LIBS) -lm

all: pirate-websdr

pirate-websdr: $(OBJS)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(OBJS) $(LDLIBS)

%.o: %.c $(HDRS)
	$(CC) $(CFLAGS) $(WARN) $(DEFS) -c -o $@ $<

clean:
	rm -f $(OBJS) source_soapy.o tls.o pirate-websdr

.PHONY: all clean
