#!/usr/bin/env python3
"""End-to-end test of Mayhem Mobile's way to the router's radio: the USB
pass-through and the TLS port of pirate-websdr, against
feed/utils/pirate-websdr/DESIGN.md, Part 5.

    python3 tests/websdr/test_usb.py --bin feed/utils/pirate-websdr/src/pirate-websdr [--tls]

starts that binary with --sim (a simulated HackRF stands in for the real one:
no libusb, no sysfs) and tests the pass-through over ws://, and with --tls
(the binary was built with TLS=1) over wss:// as well, with a throwaway
self-signed certificate made by the openssl command line.

Python's standard library only, and the openssl command for the certificate.
Prints "ok - ..." and "FAIL - ..." lines, as the other tests here do; exit
status 1 when anything failed.
"""

import argparse
import itertools
import json
import os
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_bridge as tb                                    # noqa: E402  (the WebSocket client and the bridge's harness)
from test_bridge import Bridge, Failed, Gone, Refused, check, free_port, tone_power   # noqa: E402

POSIX = os.name == "posix"
SERIAL = "0000000000000000000000000000510a"
RATE = 2000000                  # the stream the tests ask for: 4 MB/s
CHUNK = 65536


# ---------- the clients ----------

class _TLSSocket:
    """Stands in for the socket module inside test_bridge while a WS is made,
    so that the socket it opens is a TLS one (the handshake is done by
    connect(), which WS does with its timeout set)."""

    def __init__(self, ctx):
        self.ctx = ctx

    def __getattr__(self, name):
        return getattr(socket, name)

    def socket(self, *a, **k):
        return self.ctx.wrap_socket(socket.socket(*a, **k), server_hostname=None)


def client_ctx(max_version=None, ciphers=None):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    if max_version:
        ctx.maximum_version = max_version
    if ciphers:
        ctx.set_ciphers(ciphers)
    return ctx


def gen_cert(d, cn="pirate-test"):
    """A throwaway self-signed EC P-256 certificate and key in d, as
    server.crt and server.key. Replaced in one step each, as a renewal does."""
    os.makedirs(d, exist_ok=True)
    key, crt = os.path.join(d, "server.key"), os.path.join(d, "server.crt")
    env = dict(os.environ, MSYS_NO_PATHCONV="1")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                    "-nodes", "-keyout", key + ".new", "-out", crt + ".new", "-days", "2", "-subj", "/CN=" + cn],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    os.replace(key + ".new", key)
    os.replace(crt + ".new", crt)


class Env:
    """One bridge for the lot: the plain port, and the TLS one when there is TLS."""

    HANDED_MS = 3000            # what SIGUSR1 holds usb_open off for (15 s in life)

    def __init__(self, binary, tls):
        self.dir = tempfile.mkdtemp(prefix="websdr-usb-")
        self.certdir = os.path.join(self.dir, "cert")
        os.mkdir(self.certdir)
        self.state = os.path.join(self.dir, "state")
        self.tls = tls
        self.tport = None
        args = ["--linger", "30", "--state-file", self.state, "--cert-dir", self.certdir]
        if tls:
            gen_cert(self.certdir)
            self.tport = free_port()
            args += ["--tls-port", str(self.tport)]
        self.bridge = Bridge(binary, *args, env={"PIRATE_WEBSDR_HANDED_MS": str(self.HANDED_MS)})

    def stop(self):
        status = self.bridge.stop()
        shutil.rmtree(self.dir, ignore_errors=True)
        return status

    def connect(self, scheme, ctx=None, **kw):
        """A client of that scheme, past its hello."""
        ws = self.raw(scheme, ctx, **kw)
        ws.wait("hello")
        return ws

    def raw(self, scheme, ctx=None, **kw):
        if scheme == "ws":
            return self.bridge.connect(**kw)
        saved = tb.socket
        tb.socket = _TLSSocket(ctx or client_ctx())
        try:
            return tb.WS(self.bridge.host, self.tport, **kw)
        finally:
            tb.socket = saved

    def port(self, scheme):
        return self.bridge.port if scheme == "ws" else self.tport


# ---------- what the tests say to the bridge ----------

def next_json(ws, types, timeout=10.0):
    """The next text message of one of these types; IQ frames and the rest are passed over."""
    deadline = time.monotonic() + timeout
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            raise Failed("no %s message in %.1f s" % ("/".join(types), timeout))
        try:
            ev = ws.event(left)
        except TimeoutError:
            raise Failed("no %s message in %.1f s" % ("/".join(types), timeout))
        if ev[0] == "close":
            raise Failed("closed (%s) while waiting for %s" % (ev[1], "/".join(types)))
        if ev[0] == "json" and ev[1].get("type") in types:
            return ev[1]


def take(ws, timeout=10.0):
    """usb_open, until it is answered (a `busy` that is only the client before
    this one being hung up on is tried again for a moment). The answer."""
    deadline = time.monotonic() + 2.0
    while True:
        ws.cmd(cmd="usb_open", radio="hackrf")
        m = next_json(ws, ("usb_open", "error"), timeout)
        if m["type"] == "usb_open":
            return m
        if m.get("code") != "busy" or time.monotonic() > deadline:
            raise Failed("usb_open was answered %s" % m)
        time.sleep(0.1)


_ids = itertools.count(100)


def ctrl(ws, direction, request, value=0, index=0, length=0, data=b"", timeout=5.0, raw=None):
    """One ctrl and its answer (the id has to come back)."""
    i = next(_ids)
    fields = dict(cmd="ctrl", id=i, dir=direction, request=request, value=value, index=index)
    if direction == "in":
        fields["length"] = length
    else:
        fields["data"] = data.hex()
    fields.update(raw or {})
    ws.cmd(**fields)
    m = next_json(ws, ("ctrl", "error"), timeout)
    if m["type"] == "ctrl":
        check(m["id"] == i, "the answer carries the id (%s, not %s)" % (i, m["id"]))
    return m


def start_rx(ws, rate=RATE, mhz=98, hz=0):
    check(ctrl(ws, "out", 6, data=struct.pack("<II", rate, 1))["status"] == "ok", "SAMPLE_RATE_SET")
    check(ctrl(ws, "out", 16, data=struct.pack("<II", mhz, hz))["status"] == "ok", "SET_FREQ")
    check(ctrl(ws, "out", 1, value=1)["status"] == "ok", "SET_TRANSCEIVER_MODE receive")


def stop_rx(ws):
    check(ctrl(ws, "out", 1, value=0)["status"] == "ok", "SET_TRANSCEIVER_MODE off")


def frames(ws, seconds):
    """The IQ frames (kind 0x02) of the next <seconds>: [(time, IQ)]."""
    out = []
    t0 = time.monotonic()
    while time.monotonic() - t0 < seconds:
        try:
            ev = ws.event(max(0.05, seconds - (time.monotonic() - t0)))
        except TimeoutError:
            break                       # (silence is an answer too)
        if ev[0] == "iq":
            out.append((time.monotonic(), ev[1]))
    return out


def not_busy(ws):
    """Waits until the bridge says the HackRF is free (a client hung up on
    earlier may be still being let go of)."""
    deadline = time.monotonic() + 3
    while True:
        ws.cmd(cmd="usb_list")
        m = next_json(ws, ("usb_list",))
        if not m["devices"][0]["busy"]:
            return
        check(time.monotonic() < deadline, "the HackRF is free again")
        time.sleep(0.1)


# ---------- the tests; each runs over ws and, with TLS, over wss ----------

def t_list(env, scheme):
    a = env.connect(scheme)
    try:
        not_busy(a)
        a.cmd(cmd="usb_list")
        m = next_json(a, ("usb_list",))
        check(len(m["devices"]) == 1, "one HackRF is listed: %s" % m)
        d = m["devices"][0]
        check(d == {"radio": "hackrf", "label": "HackRF One", "serial": SERIAL, "busy": False}, "what it says: %s" % d)
        check(m["portapack_mayhem"] is False, "no PortaPack in Mayhem mode")

        # from then on, whenever it changes (here: somebody has the radio)
        b = env.connect(scheme)
        try:
            take(b)
            m = next_json(a, ("usb_list",))
            check(m["devices"][0]["busy"] is True, "it is busy once somebody has it")
            b.cmd(cmd="usb_close")
            m = next_json(a, ("usb_list",))
            check(m["devices"][0]["busy"] is False, "and free when they let go")
        finally:
            b.close()
    finally:
        a.close()


def t_open(env, scheme):
    ws = env.connect(scheme)
    try:
        m = take(ws)
        check(m == {"type": "usb_open", "vendorId": 0x1d50, "productId": 0x6089, "productName": "HackRF One",
                    "manufacturerName": "Great Scott Gadgets", "serialNumber": SERIAL, "deviceVersion": "1.0.4",
                    "usbVersion": "2.0"}, "what the device is: %s" % m)
        check(open(env.state).read() == "hackrf\n", "the state file says hackrf while it is had")
        ws.cmd(cmd="usb_open", radio="hackrf")
        check(next_json(ws, ("usb_open", "error")) == m, "asked again by the one who has it: the same answer")
        ws.cmd(cmd="usb_open", radio="rtlsdr")
        check(next_json(ws, ("error",))["code"] == "badrequest", "only the HackRF is opened this way")
        ws.cmd(cmd="usb_close")
        ws.cmd(cmd="ping", t=1)
        next_json(ws, ("pong",))
        check(os.path.exists(env.state), "kept open for a page that comes back (the linger)")
        t0 = time.monotonic()
        check(take(ws) == m, "which gets it again")
        check(time.monotonic() - t0 < 1.0, "at once, with no 2 s wait")
    finally:
        ws.close()


def t_reopen(env, scheme):
    """usb_open again from the client that has the radio: the same answer, and
    nothing changes (a stream that runs goes on, its count unbroken)."""
    ws = env.connect(scheme)
    try:
        m = take(ws)
        start_rx(ws)
        before = frames(ws, 0.4)
        check(before, "frames come")
        ws.cmd(cmd="usb_open", radio="hackrf")
        again = next_json(ws, ("usb_open", "error"))
        check(again == m, "the same answer again: %s" % again)
        after = frames(ws, 0.6)
        check(after, "the stream goes on after it")
        last = before[-1][1].seq
        check(after[0][1].seq > last, "and its count is not reset: %d after %d" % (after[0][1].seq, last))
        for (_, a), (_, b) in zip(after, after[1:]):
            check(b.seq == a.seq + 1, "still consecutive: %d then %d" % (a.seq, b.seq))
        # and the bridge still knows it is streaming: the transceiver off stops it
        stop_rx(ws)
        check(not frames(ws, 0.5), "and off stops it, as ever")
        ws.cmd(cmd="usb_close")
        ws.cmd(cmd="ping", t=1)
        next_json(ws, ("pong",))
    finally:
        ws.close()


def t_switch_sim(env, scheme):
    """usb_switch with a HackRF in the list has nothing to switch."""
    ws = env.connect(scheme)
    try:
        ws.cmd(cmd="usb_switch")
        m = next_json(ws, ("usb_switch", "error"))
        check(m == {"type": "usb_switch", "state": "none"}, "a HackRF is plugged in: nothing to switch: %s" % m)
    finally:
        ws.close()


def t_ctrl(env, scheme):
    ws = env.connect(scheme)
    try:
        ws2 = env.connect(scheme)
        try:
            ws2.cmd(cmd="ctrl", id=1, dir="in", request=14, value=0, index=0, length=1)
            check(next_json(ws2, ("error",))["code"] == "badrequest", "ctrl before usb_open is badrequest")
        finally:
            ws2.close()
        take(ws)
        r = ctrl(ws, "in", 14, length=1)
        check(r == {"type": "ctrl", "id": r["id"], "status": "ok", "data": "02"}, "BOARD_ID_READ: %s" % r)
        r = ctrl(ws, "in", 15, length=255)
        check(r["status"] == "ok" and bytes.fromhex(r["data"]) == b"sim", "VERSION_STRING_READ: %s" % r)
        r = ctrl(ws, "in", 18, length=24)
        words = struct.unpack("<6I", bytes.fromhex(r["data"]))
        check(r["status"] == "ok" and "".join("%08x" % w for w in words[2:]) == SERIAL,
              "BOARD_PARTID_SERIALNO_READ: 24 bytes, the serial in them: %s" % r)
        r = ctrl(ws, "in", 45, length=1)
        check(r["status"] == "ok" and r["data"] == "00", "BOARD_REV_READ: %s" % r)
        r = ctrl(ws, "out", 16, data=struct.pack("<II", 98, 0))
        check(r["status"] == "ok" and r["written"] == 8 and "data" not in r, "SET_FREQ: %s" % r)
        r = ctrl(ws, "out", 6, data=struct.pack("<II", RATE, 1))
        check(r["status"] == "ok" and r["written"] == 8, "SAMPLE_RATE_SET: %s" % r)
        r = ctrl(ws, "out", 6, data=struct.pack("<II", RATE, 0))
        check(r["status"] == "stall", "a rate the device cannot make is a stall: %s" % r)
        r = ctrl(ws, "in", 19, index=16, length=1)
        check(r["status"] == "ok" and r["data"] == "01", "SET_LNA_GAIN: the device says it took it: %s" % r)
        r = ctrl(ws, "out", 7, data=b"")
        check(r["status"] == "ok" and r["written"] == 0, "BASEBAND_FILTER_BANDWIDTH_SET (all in the value and index): %s" % r)
        r = ctrl(ws, "out", 6, data=bytes(range(64)))
        check(r["status"] == "refused", "64 bytes of data get past the parser, not the whitelist: %s" % r)
        ws.cmd(cmd="ctrl", id=5, dir="out", request=7, value=0, index=0, data=("00" * 65))
        check(next_json(ws, ("error",))["code"] == "badrequest", "65 bytes do not")
        ws.cmd(cmd="ctrl", id=5, dir="in", request=14, value=70000, index=0, length=1)
        check(next_json(ws, ("error",))["code"] == "badrequest", "nor does a value of 70000")
        ws.cmd(cmd="ctrl", id=5, dir="in", request=14, value=0, index=0, length=257)
        check(next_json(ws, ("error",))["code"] == "badrequest", "nor a length of 257")
        ws.cmd(cmd="ctrl", id=5, dir="sideways", request=14, value=0, index=0)
        check(next_json(ws, ("error",))["code"] == "badrequest", "nor a dir that is neither in nor out")
        # in the order asked, each with its id
        ids = []
        for k in range(5):
            i = next(_ids)
            ids.append(i)
            ws.cmd(cmd="ctrl", id=i, dir="in", request=14, value=0, index=0, length=1)
        got = [next_json(ws, ("ctrl",))["id"] for _ in ids]
        check(got == ids, "answered in order: %s" % got)
        ws.cmd(cmd="usb_close")
        ws.cmd(cmd="ctrl", id=6, dir="in", request=14, value=0, index=0, length=1)
        check(next_json(ws, ("error",))["code"] == "badrequest", "ctrl after usb_close is badrequest")
    finally:
        ws.close()


def t_refused(env, scheme):
    ws = env.connect(scheme)
    try:
        take(ws)
        for what, kw in (("SET_TRANSCEIVER_MODE to transmit (value 2)", dict(request=1, value=2)),
                         ("SET_TRANSCEIVER_MODE value 3", dict(request=1, value=3)),
                         ("request 21 (the transmit gain)", dict(request=21, value=0)),
                         ("SPIFLASH_ERASE", dict(request=10)),
                         ("SPIFLASH_WRITE", dict(request=11)),
                         ("SPIFLASH_READ", dict(request=12)),
                         ("SI5351C_WRITE", dict(request=4)),
                         ("a request nobody has heard of", dict(request=200))):
            r = ctrl(ws, "out", data=b"", **kw)
            check(r["status"] == "refused" and r.get("message"), "%s is refused: %s" % (what, r))
        r = ctrl(ws, "in", 12, length=4)
        check(r["status"] == "refused", "SPIFLASH_READ is refused as a read too: %s" % r)
        # the right requests in the wrong direction, or with the wrong length: never sent
        for what, args, kw in (
                ("BOARD_ID_READ asked for as a write", ("out", 14), dict(data=b"")),
                ("SET_FREQ asked for as a read", ("in", 16), dict(length=8)),
                ("SET_TRANSCEIVER_MODE asked for as a read", ("in", 1), dict(value=1, length=1)),
                ("ANTENNA_ENABLE asked for as a read", ("in", 23), dict(value=1, length=1)),
                ("SET_FREQ with 4 bytes", ("out", 16), dict(data=bytes(4))),
                ("SET_FREQ with 9 bytes", ("out", 16), dict(data=bytes(9))),
                ("SET_FREQ with none", ("out", 16), dict(data=b"")),
                ("SAMPLE_RATE_SET with 16 bytes", ("out", 6), dict(data=bytes(16))),
                ("AMP_ENABLE with a byte of data", ("out", 17), dict(data=b"\x01")),
                ("SET_TRANSCEIVER_MODE with a byte of data", ("out", 1), dict(value=1, data=b"\x01")),
                ("BOARD_ID_READ for 2 bytes", ("in", 14), dict(length=2)),
                ("VERSION_STRING_READ for 256 bytes", ("in", 15), dict(length=256)),
                ("BOARD_PARTID_SERIALNO_READ for 25 bytes", ("in", 18), dict(length=25)),
                ("SET_LNA_GAIN for 2 bytes", ("in", 19), dict(index=16, length=2))):
            r = ctrl(ws, *args, **kw)
            check(r["status"] == "refused", "%s is refused: %s" % (what, r))
        check(not frames(ws, 0.5), "and nothing streams after a refused transmit")
        start_rx(ws)
        check(frames(ws, 0.3), "while receive works")
        stop_rx(ws)
    finally:
        ws.close()


def t_stream(env, scheme):
    ws = env.connect(scheme)
    try:
        take(ws)
        start_rx(ws)
        got = frames(ws, 2.5)
        check(len(got) > 20, "frames come: %d" % len(got))
        first = got[0][1]
        check(first.seq == 0, "the first frame is number 0, not %d" % first.seq)
        for (_, a), (_, b) in zip(got, got[1:]):
            check(b.seq == a.seq + 1 and not b.discont,
                  "sequence numbers are consecutive and unflagged: %d then %d (flags %d)" % (a.seq, b.seq, b.flags))
        for _, f in got:
            check(f.kind == 2 and f.reserved == 0 and len(f.samples) == CHUNK,
                  "each frame is kind 0x02 with a 65536-byte transfer: %d %d %d" % (f.kind, f.reserved, len(f.samples)))
        seconds = got[-1][0] - got[0][0]
        rate = (len(got) - 1) * CHUNK / seconds
        check(3.2e6 < rate < 4.8e6, "2 Msps is about 4 MB/s: %.2f MB/s" % (rate / 1e6))
        # the band is the simulated one: a carrier 100 kHz above each whole MHz
        s = got[len(got) // 2][1].samples
        on, mirror, off = (tone_power(s, RATE, hz) for hz in (100000, -100000, 300000))
        check(on > 100 * mirror and on > 100 * off, "the carrier at 98.1 MHz is +100 kHz from the centre: %.2e %.2e %.2e"
              % (on, mirror, off))

        # tuning moves it
        check(ctrl(ws, "out", 16, data=struct.pack("<II", 98, 50000))["status"] == "ok", "SET_FREQ while receiving")
        later = frames(ws, 0.6)
        check(len(later) > 3, "frames go on after a retune: %d" % len(later))
        late = later[-1][1].samples
        moved, stayed = tone_power(late, RATE, 50000), tone_power(late, RATE, 100000)
        check(moved > 100 * stayed, "tuning 50 kHz up moves the carrier 50 kHz down: %.2e %.2e" % (moved, stayed))

        # off stops it: nothing after the answer
        stop_rx(ws)
        check(not frames(ws, 0.6), "no frames after the transceiver is off")
        start_rx(ws)
        again = frames(ws, 0.5)
        check(again and again[0][1].seq == 0, "receive again starts a new count")
        stop_rx(ws)
    finally:
        ws.close()


def t_slow(env, scheme):
    """A client that does not read loses frames, and is told: the bridge goes
    on, the next frame it gets is flagged, the numbers show the gap."""
    ws = env.connect(scheme, rcvbuf=8192) if scheme == "ws" else env.connect(scheme)
    try:
        take(ws)
        start_rx(ws, rate=4000000)
        time.sleep(2.0)
        got = frames(ws, 1.0)
        check(got, "it still gets frames after not reading")
        gaps = [(a.seq, b.seq, b.discont) for (_, a), (_, b) in zip(got, got[1:]) if b.seq != a.seq + 1]
        check(gaps, "frames were lost while it did not read")
        check(all(d for _, _, d in gaps), "a gap is flagged as a discontinuity: %s" % gaps)
        ws.cmd(cmd="ping", t=9)
        check(next_json(ws, ("pong",))["t"] == 9, "and the socket is fine")
        stop_rx(ws)
    finally:
        ws.close()


def t_busy(env, scheme):
    a = env.connect(scheme)
    b = env.connect(scheme)
    try:
        not_busy(b)
        take(a)
        for radio in ("hackrf", "rtlsdr"):
            b.cmd(cmd="open", radio=radio)
            e = next_json(b, ("error",))
            check(e["code"] == "busy" and "Mayhem Mobile" in e["message"],
                  "Part 1 open of the %s is busy while the pass-through has the HackRF: %s" % (radio, e))
        b.cmd(cmd="usb_open", radio="hackrf")
        check(next_json(b, ("error",))["code"] == "busy", "a second usb_open is busy")
        b.cmd(cmd="usb_list")
        check(next_json(b, ("usb_list",))["devices"][0]["busy"] is True, "and the list says so")
        a.cmd(cmd="usb_close")
        a.cmd(cmd="ping", t=1)
        next_json(a, ("pong",))

        # the other way round: the Listen page has the radio, the pass-through may not
        b.open_radio("rtlsdr", 100000000, 240000)
        a.cmd(cmd="usb_open", radio="hackrf")
        e = next_json(a, ("error", "usb_open"))
        check(e["type"] == "error" and e["code"] == "busy" and "Listen page" in e["message"],
              "usb_open while the Listen page listens is busy: %s" % e)
        b.cmd(cmd="usb_list")
        check(next_json(b, ("usb_list",))["devices"][0]["busy"] is True, "the list says busy for the Listen page too")
        # nobody streaming, the radio only kept open: the pass-through closes it first
        b.cmd(cmd="close")
        b.wait("closed")
        t0 = time.monotonic()
        take(a, timeout=12)
        check(time.monotonic() - t0 > 1.5, "after closing the Listen page's radio, the 2 s before the next open are waited")
        b.cmd(cmd="open", radio="rtlsdr")
        check(next_json(b, ("error",))["code"] == "busy", "and the Listen page is busy in its turn")
        a.cmd(cmd="usb_close")
        a.cmd(cmd="ping", t=2)
        next_json(a, ("pong",))
    finally:
        a.close()
        b.close()


def t_leave(env, scheme):
    """A client that goes without a word lets go of the radio."""
    a = env.connect(scheme)
    take(a)
    start_rx(a)
    frames(a, 0.2)
    a.close()
    b = env.connect(scheme)
    try:
        take(b)
        check(not frames(b, 0.4), "and the next one does not inherit its stream (receive was not carried over)")
    finally:
        b.close()


def t_release(env, scheme):
    if not POSIX:
        return
    ws = env.connect(scheme)
    try:
        take(ws)
        start_rx(ws)
        frames(ws, 0.2)
        t0 = time.monotonic()
        os.kill(env.bridge.proc.pid, signal.SIGUSR1)
        g = next_json(ws, ("usb_gone",))
        check(g["reason"] == "the radio was handed to another job", "usb_gone says why: %s" % g)
        time.sleep(0.2)
        check(not os.path.exists(env.state), "the device is closed at once: the state file is gone")
        ws.cmd(cmd="ctrl", id=1, dir="in", request=14, value=0, index=0, length=1)
        check(next_json(ws, ("error",))["code"] == "badrequest", "the client has no device any more")
        # the job that was handed the radio opens it a moment later: a Mayhem Mobile that
        # is told the radio went must not win it back in between
        ws.cmd(cmd="usb_open", radio="hackrf")
        e = next_json(ws, ("error", "usb_open"))
        check(e["type"] == "error" and e["code"] == "busy" and "handed to another job" in e["message"],
              "usb_open just after SIGUSR1 is busy: %s" % e)
        ws.cmd(cmd="usb_list")
        m = next_json(ws, ("usb_list",))
        check(m["devices"][0]["busy"] is True, "and the list says the HackRF is busy: %s" % m)
        time.sleep(max(0.0, t0 + Env.HANDED_MS / 1000.0 + 0.3 - time.monotonic()))
        take(ws, timeout=12)
        check(time.monotonic() - t0 > 1.8, "and the next usb_open waits the 2 s after the close: %.1f s" % (time.monotonic() - t0))
        ws.cmd(cmd="usb_close")
        ws.cmd(cmd="ping", t=3)
        next_json(ws, ("pong",))
    finally:
        ws.close()


def handshake(host, port, origin):
    return ("GET / HTTP/1.1\r\nHost: %s:%d\r\n%sUpgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
            % (host, port, ("Origin: %s\r\n" % origin) if origin else ""))


def t_origin(env, scheme):
    port = env.port(scheme)
    web = "https://%s:8443"
    domain = "Example.Test"
    with open(os.path.join(env.certdir, "domain"), "w") as f:
        f.write("  %s  \n" % domain)

    def let_in(host, origin_host=None):
        ws = env.connect(scheme, request=handshake(host, port, web % (origin_host or host)))
        ws.close()

    def refused(host, origin_host=None, what=""):
        try:
            env.raw(scheme, request=handshake(host, port, web % (origin_host or host))).close()
        except Refused as r:
            check(r.status == 403, "%s is answered 403, not %d" % (what or host, r.status))
            return
        raise Failed("%s was let in" % (what or host))

    try:
        let_in("mayhem.lan")
        let_in("MAYHEM.LAN")
        let_in("mayhem.example.test")
        let_in("mayhem.EXAMPLE.test")
        refused("evil.example", what="a foreign name")
        refused("mayhem.lan", "evil.example", what="a page of another site, asking for mayhem.lan")
        refused("mayhem.other.test", what="mayhem. and a domain that is not the user's")
        refused("mayhem.example.test.evil.example", what="the user's domain as a prefix of somebody else's")
        refused("example.test", what="the user's domain without mayhem.")
        refused("mayhem", what="mayhem alone")
        refused("xmayhem.lan", what="xmayhem.lan")
        # the domain is read at each handshake
        with open(os.path.join(env.certdir, "domain"), "w") as f:
            f.write("second.test\n")
        let_in("mayhem.second.test")
        refused("mayhem.example.test", what="the old domain, once the file says another")
        os.unlink(os.path.join(env.certdir, "domain"))
        refused("mayhem.second.test", what="a domain that is no longer there")
        let_in("mayhem.lan")
        # no Origin (a script) is fine, as ever
        env.connect(scheme, request=handshake("evil.example", port, None)).close()
    finally:
        try:
            os.unlink(os.path.join(env.certdir, "domain"))
        except OSError:
            pass


# ---------- TLS (wss only) ----------

def t_cipher(env, scheme):
    ws = env.connect("wss")
    try:
        name, version, bits = ws.sock.cipher()
        check(version == "TLSv1.3" and name == "TLS_CHACHA20_POLY1305_SHA256", "TLS 1.3 negotiates ChaCha20-Poly1305: %s %s" % (version, name))
    finally:
        ws.close()
    ws = env.connect("wss", ctx=client_ctx(max_version=ssl.TLSVersion.TLSv1_2))
    try:
        name, version, bits = ws.sock.cipher()
        check(version == "TLSv1.2" and name == "ECDHE-ECDSA-CHACHA20-POLY1305", "TLS 1.2 too: %s %s" % (version, name))
    finally:
        ws.close()
    try:
        env.raw("wss", ctx=client_ctx(max_version=ssl.TLSVersion.TLSv1_2, ciphers="ECDHE-ECDSA-AES128-GCM-SHA256")).close()
    except OSError:
        pass
    else:
        raise Failed("a client that offers AES-GCM only was served")
    # a plain request on the TLS port is not served either
    s = socket.create_connection((env.bridge.host, env.tport), timeout=5)
    try:
        s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        try:
            data = s.recv(100)
        except OSError:
            data = b""
        check(not data.startswith(b"HTTP/1.1"), "plain text on the TLS port gets no HTTP answer")
    finally:
        s.close()
    # and the TLS port speaks Part 1 as well
    ws = env.connect("wss")
    try:
        ws.open_radio("rtlsdr", 100000000, 240000)
        check(ws.iq().count > 0, "Part 1 streams over wss too")
        ws.cmd(cmd="close")
        ws.wait("closed")
    finally:
        ws.close()


def peer_der(env):
    ws = env.connect("wss")
    try:
        return ws.sock.getpeercert(binary_form=True)
    finally:
        ws.close()


def t_certs(env, scheme):
    first = peer_der(env)
    check(first, "a certificate is served")
    time.sleep(1.1)                       # (mtime is looked at)
    gen_cert(env.certdir, "pirate-test-two")
    second = peer_der(env)
    check(second != first, "a pair replaced on disk is served on the next connection")
    time.sleep(1.1)
    with open(os.path.join(env.certdir, "server.crt"), "w") as f:
        f.write("this is not a certificate\n")
    check(peer_der(env) == second, "a pair that does not load is not served: the one before is kept")
    time.sleep(1.1)
    gen_cert(env.certdir, "pirate-test-three")
    third = peer_der(env)
    check(third not in (first, second), "and a good one after it is taken")


def t_nocert(binary):
    """The bridge starts and listens with no certificate; handshakes fail until the pair appears."""
    d = tempfile.mkdtemp(prefix="websdr-usb-")
    port = free_port()
    srv = Bridge(binary, "--tls-port", str(port), "--cert-dir", d)
    try:
        ws = srv.connect()
        ws.wait("hello")
        ws.close()
        saved = tb.socket
        tb.socket = _TLSSocket(client_ctx())
        try:
            try:
                tb.WS(srv.host, port, timeout=3.0)
            except (OSError, Gone):
                pass
            else:
                raise Failed("a TLS client was served with no certificate")
        finally:
            tb.socket = saved
        gen_cert(d)
        tb.socket = _TLSSocket(client_ctx())
        try:
            ws = tb.WS(srv.host, port)
        finally:
            tb.socket = saved
        ws.wait("hello")
        ws.close()
    finally:
        srv.stop()
        shutil.rmtree(d, ignore_errors=True)


def t_tls_taken(binary):
    """A TLS port that cannot be had (somebody else has it) costs the TLS port
    only: the plain one serves, and the bridge says why."""
    d = tempfile.mkdtemp(prefix="websdr-usb-")
    holder = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    holder.bind(("0.0.0.0", 0))
    holder.listen(1)
    taken = holder.getsockname()[1]
    srv = None
    try:
        gen_cert(d)
        srv = Bridge(binary, "--tls-port", str(taken), "--cert-dir", d)
        ws = srv.connect()
        ws.wait("hello")
        ws.cmd(cmd="usb_list")
        m = next_json(ws, ("usb_list",))
        check(len(m["devices"]) == 1, "the plain port serves the pass-through all the same: %s" % m)
        ws.close()
        check(srv.proc.poll() is None, "the bridge is still running")
        check("no TLS" in srv.log_text(), "and its log says there is no TLS: %s" % srv.log_text())
    finally:
        if srv:
            srv.stop()
        holder.close()
        shutil.rmtree(d, ignore_errors=True)


def t_sysfs(binary):
    """The real device's side, as far as no HackRF allows: the listing from a
    made-up sysfs ($PIRATE_SYSFS), a PortaPack in Mayhem mode, and the ask to
    switch it (a `ubus` that only writes down what it was given). Needs a
    binary built with USB=1 that is not --sim (the one with the fake SoapySDR)."""
    root = tempfile.mkdtemp(prefix="websdr-sysfs-")
    devs = os.path.join(root, "bus", "usb", "devices")
    bin_dir = os.path.join(root, "bin")
    ubus_log = os.path.join(root, "ubus.log")
    os.makedirs(devs)
    os.makedirs(bin_dir)
    with open(os.path.join(bin_dir, "ubus"), "w") as f:
        f.write("#!/bin/sh\necho \"$@\" >> '%s'\n" % ubus_log)
    os.chmod(os.path.join(bin_dir, "ubus"), 0o755)

    def device(name, vid, pid, product=None, serial=None):
        d = os.path.join(devs, name)
        os.makedirs(d, exist_ok=True)
        for fn, val in (("idVendor", vid), ("idProduct", pid), ("product", product), ("serial", serial)):
            if val is not None:
                with open(os.path.join(d, fn), "w") as f:
                    f.write(val + "\n")

    device("1-1", "1d50", "6089", "HackRF One", "abc123")
    device("1-1:1.0", "1d50", "6089", "an interface, not a device")
    device("2-1", "046d", "6089", "somebody else's")
    device("usb1", "1d6b", "0002")
    env = dict(os.environ, PIRATE_SYSFS=root, PATH=bin_dir + os.pathsep + os.environ["PATH"])
    srv = Bridge(binary, "--linger", "30", env=env, sim=False)
    try:
        ws = srv.connect()
        ws.wait("hello")
        ws.cmd(cmd="usb_list")
        m = next_json(ws, ("usb_list",))
        check(m["devices"] == [{"radio": "hackrf", "label": "HackRF One", "serial": "abc123", "busy": False}],
              "the HackRF that sysfs shows, and no other: %s" % m)
        check(m["portapack_mayhem"] is False, "no PortaPack yet")
        device("3-1", "1d50", "6018", "PortaPack")
        m = next_json(ws, ("usb_list",), timeout=5)       # the bus is looked at every 2 s
        check(m["portapack_mayhem"] is True, "a PortaPack in Mayhem mode shows: %s" % m)
        shutil.rmtree(os.path.join(devs, "1-1"))
        m = next_json(ws, ("usb_list",), timeout=5)
        check(m["devices"] == [] and m["portapack_mayhem"] is True, "the HackRF is gone from the list: %s" % m)
        # the page's CONNECT: usb_switch asks for the switch (and the list alone never does)
        time.sleep(0.3)
        check(not os.path.exists(ubus_log), "listing a PortaPack in Mayhem mode does not switch it by itself")
        ws.cmd(cmd="usb_switch")
        m = next_json(ws, ("usb_switch", "error"))
        check(m == {"type": "usb_switch", "state": "switching"}, "usb_switch with a PortaPack and no HackRF: %s" % m)
        for _ in range(2):
            ws.cmd(cmd="usb_open", radio="hackrf")
            e = next_json(ws, ("error",))
            check(e["code"] == "switching", "no HackRF but a PortaPack in Mayhem mode: switching (%s)" % e)
        ws.cmd(cmd="usb_switch")
        m = next_json(ws, ("usb_switch", "error"))
        check(m == {"type": "usb_switch", "state": "wait"}, "usb_switch again within 30 s: wait: %s" % m)
        time.sleep(0.3)
        with open(ubus_log) as f:
            check(f.read().split("\n")[:-1] == ["call pirate.portapack hackrf"],
                  "ubus was asked once, with its arguments and no shell, though usb_switch and usb_open came 4 times")
        device("1-1", "1d50", "6089", "HackRF One", "abc123")
        ws.cmd(cmd="usb_switch")
        m = next_json(ws, ("usb_switch", "error"))
        check(m == {"type": "usb_switch", "state": "none"}, "with a HackRF plugged in there is nothing to switch: %s" % m)
        shutil.rmtree(os.path.join(devs, "1-1"))
        shutil.rmtree(os.path.join(devs, "3-1"))
        ws.cmd(cmd="usb_switch")
        m = next_json(ws, ("usb_switch", "error"))
        check(m == {"type": "usb_switch", "state": "none"}, "and none with no PortaPack either: %s" % m)
        ws.cmd(cmd="usb_open", radio="hackrf")
        e = next_json(ws, ("error",))
        check(e["code"] == "nodevice", "nothing plugged in: nodevice (%s)" % e)
        device("1-1", "1d50", "6089", "HackRF One", "abc123")
        ws.cmd(cmd="usb_open", radio="hackrf")
        e = next_json(ws, ("error", "usb_open"), timeout=12)
        check(e["type"] == "error" and e["code"] == "nodevice" and e["message"],
              "sysfs shows one but libusb has none to open (no hardware here): nodevice with a reason (%s)" % e)
        ws.close()
    finally:
        srv.stop()
        shutil.rmtree(root, ignore_errors=True)


def t_tls_option(binary):
    """--tls-port wants a --cert-dir, and a port of its own."""
    for args in (["--tls-port", "8074"], ["--port", "8099", "--tls-port", "8099", "--cert-dir", "/nonexistent"]):
        r = subprocess.run([binary, "--sim"] + args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10)
        check(r.returncode == 2 and b"usage" in r.stdout, "%s gives the usage and status 2, not %d" % (args, r.returncode))


# name, test, needs TLS
OVER_BOTH = [
    ("usb_list", t_list),
    ("usb_open: what the device is, the linger", t_open),
    ("usb_open again from the owner: the same answer, nothing changes", t_reopen),
    ("usb_switch with a HackRF in the list: none", t_switch_sim),
    ("ctrl: the requests that are let through", t_ctrl),
    ("ctrl: transmit, flash and the rest are refused", t_refused),
    ("receive streams at the rate asked for, off stops it", t_stream),
    ("a client that does not read loses frames and is told", t_slow),
    ("one radio at a time, both ways", t_busy),
    ("a client that leaves lets go", t_leave),
    ("SIGUSR1: usb_gone, closed at once, 2 s before the next", t_release),
    ("the Origin check: mayhem.lan and the user's domain", t_origin),
]
TLS_ONLY = [
    ("wss: ChaCha20-Poly1305 only", t_cipher),
    ("wss: a replaced certificate pair is served at once", t_certs),
]
OWN = [
    ("wss: no certificate at start", t_nocert, True),
    ("--tls-port needs --cert-dir", t_tls_option, False),
    ("a TLS port that is taken: the plain port serves", t_tls_taken, False),
]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", required=True, help="the pirate-websdr binary to start (with --sim)")
    ap.add_argument("--tls", action="store_true", help="the binary was built with TLS=1: test wss:// too")
    ap.add_argument("--real-bin", help="a pirate-websdr built with USB=1 that is not --sim (tests/websdr/run.sh makes "
                    "one with the fake SoapySDR): its sysfs listing and the PortaPack switch are tested too")
    ap.add_argument("--only", help="run only the tests whose name contains this")
    args = ap.parse_args()
    binary = os.path.abspath(args.bin)
    if not os.path.exists(binary):
        print("FAIL - websdr usb: no binary at %s" % binary)
        return 1

    tls = args.tls
    if tls and not shutil.which("openssl"):
        print("ok - websdr usb: wss # SKIP (no openssl command to make a certificate with)")
        tls = False

    failed = 0
    ran = 0

    def run(name, fn, *a, srv=None):
        nonlocal failed, ran
        if args.only and args.only not in name:
            return
        ran += 1
        try:
            fn(*a)
            print("ok - websdr usb: " + name)
        except (Failed, Gone, Refused, TimeoutError, OSError, KeyError, IndexError, ValueError, TypeError,
                struct.error, subprocess.SubprocessError, ssl.SSLError) as e:
            failed += 1
            print("FAIL - websdr usb: %s: %s: %s" % (name, type(e).__name__, e))
            shown = srv or Bridge.last
            log = shown.log_text() if shown else ""
            if log:
                print("  the bridge's log, its end:")
                for line in log.splitlines()[-40:]:
                    print("    " + line)
        sys.stdout.flush()

    env = Env(binary, tls)
    try:
        for scheme in ("ws", "wss") if tls else ("ws",):
            for name, fn in OVER_BOTH:
                run("%s (%s)" % (name, scheme), fn, env, scheme, srv=env.bridge)
        if tls:
            for name, fn in TLS_ONLY:
                run(name, fn, env, "wss", srv=env.bridge)
    finally:
        env.stop()
    for name, fn, needs_tls in OWN:
        if needs_tls and not tls:
            if not args.only or args.only in name:
                print("ok - websdr usb: %s # SKIP (built without TLS)" % name)
            continue
        run(name, fn, binary)
    if args.real_bin and POSIX:
        run("the real device's listing from sysfs, and the PortaPack switch", t_sysfs, os.path.abspath(args.real_bin))

    print("%d tests, %d failed" % (ran, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
