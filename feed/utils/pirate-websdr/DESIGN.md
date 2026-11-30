# pirate-websdr: a receiver in the web UI

The Listen page of the web UI is a software-defined radio receiver that runs
in the browser: a spectrum, a waterfall and audio (FM, AM, SSB, CW), from the
HackRF or the RTL-SDR on the router's USB port. This file is the contract
between its three pieces.

## Why it is built this way

The router (GL-AR750S: one MIPS 74Kc core at 775 MHz, no FPU, about 27 MB of
free RAM) cannot do signal processing: an FFT or a filter at 2.4 million
samples a second is far beyond it, which rules out OpenWebRX and its kind.
What it does well is move bytes, as it already does for desktop SDR programs
through the SoapySDR server. So:

- the **bridge** (`pirate-websdr`, C, on the router) only moves the radio's raw
  8-bit IQ samples into a WebSocket and takes tuning commands back. No DSP.
- the **engine** (JavaScript, in a Web Worker in the browser) does all the
  signal processing: FFT for the display, channel filter, demodulation, audio.
- the **page** (JavaScript, main thread) draws and takes the user's input.

```
 HackRF/RTL-SDR --USB--> pirate-websdr ==WebSocket (binary IQ, JSON control)==> engine (worker) --postMessage--> page
                          router, C                                             browser, JS                    browser, JS
```

| Piece | Files | Owner |
|---|---|---|
| bridge | `feed/utils/pirate-websdr/` (`Makefile`, `src/`), tests in `tests/websdr/` | bridge |
| engine | `feed/utils/pirate-radio-ui/files/sdr/dsp.js`, `siggen.js`, `worker.js`; tests and the mock bridge in `tests/sdr/` | engine |
| page | `feed/utils/pirate-radio-ui/files/sdr/receiver.js`, `app.js`, `style.css` | page |

The web UI is served over plain HTTP on the LAN, so the page is **not a secure
context**: no AudioWorklet, no SharedArrayBuffer, no `wss://`. Workers,
`ws://`, typed arrays, `AudioContext` and `AudioBufferSourceNode` all work.

---

## Part 1. The wire protocol (bridge <-> engine), version 1

WebSocket (RFC 6455) over plain TCP. Default port **8073**. Any request path.
No subprotocol, no extensions (the bridge never negotiates permessage-deflate).

### Text frames, client to bridge: commands

One JSON object per frame, **flat** (string, number and boolean values only;
no nesting, no arrays), at most 512 bytes. Unknown keys are ignored.

| `cmd` | Fields | Effect |
|---|---|---|
| `open` | `radio`: `"hackrf"` or `"rtlsdr"`; optional `freq` (Hz), `rate` (Hz, one of that radio's: see *Sample rates*) | Open that radio (or join it if somebody is listening to it already) and start sending IQ frames to this client. Answer: `info`, then `status`, then frames. `freq` and `rate` are for the client who has the radio to itself; a joiner takes it as it is. A `freq` outside what the radio tunes becomes the nearest it has. |
| `freq` | `hz` | Tune the centre frequency. |
| `rate` | `hz` | Change the sample rate; must be one of `rates` in `info`. |
| `gain` | `name`, `value` | Set one gain element (dB), clamped to its range. |
| `close` | | Stop the frames to this client. The socket stays open. |
| `ping` | `t` (number) | Answered with `pong` carrying the same `t`. |

`freq`, `rate` and `gain` need the client to have a radio open (else `error`
`badrequest`). Every streaming client may tune: the radio is shared, and
everybody gets the resulting `status`.

One radio at a time: `open` for the other radio is `busy` while anybody else
listens to the first; with nobody else on it, the first is let go and the one
asked for is opened. A radio the bridge is only keeping open for a while
after its last listener (see Part 3) is nobody's: `hello` says `"open":null`,
and the next `open` sets its `freq` and `rate`.

### Text frames, bridge to client

JSON objects (these may nest).

```json
{"type":"hello","proto":1,"server":"pirate-websdr 0.1.1","sim":false,"open":null}
```
Sent once, right after the handshake. `open` is the radio this bridge has open
now (`"hackrf"`, `"rtlsdr"`) or `null`. `sim` is true when the bridge runs with
`--sim` (a simulated radio stands in for both kinds).

```json
{"type":"info","radio":"hackrf","label":"HackRF One","freq":98000000,"rate":2400000,
 "frame":48000,"rates":[2400000,4800000,9600000],"range":[1000000,7250000000],
 "gains":[{"name":"LNA","min":0,"max":40,"step":8,"value":24},
          {"name":"AMP","min":0,"max":14,"step":14,"value":0},
          {"name":"VGA","min":0,"max":62,"step":2,"value":20}]}
```
What the radio is. Sent to a client when it opens or joins, and to every
streaming client when the sample rate changes (`frame` changes with it).
`frame` is the number of IQ samples in each binary frame. `range` is the
tunable range in Hz, as the radio's driver has it (never below 1 MHz). The
gains are the radio's own stages, in its driver's order. `step` 0 means
continuous; a stage whose `step` is its whole range is a switch.

```json
{"type":"status","freq":98000000,"rate":2400000,"gains":{"LNA":24,"VGA":20,"AMP":0},
 "clients":1,"dropped":0,"overflows":0}
```
The radio's settings now. Sent to every streaming client after any change of
`freq`, `rate` or a gain, and about once a second. `clients`: streaming
clients. `dropped`: IQ frames not sent to *this* client since it opened
(it was too slow). `overflows`: times the radio's own buffer overflowed since
the device was opened.

**Ordering rule.** A `status` that carries a new `freq` or `rate` is written
to a client *before* the first IQ frame captured after the change, and that
frame has the discontinuity flag set. So: every IQ frame is at the settings of
the latest `info`/`status` before it.

```json
{"type":"error","code":"busy","message":"the RTL-SDR is in use here: one radio at a time"}
```
A command failed. Codes: `badrequest` (malformed, unknown, not allowed now,
or a rate the radio does not offer), `nodevice` (that radio is not there, or
would not open: `message` carries SoapySDR's reason), `busy` (somebody else
is listening to the other radio), `failed` (the radio refused a setting, or
the frequency is outside what it tunes). An `error` does not change whether
frames flow. (Too many clients is not an `error`: the handshake itself is
answered 503.)

```json
{"type":"closed","reason":"the radio was handed to another job"}
```
Frames to this client have stopped: it asked (`close`), the radio failed, or
the radio was taken away (SIGUSR1). The socket stays open; the client may
`open` again.

```json
{"type":"pong","t":1234}
```

### Binary frames, bridge to client: IQ

```
byte 0      0x01          frame kind: IQ, interleaved signed 8-bit
byte 1      flags         bit 0 (0x01): discontinuity - frames were dropped
                          before this one, or the tuning or rate changed
bytes 2-3   0             reserved
bytes 4-7   sequence      unsigned 32-bit, little-endian; +1 for every frame the
                          radio produced (a gap = frames this client missed)
bytes 8...  samples       I0 Q0 I1 Q1 ... as int8; count = (length - 8) / 2
```
Each frame holds `frame` samples (from `info`): about 20 ms of signal, at most
48000 samples. `frame = min(rate / 50, 48000)`.

Clients send no binary frames (the bridge closes the socket with 1003).

### Sample rates

All offered rates are multiples of 240000, so the engine comes down by whole
numbers to 240 kHz (where wide FM is demodulated) and to 48 kHz audio:

- HackRF: 2400000, 4800000, 9600000
- RTL-SDR: 240000, 960000, 1200000, 1920000, 2400000

Network cost is 2 bytes a sample: 2.4 Msps is 4.8 MB/s.

---

## Part 2. The engine's messages (engine <-> page)

The page starts the engine with `new Worker("sdr/worker.js?v=<ui-version>")`
and talks to it with `postMessage`. The engine owns the WebSocket: IQ never
touches the main thread.

### Page to engine

```js
{ type: "start",
  url: "ws://10.69.4.20:8073/",   // ignored when demo
  radio: "hackrf",                 // "hackrf" | "rtlsdr"
  demo: false,                     // true: no socket, a simulated band (siggen.js)
  settings: { ... } }              // any of the "set" keys below; missing ones take defaults
{ type: "stop" }                   // close the radio and the socket; the worker stays alive, may start again
{ type: "set", ...settings }       // change any subset, at any time (before start too)
```

Settings:

| Key | Meaning | Default |
|---|---|---|
| `center` | radio centre frequency, Hz | 98000000 |
| `rate` | sample rate, Hz (one of the radio's `rates`) | 2400000 |
| `gains` | `{ name: dB, ... }`, any subset of the radio's gain elements | radio's own |
| `vfo` | the frequency being listened to, Hz (absolute) | `center + rate / 8` |
| `mode` | `"wfm"`, `"nfm"`, `"am"`, `"usb"`, `"lsb"`, `"cw"` | `"wfm"` |
| `bw` | channel bandwidth, Hz (whole channel, both sides for wfm/nfm/am; the sideband's width for usb/lsb/cw). For wfm the filter is flat across it; for the others it is the width at -6 dB, so that the next channel is 50 dB down | per mode: 180000, 12500, 8000, 2700, 2700, 500 |
| `squelch` | open above this channel level in dBFS; `null` = always open | `null` |
| `agc` | audio AGC for am/usb/lsb/cw | `true` |
| `deemph` | FM de-emphasis, microseconds: 75, 50 or 0 (wfm only) | 75 |
| `cwPitch` | CW tone, Hz | 700 |
| `audio` | `false`: skip demodulation entirely (display only, saves CPU) | `true` |
| `fftSize` | power of two, 1024 to 32768 | 4096 |
| `fps` | spectrum lines a second, 5 to 40 | 20 |

`center`, `rate` and `gains` go to the radio (the bridge); the engine applies
the rest itself. When `|vfo - center| + bw/2 > rate/2` the channel is outside
what the radio sees: the engine sends no audio and says so in `meter.outside`
(moving `center` is the page's job). A `mode` without a `bw` takes that mode's
default width. A setting that cannot be (a rate the radio has not, a gain
stage it has not) is answered with an `error` and left out.

### Engine to page

```js
{ type: "conn", state: "connecting" | "open" | "streaming" | "closed" | "error", message: "..." }
```
`open`: socket up, radio not yet. `streaming`: IQ is flowing. `closed`: stopped
on purpose or by the bridge (`message` says why). `error`: could not connect,
the radio would not open (`message`; `code` when the bridge gave one), or the
engine itself failed.
The engine does **not** reconnect by itself: opening and closing the radio
quickly, over and over, upsets the HackRF. The page offers a Retry.

```js
{ type: "info", radio, label, center, rate, rates: [...], range: [lo, hi],
  gains: [{ name, min, max, step, value }, ...], sim: false }
```
After the radio opens, and again whenever the bridge reports a change of
centre, rate or gains (other clients can tune it too).

```js
{ type: "fft", bins: Float32Array, center: Hz, rate: Hz }
```
One spectrum line, `fps` times a second. `bins.length == fftSize`; `bins[i]`
is the power in dBFS (0 dBFS = a full-scale sine) at
`center - rate/2 + i * rate/fftSize` (so already "fftshifted": lowest
frequency first). Each line is the average (in power) of up to eight FFTs
taken since the last one; lines come `fps` times a second of signal, counted
in samples. The window is a Blackman-Harris: noise reads 3 dB higher in a
bin than its share of the band. The buffer is transferred.

```js
{ type: "audio", samples: Float32Array, rate: 48000 }
```
Mono audio, -1..1, in pieces of 40 ms, transferred. Nothing is sent while
the squelch is closed, the channel is outside, or `audio` is false. After a
retune, a change of rate, mode or width, or lost frames, it starts again
with a short silence and a fade-in, not a click.

```js
{ type: "meter", level: -42.5, squelched: false, outside: false,
  dropped: 0, load: 0.12, clients: 1, overflows: 0 }
```
About 5 a second. `level`: power in the channel filter's passband, dBFS.
`dropped`: IQ frames lost since start: on the way (sequence gaps), or let go
by the engine itself when it fell behind (it would rather skip than be heard
late). `load`: time the DSP took / time the samples span (above ~0.9 it
cannot keep up).

The squelch is the page's to set: the engine only compares. The page sets it
by itself (unless told a level by hand) a little above the noise the channel
would hold with no signal in it, which it works out from the spectrum lines,
taken as power: the noise in a bin beside the channel (or the whole line's,
where that is less), less the window's 3 dB, times the bins the channel is
wide. A line that comes after the radio has moved can still hold what was
heard before. The first two or three do, because the engine marks a line
with the centre it was told of and the samples on their way were taken at
the old one. On the HackRF a line here and there does again for most of a
second: SoapyHackRF takes its next buffer to fill from where its reader is
and how many it holds, and counts the one being read twice while it is
being read; filled then, a buffer lands one place on, and the place skipped
is read later with what it held 15 buffers before (0.8 s, at 2.4 MHz). That
happens when the bridge reads late, as it does while it moves the radio.
The page does not ease the first three lines after a move into what it
measures on, and begins its long average a second after. (The bridge could
keep the driver from it by reading whole buffers, so that none is ever left
half read between two calls. It does not yet.)

```js
{ type: "error", message: "..." }   // a bad setting, or something unexpected; the stream goes on
```

---

## Part 3. The bridge

`pirate-websdr [--port 8073] [--bind ADDR] [--state-file PATH] [--sim] [--linger SEC] [--max-clients N] [--any-origin] [--verbose]`

- One process, one thread, `poll()`. No dependencies but libc and SoapySDR
  (its C API: `SoapySDR/Device.h`, `SoapySDR/Formats.h`; SoapySDR 0.8 API as
  in the feed's 0.9.0). The WebSocket side (handshake, SHA-1, base64, framing)
  is its own code. `SOAPY=0` builds it without SoapySDR (simulated radio only),
  for tests on any machine.
- Listens on all addresses (IPv6 dual-stack, falling back to IPv4), as the
  other SDR servers do; the firewall keeps the WAN out.
- **Origin check**: a browser says which page asks (`Origin`), and only the
  router's own pages may. A handshake with an `Origin` whose host is not the
  request's `Host` host (ports ignored) is refused with 403; so is one where
  the two agree but the host is a name that is not the router's (somebody
  else's DNS pointed at it: DNS rebinding) — the host has to be an address,
  `localhost`, or the router's host name, alone or with `.local` or `.lan`.
  No `Origin` (a script, a test) is fine: that is not a browser being used
  by a page. `--any-origin` switches the check off. A request that is not a
  WebSocket upgrade gets a short plain-text 426 saying what this port is.
- At most `--max-clients` (4) sockets; one more gets `503`.
- **One radio at a time.** `open` maps `hackrf` to `driver=hackrf`, `rtlsdr`
  to `driver=rtlsdr`. Stream format CS8 (native on both). Defaults on open:
  2.4 Msps, 98 MHz, automatic gain off; HackRF LNA 24, VGA 20, AMP 0; any other
  element at 60 % of its range.
- **Gentle on the radio** (a HackRF/PortaPack opened and closed in quick
  succession can drop off USB until it is replugged):
  - after the last streaming client leaves, the stream is stopped and the
    device kept open for `--linger` seconds (5) before it is closed, so a page
    reload reuses it;
  - at least 2 s between closing a device and opening one, and half a second
    between stopping its stream and starting one again;
  - `deactivateStream`, `closeStream`, `unmake`, in that order, always:
    on `SIGTERM`/`SIGINT` too.
- **A stream is started once.** Stopping it closes it (`deactivateStream`,
  `closeStream`); the next start, and a change of sample rate, make a new one
  (`setupStream`, `activateStream`) on the device, which stays open. A
  driver's stream need not survive a stop and a start: SoapyHackRF's keeps
  the buffer it had half handed out and from the next start counts its ring
  of buffers one too few (below zero, in an unsigned count, when none has
  arrived yet). Its reads then never wait for the radio again: they return
  old samples over and over, as fast as they are asked for.
- **SIGUSR1**: let go of the radio now (another job wants it): every streaming
  client gets `closed`, the device is closed at once (no linger).
- `--state-file PATH`: while a device is open the file holds its radio kind
  (`hackrf` or `rtlsdr`) and a newline; it is removed when the device closes
  and on exit.
- **A slow client never delays the others, or the radio.** Sockets are
  non-blocking. Each client has room for one frame being sent, plus the
  kernel's socket buffer (kept to roughly 150 ms of stream). A new frame for a
  client still sending the last one is dropped for that client: counted, and
  its next frame flagged as a discontinuity. Text messages queue in order and
  are never dropped; a client that lets that queue fill, or takes nothing for
  10 s, is hung up on.
- The HackRF hands its samples over 262144 bytes at a time, so at 2.4 Msps
  frames reach a client in bursts every 55 ms: whoever plays the sound keeps
  that much, and some, in hand. The RTL-SDR's buffers are asked for at 20 ms.
- **Watchdog**: no samples for 3 s while streaming: the device is closed and
  the clients told (`closed`, "the radio stopped answering"). It is not
  reopened until a client asks.
- `--sim`: no SoapySDR device is touched. Both radio kinds open a simulated
  radio that produces, in real time, noise and a few steady signals at fixed
  absolute frequencies (so tuning moves them): in every megahertz a carrier,
  a tone on wide FM, one on AM and one on narrow FM. Cheap enough to run on
  the router itself (integer NCOs, a sine table).
- Logs to stderr (procd sends it to the system log): clients coming and going,
  the device opening and closing, errors.

---

## Part 4. The engine

- `dsp.js`: the signal processing, with no I/O: loads with `importScripts` in
  the worker (one global, `PirateDSP`) and with `require` in Node (tests).
- `siggen.js`: a simulated band (stations at fixed absolute frequencies: FM
  broadcast, airband AM, narrow FM, SSB, a carrier), for the UI's demo mode
  and for tests; same loading as `dsp.js` (global `PirateSigGen`).
- `worker.js`: the engine: the WebSocket client for Part 1, the pipeline,
  the demo source, the messages of Part 2.
- No dependencies, no build step, plain script files a browser loads as they
  are. Fast paths are typed-array loops, written for the JIT: mixed down at
  the radio's rate, then brought down in stages of 2 and 5 (the sharp filter
  last, at the low rate) to 240 kHz for wide FM, 48 kHz for narrow FM and AM,
  12 kHz for sideband and Morse. A 2.4 Msps stream with wide FM audio takes
  about a twelfth of one desktop core, 9.6 Msps under a fifth
  (`node tests/sdr/bench.js`).

## Part 5. Mayhem Mobile on the router's radio: USB pass-through over wss

Mayhem Mobile (a copy of it is served from the microSD card on port 8443;
see `pirate-mayhem`) drives a HackRF over WebUSB with its own driver. In the
router's copy the radio is the router's: a stand-in for WebUSB (Part 6)
hands each USB request the app's HackRF driver makes to this bridge, which
makes it on the HackRF plugged into the router, and sends the HackRF's
sample stream back. The app's driver runs unchanged; nothing in it knows the
radio is not on its own USB port.

```
 app's HackRF driver --WebUSB calls--> mayhem-usb.js ==wss (JSON + binary)==> pirate-websdr --libusb--> HackRF
 browser, the app's JS                 browser, ours                            router, C
```

**Receive only.** Transmitting, and anything that writes the radio's
firmware or its flash, is refused here (the list of requests below), whatever
the page asks. The pass-through is as open as the Listen page: no password,
the router's network only, the Origin check of Part 3.

### Encrypted WebSocket (wss)

The app is an HTTPS page (port 8443), and a browser will not open a plain
`ws://` socket from one. So:

- `--tls-port N` (the `websdr` job passes 8074) listens for WebSockets over
  TLS, beside the plain port. Both ports speak everything in Parts 1 and 5.
- `--cert-dir DIR` (the job passes `/etc/pirate-cert`, `pirate-cert`'s
  directory): `server.crt` and `server.key` (PEM; the key EC P-256 or RSA)
  are the certificate and key; `domain`, if there, is the user's domain (see
  the Origin check). The pair is loaded again when either file's mtime or
  size has changed, looked at as each TLS connection comes in; a pair that
  does not load is logged and the one before kept.
- OpenSSL (libssl). TLS 1.2 and 1.3, ChaCha20-Poly1305 only:
  `TLS_CHACHA20_POLY1305_SHA256`; `ECDHE-ECDSA-CHACHA20-POLY1305`,
  `ECDHE-RSA-CHACHA20-POLY1305`. The router has no AES hardware: measured on
  it, OpenSSL's ChaCha20-Poly1305 does 22 MB/s and AES-128-GCM 8 MB/s, and a
  HackRF at 2 Msps is 4 MB/s.
- Non-blocking throughout: the TLS handshake is driven by `poll()` like the
  rest (`SSL_ERROR_WANT_READ`/`WANT_WRITE`); a client that has not finished
  it in 10 s is dropped. `SSL_MODE_ENABLE_PARTIAL_WRITE` and
  `SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER`; a write that returned `WANT_*` is
  retried with the same bytes. A TLS client counts against `--max-clients`
  like any other.
- **Origin check** (Part 3), widened: the host may also be `mayhem.lan`, or
  `mayhem.` followed by the contents of `<cert-dir>/domain` (read at each
  handshake, whitespace trimmed). These are the names Mayhem Mobile's copy is
  opened at. The Origin's host must still be the request's Host's host.
- A TLS port that cannot be had costs the TLS port only: if OpenSSL is not
  built in (`make TLS=0`), the TLS library cannot start, or the port cannot be
  bound (somebody else has it), the bridge logs "no TLS: ..." and goes on
  with the plain port, so the Listen page does not depend on it. (A
  `--tls-port` with no `--cert-dir`, or the same as `--port`, is still a
  usage error.)

### Commands, client to bridge (text frames, flat JSON as in Part 1)

| `cmd` | Fields | Effect |
|---|---|---|
| `usb_list` | | Answered with `usb_list`; from then on this client also gets `usb_list` whenever it changes. |
| `usb_open` | `radio`: `"hackrf"` or `"rtlsdr"` | Take that radio, for this client alone. Answered `usb_open` (what the device is) or `error` (`busy`, `nodevice`, `switching`). May be answered after a wait (the gentle rules below): the client waits up to 10 s. From the client that has the device already: the same `usb_open` again, and nothing changes (a stream that runs goes on). |
| `usb_switch` | | The page's CONNECT was tapped and the list shows no HackRF: if a PortaPack in Mayhem mode is plugged in and no HackRF is, ask it to switch to HackRF mode (as `usb_open`'s `switching` does, at most once every 30 s). Answered `usb_switch` with `state`: `"switching"` (it was asked now), `"wait"` (asked less than 30 s ago, or that `ubus` still runs), or `"none"` (nothing to switch). Nothing else asks for a switch but this and `usb_open`; a list never does. |
| `ctrl` | `id` (number, the client's), `dir` (`"in"` or `"out"`), `request`, `value`, `index` (0-65535 each); `length` (`in`: 0-256); `data` (`out`: hex, at most 64 bytes, may be empty) | One USB control transfer, type vendor, recipient device, on the device this client has open. Answered with `ctrl` and the same `id`, in the order asked. |
| `bulk` | `on`: `true` or `false` | Start, or stop, reading the device's bulk IN (below). For a device whose stream has no start of its own among the requests let through: the RTL-SDR. A HackRF's stream follows its `SET_TRANSCEIVER_MODE`, and `bulk` is ignored for it. |
| `usb_close` | | Let go of the radio (a HackRF is left with its transceiver off and antenna power off, an RTL-SDR with its bias tee off). |

`ctrl` before a `usb_open` succeeded, or after the device went: `error`
`badrequest`.

**The requests let through** (libhackrf's numbering; type vendor, recipient
device), each in one direction and with the length the app's driver
(`hackrf.ts`) sends while receiving, and nothing else:

- `in`, with `length` at most: 14 `BOARD_ID_READ` (1); 15
  `VERSION_STRING_READ` (255); 18 `BOARD_PARTID_SERIALNO_READ` (24); 19
  `SET_LNA_GAIN` (1); 20 `SET_VGA_GAIN` (1); 45 `BOARD_REV_READ` (1).
- `out`, with `data` exactly this long: 6 `SAMPLE_RATE_SET` (8 bytes); 16
  `SET_FREQ` (8 bytes); and with no data: 1 `SET_TRANSCEIVER_MODE`, with
  `value` 0 (off) or 1 (receive) only; 7 `BASEBAND_FILTER_BANDWIDTH_SET`; 17
  `AMP_ENABLE`; 23 `ANTENNA_ENABLE`; 29 `SET_HW_SYNC_MODE`.

Anything else (a request in the other direction or of another length;
transmit, transmit gain (21, which the app sends only to transmit), SPI
flash, CPLD, reset, sweep, ...) is not sent to the device: `ctrl` with
`status` `"refused"`.

**For an RTL-SDR** (RTL2832U; the app's driver is `rtlsdr.ts`, a port of
librtlsdr): request 0 only, both directions, the register block or the
demodulator page in `index`, the register (or the I2C address) in `value`:

- `in`: `index` 0x0000-0x000f (a demodulator page; `value` is the register
  times 256 plus 0x20), 0x0100 (the USB block) or 0x0200 (the system block:
  the GPIO pins among it), `length` 1 or 2, `value` one of the registers
  below; 0x0600 (a read on the I2C bus), with `value` 0x34 or 0x74 (the
  tuner: R820T/R820T2, or the R828D of the RTL-SDR Blog V4), `length` 1 to 32.
- `out`: `index` 0x0010-0x001f (a demodulator page), 0x0110 (USB block) or
  0x0210 (system block), `data` 1 or 2 bytes, `value` one of the registers
  below; 0x0610 (a write on the I2C bus), with `value` 0x34 or 0x74, `data`
  1 to 8 bytes.

The registers of the USB block (`value`) are 0x2000 (`USB_SYSCTL`), 0x2148
(`USB_EPA_CTL`) and 0x2158 (`USB_EPA_MAXPKT`); of the system block, 0x3000
(`DEMOD_CTL`), 0x3001, 0x3003 and 0x3004 (the GPIO pins: `GPO`, `GPOE`,
`GPD`: the bias tee on GPIO 0, the Blog V4's band switch on GPIO 5) and 0x300b
(`DEMOD_CTL_1`): what `rtlsdr.ts` writes and reads in those two blocks, and
nothing else (it sends no others, direct sampling included).

Anything else is refused: above all the I2C bus's other addresses, where the
dongle's EEPROM (0xA0: its USB ids and strings, kept across power) lives, the
tuner, ROM and IR blocks (3, 4, 5), and any other register of the USB and
system blocks. Nothing the app's driver may write outlives the dongle being
unplugged.

### Bulk IN: the sample stream

After a `SET_TRANSCEIVER_MODE` receive that the device took, the bridge reads
the HackRF's bulk IN endpoint (0x81) without pause (libusb asynchronous
transfers: 8 of 65536 bytes in flight, as many as there were before being
resubmitted as each completes) and sends each completed transfer to the
client as one binary frame:

```
byte 0      0x02          frame kind: USB bulk IN (the bytes as the device gave them)
byte 1      flags         bit 0 (0x01): bytes were lost before this frame
                          (this client was too slow, or a transfer failed)
bytes 2-3   0             reserved
bytes 4-7   sequence      unsigned 32-bit, little-endian; +1 for every transfer
                          completed with data since streaming started
bytes 8...  the transfer's bytes (for a HackRF: I0 Q0 I1 Q1 ... as int8)
```

A transceiver-off request stops it (transfers cancelled after the request
went through). An RTL-SDR's bulk IN is read from a `bulk` on until a `bulk`
off or the close, and its bytes go out as the dongle gives them (offset
binary, 0x80 is zero: the app's driver turns them into signed samples). The
app resets the dongle's FIFO when it changes the sample rate (`USB_EPA_CTL`,
0x2148 in the USB block, written 0x1002 then 0x0000), and transfers in flight
would fail then, so the bridge stops its own stream around the reset: on the
write of 0x1002, a bulk stream that runs is stopped (its transfers cancelled
and waited for) before the write goes out; on the write of 0x0000 the write
is made, the endpoint's halt cleared (`libusb_clear_halt`, 0x81), and the
stream, if it was on before the reset, started again (the sequence numbers go
on; what had completed before the reset is not sent). No transfer is made to
fail by it, so a transfer that fails is counted against the radio as ever. A
`bulk` off between the two writes keeps it off. A slow client loses frames as in Part 3 (one in hand plus
about 150 ms of socket buffer): counted, the next one flagged. Zero-length
transfers are resubmitted and not sent.

### Messages, bridge to client

```json
{"type":"usb_list","devices":[{"radio":"hackrf","label":"HackRF One","serial":"0000000000000000a06063c8234e925f","busy":false}],"portapack_mayhem":false}
```
The radios the pass-through can open on the router's USB: a HackRF (USB
1d50:6089, 1d50:604b or 1d50:cc15) and an RTL-SDR (0bda:2832, 0bda:2838,
0ccd:00a9, 0ccd:00b3, 1554:5020, 185b:0620, 185b:0650, 1f4d:b803,
1f4d:c803: the ids the app's driver knows), at most one of each (the first
found); each entry also carries `vendorId` and `productId`, and
`"radio":"rtlsdr"` for an RTL-SDR. If Mayhem Mobile is set to one radio
(below), only that one is listed, and the list says which in
`"mayhem_radio":"hackrf"` (or `"rtlsdr"`; `null` when it may have either). Read from sysfs (`/sys/bus/usb/devices`, or
`$PIRATE_SYSFS/bus/usb/devices`), never by opening a device, every 2 s while
any client has asked for the list. `label`: the device's USB product string,
or "HackRF" / "RTL-SDR". `busy`: the bridge has the radio for someone else (any client
streaming it, through Part 1 or here), or SIGUSR1 handed it to a job less
than 15 s ago. `portapack_mayhem`: a PortaPack in Mayhem mode (1d50:6018) is
plugged in.

```json
{"type":"usb_switch","state":"switching"}
```
The answer to `usb_switch`: `state` is `"switching"`, `"wait"` or `"none"`.

```json
{"type":"usb_open","vendorId":7504,"productId":24713,"productName":"HackRF One","manufacturerName":"Great Scott Gadgets","serialNumber":"0000000000000000a06063c8234e925f","deviceVersion":"1.0.4","usbVersion":"2.0"}
```
From the device descriptor and its strings (a string the device does not
have is `""`).

```json
{"type":"ctrl","id":7,"status":"ok","data":"02"}
{"type":"ctrl","id":8,"status":"ok","written":8}
{"type":"ctrl","id":9,"status":"refused","message":"not let through: transmitting, and writing the radio's firmware, are off here"}
```
`status`: `"ok"`, `"stall"` (the device stalled the request), `"refused"`
(not let through, never sent), or `"error"` (`message`: libusb's reason).
`data` (hex, `in` only) and `written` (`out` only) on `"ok"`.

```json
{"type":"usb_gone","reason":"the radio was handed to another job"}
```
The device this client had is gone: unplugged, taken for a job (SIGUSR1),
or the watchdog (receiving, and no transfer completed for 3 s: "the radio
stopped answering"), or, when the setting (`--usb-radio-file`, "Which radio
Mayhem Mobile gets") is read at a scan and now names the other radio: "Mayhem
Mobile is set to the other radio". It is ended as any drop is (the radio made
safe and closed at once, the 2 s before the next open, the client waiting for
it turned away). The client has no device after this. (The device is
still in the `usb_list` after a `usb_gone`: it was not unplugged. A client
must not take it back at once, see "The radio, shared".)

Errors for `usb_open`: `nodevice` also when Mayhem Mobile is set to the
other radio ("Mayhem Mobile is set to use the RTL-SDR: change it on the
Receivers page"). `busy` (the bridge has the radio for somebody else:
the Listen page, another Mayhem Mobile, or the job SIGUSR1 handed it to, for
15 s: "the radio was handed to another job"; the message says which),
`nodevice` (no HackRF; or it would not open or be claimed, libusb's reason in
the message: a job such as ADS-B may have it), `switching` (no HackRF, but a
PortaPack in Mayhem mode: the bridge has asked it to switch to HackRF mode
with `ubus call pirate.portapack hackrf`, run without a shell, at most once
every 30 s; the `usb_list` that shows the HackRF says when it is back).

### The radio, shared

- One radio at a time, as in Part 1, and the pass-through counts: while it
  has the HackRF, the state file says `hackrf`, a Part 1 `open` (of either
  radio) is `busy` ("Mayhem Mobile has the HackRF"), and SIGUSR1 ends it
  (`usb_gone`, device closed at once). After a SIGUSR1 the HackRF is the
  job's for 15 s: a `usb_open` is `busy` ("the radio was handed to another
  job"), and `usb_list` shows it `busy` (the job opens it 2 s after the
  close, and a client that won it back in between would take it from the
  job; the same loop after the watchdog dropped a client). A `usb_open` while Part 1 clients
  stream either radio is `busy` ("the Listen page has the HackRF"/"... the
  RTL-SDR"): who has the radio keeps it.
- The SoapySDR device and the pass-through never hold the HackRF at once. A
  `usb_open` while the SoapySDR device is only lingering (nobody streaming)
  closes it first.
- A freshly opened HackRF (not one kept open for a page that comes back) is
  sent transceiver off and antenna power off before anything is handed to
  a client, so that a crash, a kill or a wedge never leaves DC on the antenna
  port. An RTL-SDR likewise gets its bias tee off (GPIO 0, as librtlsdr's
  `rtlsdr_set_bias_tee(0)`) when it is opened fresh and when a client lets
  go of it: the bit in `GPO` is cleared first, then the pin is made an output
  (`GPD` bit cleared, `GPOE` bit set), then the `GPO` bit is cleared again, so
  that a bit latched high is never driven for an instant.
- The RTL-SDR and the HackRF follow the same rules: one radio at a time,
  whichever it is (the state file says which), who has it keeps it, SIGUSR1
  and its 15 s, the 2 s and the linger. A kernel driver bound to the dongle
  (dvb_usb_rtl28xxu, if a firmware has it) is detached for the session
  (`libusb_set_auto_detach_kernel_driver`).
- The `ubus` that switches a PortaPack is started with `fork` and `execvp`,
  with every descriptor from 3 up closed in the child (the sockets and
  libusb's are not its), and reaped by the loop.
- **Gentle on the radio**, as in Part 3: at least 2 s between closing the
  HackRF (by either way) and opening it again, the `usb_open` answered once
  it has opened. After `usb_close`, or the client leaving, the bridge turns
  the transceiver off and the antenna power off (always, whatever the client
  did), releases interface 0, and keeps the device open `--linger` seconds
  for a page that comes back (a `usb_open` then reuses it at once).
- libusb in the `poll()` loop: its file descriptors (`libusb_get_pollfds`,
  and the added/removed notifiers) are polled with the sockets, and
  `libusb_handle_events_timeout_completed` with a zero timeout runs when
  they are ready. Control transfers are synchronous with a 1000 ms timeout;
  bulk callbacks may run inside them and only queue frames. Each bulk
  transfer is tagged with the stream it was made for: stopping the stream
  cancels them and handles events for up to 1 s until they have come back;
  one that has not is never reused, and is freed by its own callback when it
  does come, without being counted into a later stream.
- `--sim`: a simulated HackRF stands in for the pass-through too (no libusb,
  no sysfs): `usb_list` always shows one (`"label":"HackRF One"`, serial
  `"0000000000000000000000000000510a"`); its control requests answer as a
  HackRF One would (board id 2, version `"sim"`, revision 0, part id and
  serial as 24 bytes) and keep the frequency, rate and gains they set; in
  receive it streams int8 IQ at the rate set (`SAMPLE_RATE_SET`: frequency
  over divider), in 65536-byte frames, in real time, from the same simulated
  band as Part 3's `--sim` (so tuning moves the stations).
- `--sim` has a simulated RTL-SDR as well (`"label":"RTL-SDR (sim)"`, USB
  0bda:2838, serial `"00000510"`): it answers the I2C read at 0x34 as an
  R820T does (register 0 is 0x69 as it comes, the value the app's driver
  checks for; the other registers bit-reversed, as the tuner sends them),
  takes every other request let through, and after a `bulk` on streams
  offset-binary IQ from the simulated band at the rate the resampler
  registers set (page 1, 0x9f and 0xa1: 28.8 MHz times 2^22 over that
  ratio; 2.4 Msps until they are written), in 65536-byte frames.
- `make USB=0` builds without libusb (the simulated radios only).

### Which radio Mayhem Mobile gets

On the Receivers page (`app.js`), each radio plugged into the router lists
the features it can be given, one at a time; Mayhem Mobile is one of them,
for the HackRF and for the RTL-SDR. Choosing it there frees the radio, as
"Listen in the browser" does (`pirate.sdr free`), sets Mayhem Mobile to that
radio, and opens the Mayhem Mobile page. The setting is
`/etc/pirate-mayhem/radio` (`hackrf` or `rtlsdr` and a newline; no file:
either), written by `pirate.mayhem set_radio` (`{"radio":"hackrf"}`,
`"rtlsdr"`, or `""` for either; signed in only, as the Receivers page's other
choices are) and kept across upgrades with the rest of `/etc/pirate-mayhem`.
`pirate.mayhem status` says it (`"radio"`), and the Receivers page reads it
(public, like the rest of the status) to mark a small "set" badge by the
Mayhem Mobile feature of the radio it is set to: none under the other radio,
and none at all when it is set to neither. Changing the setting while a page
has the radio it no longer names ends that session (`usb_gone`, above).

`--usb-radio-file PATH` (the `websdr` job passes `/etc/pirate-mayhem/radio`)
is that file: read again with every list scan and every `usb_open`, so a
choice takes effect within 2 s with nothing restarted.

## Part 6. The stand-in for WebUSB (`mayhem-usb.js`)

`feed/utils/pirate-radio-ui/root/usr/share/pirate-mayhem/mayhem-usb.js`: a
plain script (no module, no build step, no dependencies), which
`pirate-mayhem` puts in every copy it saves and loads ahead of the app.

- It sets `navigator.usb` (`Object.defineProperty`, configurable) to its own
  object before any of the app's code runs, so `'usb' in navigator` holds in
  any browser, with WebUSB or without, and the only radio the app can see is
  the router's.
- One socket, opened at the first call: `wss://<the page's host>:8074/` on
  an https page, `ws://<the page's host>:8073/` on an http one. It sends
  `usb_list` once open, and opens again 3 s after it drops (a device that was
  open is gone: `disconnect`).
- `navigator.usb.getDevices()`: the radios the latest `usb_list` has (the
  router's HackRF, its RTL-SDR, or both when Mayhem Mobile is not set to one
  of them; it waits up to 3 s for the first list), else `[]`.
  `requestDevice({ filters })` (the app calls it from a tap on CONNECT): the
  same, if it matches a filter. With no HackRF in the list it sends
  `usb_switch` (the only thing that does: `getDevices()` and opening the page
  never take a PortaPack out of Mayhem mode), and rejects with a
  `DOMException` `NotFoundError` saying why: "the router's PortaPack is
  switching to HackRF mode, it connects by itself in a few seconds" (the
  bridge said `switching` or `wait`; the list that shows the HackRF then
  fires `connect`, and the app connects), or "there is no HackRF plugged
  into the router". When the socket could not be opened at all (the
  certificate is not accepted, the port is closed), `getDevices()` says so in
  the console and `requestDevice()` rejects with a `NetworkError` saying the
  router's radio service at that address could not be reached.
- Events: `connect` when a list gains a radio, `disconnect` when one loses
  it, or when the open device gets `usb_gone` or the socket drops. After a
  `usb_gone` (the device is still in the lists: it was handed to a job, or it
  stopped answering) `connect` fires again only once a list has lost the
  device and a later one shows it, so that the app, which connects on every
  `connect` event, does not take the radio back from the job it was handed
  to. When a list loses the device that is open (the setting changed under
  the page, or it was unplugged), the stand-in sends `usb_close` for it before
  marking it closed, so that the bridge never keeps holding it for nobody (a
  `close()` after that does nothing more).
  `addEventListener`, `removeEventListener`, `onconnect`, `ondisconnect`.
  The same `USBDevice` object for the same serial, for the life of the page
  (the app compares them).
- The device: `vendorId`, `productId` (from the list), `productName`,
  `manufacturerName`, `serialNumber` (from the list, then from `usb_open`),
  the version fields, `opened`, and one configuration (value 1) of one
  interface (0) whose alternate has bulk endpoint 1 in and, for a HackRF, 2
  out; packet size 512. Each radio in the lists is a device object of its
  own; `open()` sends `usb_open` with its `radio`.
  - `open()`: `usb_open`; rejects with the bridge's message on `error`.
    `close()`: `usb_close`.
  - `selectConfiguration`, `claimInterface`, `releaseInterface`,
    `selectAlternateInterface`, `clearHalt`, `forget`: succeed, doing nothing
    the bridge needs. `reset()`: rejects (`NotSupportedError`).
  - `controlTransferIn(setup, length)` / `controlTransferOut(setup, data)`:
    `requestType` `vendor`, `recipient` `device` only (anything else rejects,
    `NotSupportedError`); sent as `ctrl`. `"ok"` gives `{status: "ok",
    data}` / `{status: "ok", bytesWritten}`; `"stall"` and `"refused"` give
    `{status: "stall"}` (a refusal is also written to the console);
    `"error"` rejects (`NetworkError`). A request the bridge has not
    answered in 5 s rejects too (`NetworkError`), so that a hung bridge
    cannot wedge the app's driver.
  - An RTL-SDR's stream has no start among its requests: the first
    `transferIn` after `open()` sends `bulk` on (and `close()` stops it). When
    the bridge has answered the app's FIFO reset (`ctrl` out, `index` 0x0110,
    `value` 0x2148, data `10 02`), the frames waiting for reads are dropped:
    they are from before the reset (the bridge stops its stream before that
    write goes out, so no frame from before it can follow the answer).
  - `transferIn(1, length)`: the next bytes of the stream, at most `length`
    (a frame longer than that is handed out over more than one call), as
    `{status: "ok", data: DataView}`. Reads wait for frames; frames wait for
    reads, up to 8 MB, past which the oldest go (as a radio's own buffer
    would overflow).
  - `transferOut`, the isochronous transfers: reject (`NotSupportedError`,
    "the router's radio receives only here").
  - When the device goes (`usb_gone`, the socket dropping, `close()`), every
    read waiting rejects (`NetworkError`), as WebUSB does for a device pulled
    out.

### In the copy

Each time `pirate-mayhem` saves a new copy, after its files are downloaded:
the stand-in is copied in as `mayhem-usb.js`;
`<script src="./mayhem-usb.js"></script>` is put in `index.html` just after
`<head>` (an `index.html` without `<head>`, or with a `<head>` that already
has it, is handled: the first fails the update, the second is left as it
is); and `./mayhem-usb.js` is added to the copy's `precache.json` file list,
so the app's service worker keeps it with the rest. The md5 list kept on the
flash is of the files as they are after this. A newer stand-in, brought by a
package or firmware update, is put in the copy there is by the next start or
check of `pirate-mayhem`, without downloading the site again.

## Tests

- `node tests/sdr/run.js`: the engine. The signal processing against signals
  made by the formula, the simulated band, and the engine in demo mode and
  against a mock of the bridge (`tests/sdr/mock-bridge.js`, which is also a
  radio for trying the page with no router).
- `sh tests/websdr/run.sh`: the bridge, built for this machine with its
  simulated radio. The protocol end to end (`test_bridge.py`), then the
  engine against the bridge (`tests/sdr/bridge.test.js`: the bridge's
  stations have to be heard as the tones they carry), then the protocol again
  under the sanitizers.
- `tests/rootfs-test.sh` (the firmware's own tests, on the router's userland
  under QEMU): the bridge as built for the router answers a handshake; the
  `websdr` job, its place among the others, and the radio taken back from a
  listening page.
- `sh tests/websdr/run.sh` also runs the pass-through (Part 5) against the
  simulated HackRF and RTL-SDR, over `ws://` and `wss://` (`test_usb.py`), and the
  stand-in (Part 6) against it (`tests/sdr/usb.test.js`: the bring-up the
  app's HackRF driver does, then samples at the rate asked for).
