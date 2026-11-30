/* mayhem-usb.js: a stand-in for WebUSB, loaded ahead of Mayhem Mobile in the
   copy the router serves (pirate-mayhem puts it in). It replaces
   navigator.usb with an object that passes the app's USB requests, over a
   WebSocket, to pirate-websdr on the router, which makes them on the HackRF
   or the RTL-SDR plugged into the router and sends the samples back. The
   app's own drivers (hackrf.ts, rtlsdr.ts) run unchanged. The only radios the
   app can see are the router's.
   Receive only: a request that would transmit, or write the radio's firmware,
   is refused by the bridge, and bulk OUT is refused here.

   The contract is feed/utils/pirate-websdr/DESIGN.md, Part 5 (the bridge)
   and Part 6 (this). No modules, no build step, no dependencies.

   For the tests: with globalThis.__mayhemUsbTest set before this loads, its
   insides are left on globalThis.__mayhemUsb. Browsers never have that. */
(function () {
	"use strict";

	// What a radio is until its list entry (vendorId, productId) or the bridge's
	// usb_open says: a HackRF One, an RTL2838 (what almost every dongle reports)
	const DEFAULTS = {
		hackrf: { vendorId: 0x1d50, productId: 0x6089, name: "HackRF" },
		rtlsdr: { vendorId: 0x0bda, productId: 0x2838, name: "RTL-SDR" }
	};
	const FIFO_RESET = { index: 0x0110, value: 0x2148 };   // the RTL-SDR's USB_EPA_CTL, written 0x1002 then 0x0000
	const RECONNECT_MS = 3000;       // after the socket drops
	const LIST_WAIT_MS = 3000;       // getDevices() waits this long for the first list
	const OPEN_WAIT_MS = 12000;      // the bridge may take up to 10 s to answer usb_open
	const CTRL_WAIT_MS = 5000;       // a control transfer takes 1 s at most on the bridge
	const MAX_QUEUE = 8 * 1024 * 1024;   // frames waiting for reads, in bytes
	const FRAME_HEAD = 8;

	function dom(message, name) {
		return new globalThis.DOMException(message, name);
	}

	function toHex(bytes) {
		let s = "";
		for (let i = 0; i < bytes.length; i++) s += (bytes[i] < 16 ? "0" : "") + bytes[i].toString(16);
		return s;
	}

	function fromHex(s) {
		const out = new Uint8Array(s.length >> 1);
		for (let i = 0; i < out.length; i++) out[i] = parseInt(s.substr(i * 2, 2), 16) || 0;
		return out;
	}

	// The bytes of anything the app may pass as a BufferSource
	function bytesOf(data) {
		if (data === undefined || data === null) return new Uint8Array(0);
		if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
		return new Uint8Array(data);
	}

	// "1.0.4" -> [1, 0, 4]
	function versionParts(v) {
		const p = String(v || "").split(".").map(function (x) { return parseInt(x, 10) || 0; });
		return [p[0] || 0, p[1] || 0, p[2] || 0];
	}

	// The WebSocket's address: the router's bridge, on the host this page came from
	function urlFor(loc) {
		const host = loc.hostname.indexOf(":") >= 0 && loc.hostname.charAt(0) !== "[" ? "[" + loc.hostname + "]" : loc.hostname;
		return loc.protocol === "https:" ? "wss://" + host + ":8074/" : "ws://" + host + ":8073/";
	}

	/* create(options) -> { usb, stop }. The options are for the tests: url,
	   WebSocket, reconnectMs, listWaitMs, openWaitMs, ctrlWaitMs. What is not given is
	   taken from globalThis when it is wanted, not before. */
	function create(options) {
		const o = options || {};
		const reconnectMs = o.reconnectMs !== undefined ? o.reconnectMs : RECONNECT_MS;
		const listWaitMs = o.listWaitMs !== undefined ? o.listWaitMs : LIST_WAIT_MS;
		const openWaitMs = o.openWaitMs !== undefined ? o.openWaitMs : OPEN_WAIT_MS;
		const ctrlWaitMs = o.ctrlWaitMs !== undefined ? o.ctrlWaitMs : CTRL_WAIT_MS;

		let sock = null;               // the current WebSocket
		let started = false;           // the first call has been made
		let stopped = false;
		let reconnectTimer = null;
		let listKnown = false;         // a list has come on this socket
		let everListed = false;        // a list has ever come
		let listed = [];               // the devices the latest list has (a HackRF first, then an RTL-SDR)
		let mayhemRadio = null;        // the radio Mayhem Mobile is set to ("hackrf", "rtlsdr"), or null: either
		const told = new Set();        // the devices the app was last told are there
		const held = new Set();        // devices the app was told had gone while the list still had them (usb_gone)
		const heldLost = new Set();    // ... and a list has since lost: their next appearance is news
		let unreachable = false;       // the socket could not be opened at all (not accepted certificate, closed port)
		let switchWaiter = null;       // { resolve, timer }: a usb_switch asked, not yet answered
		let portapack = false;         // the latest list says a PortaPack in Mayhem mode is plugged in
		let listWaiters = [];
		let nextId = 1;
		let ctrlWaiters = [];          // { id, resolve, reject, dir }, in the order asked
		let openWaiter = null;         // { resolve, reject, timer }
		let reads = [];                // { length, resolve, reject }: transferIn calls waiting for frames
		let queue = [];                // Uint8Array pieces of frames waiting for reads
		let queued = 0;
		let current = null;            // the device the bridge has open for us
		let bulkOn = false;            // an RTL-SDR's bulk stream has been asked for
		const listeners = { connect: new Set(), disconnect: new Set() };
		const handlers = { connect: null, disconnect: null };
		const devices = new Map();     // serial -> the one device object for it

		/* ---------- the socket ---------- */

		function connectSocket() {
			if (stopped || sock) return;
			let ws;
			try {
				const WS = o.WebSocket || globalThis.WebSocket;
				ws = new WS(addressOf());
			} catch (e) {
				unreachable = true;
				scheduleReconnect();
				return;
			}
			sock = ws;
			let opened = false;
			try { ws.binaryType = "arraybuffer"; } catch (e) { /* fixed */ }
			ws.onopen = function () {
				if (sock !== ws) return;
				opened = true;
				unreachable = false;
				send({ cmd: "usb_list" });
			};
			ws.onmessage = function (ev) {
				if (sock !== ws) return;
				if (typeof ev.data === "string") onText(ev.data);
				else onBinary(ev.data);
			};
			ws.onerror = function () { /* a close follows */ };
			ws.onclose = function () {
				if (sock !== ws) return;
				sock = null;
				if (!opened) unreachable = true;     // refused before it was ever open
				onDrop();
				scheduleReconnect();
			};
		}

		function addressOf() {
			return o.url || urlFor(globalThis.location);
		}

		// What is said when the socket cannot be had: the app shows the message of the error
		function unreachableText() {
			return "the router's radio service at " + addressOf() + " could not be reached" +
				(/^wss:/.test(addressOf()) ? " (its certificate may not be accepted yet: open that address in this browser once)" : "");
		}

		function scheduleReconnect() {
			if (stopped || reconnectTimer) return;
			reconnectTimer = globalThis.setTimeout(function () {
				reconnectTimer = null;
				connectSocket();
			}, reconnectMs);
		}

		function ensure() {
			started = true;
			connectSocket();
		}

		function isOpen() {
			return !!sock && sock.readyState === 1;
		}

		function send(msg) {
			if (!isOpen()) return false;
			try { sock.send(JSON.stringify(msg)); return true; } catch (e) { return false; }
		}

		// The socket went: nothing is open any more, and the list is not known
		function onDrop() {
			listKnown = false;
			listed = [];
			held.clear();
			heldLost.clear();
			if (switchWaiter) answerSwitch(null);
			if (openWaiter) failOpen(dom("the router's radio bridge went away", "NetworkError"));
			if (current) deviceGone(current);
			const was = Array.from(told);
			told.clear();
			was.forEach(function (d) { fire("disconnect", d); });
			wakeListWaiters();
		}

		/* ---------- what the bridge says ---------- */

		function onText(text) {
			let m;
			try { m = JSON.parse(text); } catch (e) { return; }
			if (!m || typeof m !== "object") return;
			switch (m.type) {
			case "usb_list": onList(m); break;
			case "usb_open": onOpened(m); break;
			case "ctrl": onCtrl(m); break;
			case "usb_gone": onGone(m); break;
			case "usb_switch": answerSwitch(typeof m.state === "string" ? m.state : null); break;
			case "error": onError(m); break;
			default: break;   // hello, pong, and what Part 1 has
			}
		}

		function onList(m) {
			listKnown = true;
			portapack = !!m.portapack_mayhem;
			mayhemRadio = m.mayhem_radio === "hackrf" || m.mayhem_radio === "rtlsdr" ? m.mayhem_radio : null;
			// At most one of each radio (the bridge sends at most one), a HackRF first
			const entries = Array.isArray(m.devices) ? m.devices : [];
			listed = ["hackrf", "rtlsdr"].map(function (kind) {
				return entries.filter(function (d) { return d && d.radio === kind; })[0] || null;
			}).filter(Boolean).map(deviceFor);
			wakeListWaiters();
			// What was there when the page began is not news; a radio the app was told
			// had gone, and is back, is
			if (!everListed) {
				everListed = true;
				listed.forEach(function (d) { told.add(d); });
				return;
			}
			// A radio that was announced gone while the list still had it (the bridge handed it
			// to a job, or it stopped answering) is the app's to take back only once a list has
			// lost it and a later one shows it again: a list that merely goes on showing it says
			// nothing is different, and a connect now would make the app grab it back from the
			// job it was handed to
			Array.from(held).forEach(function (d) {
				if (listed.indexOf(d) < 0) heldLost.add(d);
				else if (heldLost.has(d)) { held.delete(d); heldLost.delete(d); }
			});
			Array.from(told).forEach(function (d) {
				if (listed.indexOf(d) >= 0) return;
				told.delete(d);
				deviceGone(d, true);
				fire("disconnect", d);
			});
			listed.forEach(function (d) {
				if (told.has(d) || held.has(d)) return;
				told.add(d);
				fire("connect", d);
			});
		}

		function onOpened(m) {
			if (!openWaiter || !current) return;
			const d = current;
			if (m.vendorId !== undefined) d.vendorId = m.vendorId;
			if (m.productId !== undefined) d.productId = m.productId;
			d.productName = m.productName || d.productName;
			d.manufacturerName = m.manufacturerName || d.manufacturerName;
			if (m.serialNumber) d.serialNumber = m.serialNumber;
			if (m.deviceVersion) {
				const v = versionParts(m.deviceVersion);
				d.deviceVersionMajor = v[0];
				d.deviceVersionMinor = v[1];
				d.deviceVersionSubminor = v[2];
			}
			if (m.usbVersion) {
				const v = versionParts(m.usbVersion);
				d.usbVersionMajor = v[0];
				d.usbVersionMinor = v[1];
				d.usbVersionSubminor = v[2];
			}
			d.opened = true;
			const w = openWaiter;
			openWaiter = null;
			clearTimeout(w.timer);
			w.resolve();
		}

		function onCtrl(m) {
			const i = ctrlWaiters.findIndex(function (w) { return w.id === m.id; });
			if (i < 0) return;
			const w = ctrlWaiters.splice(i, 1)[0];
			// Frames before the reply to "transceiver off" are from before it: stale
			// (An RTL-SDR's: the same for its FIFO reset, which the app writes when it changes the sample rate)
			if ((w.stopsStream || w.resetsFifo) && m.status === "ok") dropQueue();
			if (m.status === "ok") {
				if (w.dir === "in") {
					const bytes = fromHex(String(m.data || ""));
					w.resolve({ status: "ok", data: new DataView(bytes.buffer, 0, bytes.length) });
				} else {
					w.resolve({ status: "ok", bytesWritten: typeof m.written === "number" ? m.written : w.length });
				}
			} else if (m.status === "stall" || m.status === "refused") {
				if (m.status === "refused" && globalThis.console) globalThis.console.warn("the router refused a USB request: " + (m.message || "not let through"));
				w.resolve({ status: "stall" });
			} else {
				w.reject(dom(m.message || "the transfer failed", "NetworkError"));
			}
		}

		function onGone(m) {
			if (!current) return;
			const d = current;
			if (globalThis.console) globalThis.console.warn("the router's radio went: " + (m.reason || ""));
			deviceGone(d);
			if (told.has(d)) {
				told.delete(d);
				held.add(d);
				heldLost.delete(d);
				fire("disconnect", d);
			}
		}

		function onError(m) {
			const msg = m.message || m.code || "the router's bridge refused";
			if (openWaiter) { failOpen(dom(msg, "NetworkError")); return; }
			if (switchWaiter) { answerSwitch(null); return; }
			// An error with no id: the oldest request asked is the one it answers
			if (ctrlWaiters.length) { ctrlWaiters.shift().reject(dom(msg, "NetworkError")); return; }
			if (globalThis.console) globalThis.console.warn("the router's bridge: " + msg);
		}

		function onBinary(data) {
			if (!current || !current.opened) return;
			const bytes = new Uint8Array(data);
			if (bytes.length <= FRAME_HEAD || bytes[0] !== 0x02) return;
			// The bytes after the header, which are the transfer as the device gave it. (A
			// view, not a copy: what a read gets is copied out, so the app, which may hand
			// the buffer to a worker, never holds this one.)
			const payload = bytes.subarray(FRAME_HEAD);
			queue.push(payload);
			queued += payload.length;
			// A radio's own buffer overflows when nobody reads: the oldest go
			while (queued > MAX_QUEUE && queue.length > 1) queued -= queue.shift().length;
			pump();
		}

		/* ---------- reads ---------- */

		function takeBytes(length) {
			const head = queue[0];
			const n = Math.min(length, head.length);
			const out = head.slice(0, n);
			if (n === head.length) queue.shift();
			else queue[0] = head.subarray(n);
			queued -= n;
			return new DataView(out.buffer, 0, n);
		}

		function pump() {
			while (reads.length && queue.length) {
				const r = reads.shift();
				r.resolve({ status: "ok", data: takeBytes(r.length) });
			}
		}

		function dropQueue() {
			queue = [];
			queued = 0;
		}

		/* ---------- the device going ---------- */

		function failOpen(err) {
			const w = openWaiter;
			openWaiter = null;
			if (!w) return;
			clearTimeout(w.timer);
			w.reject(err);
		}

		// A device that is no longer ours to use: everything waiting on it fails, as with a cable pulled.
		// release: the list lost an open device, and the bridge is told it is let go of (it may
		// not have noticed: a setting changed under the page), so it is not left held for nobody
		function deviceGone(d, release) {
			if (release && d.opened) send({ cmd: "usb_close" });
			d.opened = false;
			if (current !== d) return;
			current = null;
			bulkOn = false;
			const err = function () { return dom("the router's radio went away", "NetworkError"); };
			const rs = reads;
			reads = [];
			rs.forEach(function (r) { r.reject(err()); });
			const cs = ctrlWaiters;
			ctrlWaiters = [];
			cs.forEach(function (c) { c.reject(err()); });
			dropQueue();
		}

		/* ---------- events ---------- */

		function fire(type, device) {
			const ev = { type: type, device: device, target: usb, currentTarget: usb, defaultPrevented: false };
			const call = function (fn, self) {
				try { fn.call(self, ev); } catch (e) { if (globalThis.console) globalThis.console.error(e); }
			};
			listeners[type].forEach(function (l) {
				if (typeof l === "function") call(l, usb);
				else if (l && typeof l.handleEvent === "function") call(l.handleEvent, l);
			});
			if (typeof handlers[type] === "function") call(handlers[type], usb);
		}

		/* ---------- the list ---------- */

		function wakeListWaiters() {
			const ws = listWaiters;
			listWaiters = [];
			ws.forEach(function (w) { clearTimeout(w.timer); w.resolve(); });
		}

		// Resolves when a list has come (or 3 s have gone, or the socket is down)
		function listReady() {
			ensure();
			if (listKnown) return Promise.resolve();
			if (!isOpen() && !sock) return Promise.resolve();
			return new Promise(function (resolve) {
				const w = { resolve: resolve, timer: null };
				w.timer = globalThis.setTimeout(function () {
					listWaiters = listWaiters.filter(function (x) { return x !== w; });
					resolve();
				}, listWaitMs);
				listWaiters.push(w);
			});
		}

		function deviceFor(entry) {
			const kind = entry.radio === "rtlsdr" ? "rtlsdr" : "hackrf";
			const key = kind + ":" + (entry.serial || "");
			let d = devices.get(key);
			if (!d) {
				d = new RouterUSBDevice(kind);
				devices.set(key, d);
			}
			d.serialNumber = entry.serial || null;
			if (!d.opened) {
				d.productName = entry.label || DEFAULTS[kind].name;
				if (typeof entry.vendorId === "number") d.vendorId = entry.vendorId;
				if (typeof entry.productId === "number") d.productId = entry.productId;
			}
			return d;
		}

		function matches(d, f) {
			if (!f) return true;
			if (f.vendorId !== undefined && f.vendorId !== d.vendorId) return false;
			if (f.productId !== undefined && f.productId !== d.productId) return false;
			if (f.serialNumber !== undefined && f.serialNumber !== d.serialNumber) return false;
			if (f.classCode !== undefined && f.classCode !== d.deviceClass) return false;
			if (f.subclassCode !== undefined && f.subclassCode !== d.deviceSubclass) return false;
			if (f.protocolCode !== undefined && f.protocolCode !== d.deviceProtocol) return false;
			return true;
		}

		/* ---------- the USBDevice ---------- */

		// One configuration (value 1), one interface (0), bulk IN 1; a HackRF has bulk OUT 2 as well
		function configurationFor(kind) {
			const endpoints = [{ endpointNumber: 1, direction: "in", type: "bulk", packetSize: 512 }];
			if (kind === "hackrf") endpoints.push({ endpointNumber: 2, direction: "out", type: "bulk", packetSize: 512 });
			const alternate = {
				alternateSetting: 0, interfaceClass: 0xff, interfaceSubclass: 0xff, interfaceProtocol: 0, interfaceName: null,
				endpoints: endpoints
			};
			const iface = { interfaceNumber: 0, alternate: alternate, alternates: [alternate], claimed: false };
			return { configurationValue: 1, configurationName: null, interfaces: [iface] };
		}

		function needOpen(d) {
			if (!d.opened) return dom("The device must be opened first", "InvalidStateError");
			return null;
		}

		function checkSetup(setup, what) {
			if (!setup || setup.requestType !== "vendor" || setup.recipient !== "device")
				return dom(what + ": only vendor requests to the device are passed to the router's radio", "NotSupportedError");
			return null;
		}

		function control(d, dir, setup, length, data) {
			const bad = needOpen(d) || checkSetup(setup, "controlTransfer");
			if (bad) return Promise.reject(bad);
			if (!isOpen()) return Promise.reject(dom("the router's radio bridge is not connected", "NetworkError"));
			const msg = {
				cmd: "ctrl", id: nextId++, dir: dir, request: setup.request & 0xff, value: setup.value & 0xffff, index: setup.index & 0xffff
			};
			if (dir === "in") {
				if (!(length >= 0 && length <= 256)) return Promise.reject(dom("a control read of at most 256 bytes", "NotSupportedError"));
				msg.length = length;
			} else {
				if (data.length > 64) return Promise.reject(dom("a control write of at most 64 bytes", "NotSupportedError"));
				msg.data = toHex(data);
			}
			return new Promise(function (resolve, reject) {
				// however it ends, its timer goes with it; and a bridge that never answers
				// does not wedge the app's driver for ever
				const w = {
					id: msg.id, dir: dir, timer: null, length: dir === "out" ? data.length : 0,
					stopsStream: d.routerRadio === "hackrf" && dir === "out" && msg.request === 1 && msg.value === 0,
					resetsFifo: d.routerRadio === "rtlsdr" && dir === "out" && msg.index === FIFO_RESET.index && msg.value === FIFO_RESET.value &&
						data.length === 2 && data[0] === 0x10 && data[1] === 0x02,
					resolve: function (v) { clearTimeout(w.timer); resolve(v); },
					reject: function (e) { clearTimeout(w.timer); reject(e); }
				};
				ctrlWaiters.push(w);
				w.timer = globalThis.setTimeout(function () {
					ctrlWaiters = ctrlWaiters.filter(function (x) { return x !== w; });
					reject(dom("the router's radio bridge did not answer", "NetworkError"));
				}, ctrlWaitMs);
				if (!send(msg)) {
					ctrlWaiters = ctrlWaiters.filter(function (x) { return x !== w; });
					w.reject(dom("the router's radio bridge is not connected", "NetworkError"));
				}
			});
		}

		class RouterUSBDevice {
			constructor(kind) {
				this.routerRadio = kind;
				this.usbVersionMajor = 2;
				this.usbVersionMinor = 0;
				this.usbVersionSubminor = 0;
				this.deviceClass = 0xff;
				this.deviceSubclass = 0xff;
				this.deviceProtocol = 0xff;
				this.vendorId = DEFAULTS[kind].vendorId;
				this.productId = DEFAULTS[kind].productId;
				this.deviceVersionMajor = 0;
				this.deviceVersionMinor = 0;
				this.deviceVersionSubminor = 0;
				this.manufacturerName = null;
				this.productName = DEFAULTS[kind].name;
				this.serialNumber = null;
				this.configuration = null;
				this.configurations = [configurationFor(kind)];
				this.opened = false;
			}

			async open() {
				if (this.opened) return;
				if (openWaiter) throw dom("The device is being opened", "InvalidStateError");
				if (current && current !== this && current.opened) throw dom("The router's other radio is open: close it first", "InvalidStateError");
				ensure();
				if (!isOpen()) throw dom("the router's radio bridge is not connected", "NetworkError");
				current = this;
				const answered = new Promise(function (resolve, reject) {
					openWaiter = {
						resolve: resolve, reject: reject,
						timer: globalThis.setTimeout(function () {
							failOpen(dom("the router's bridge did not answer", "NetworkError"));
						}, openWaitMs)
					};
				});
				if (!send({ cmd: "usb_open", radio: this.routerRadio })) failOpen(dom("the router's radio bridge is not connected", "NetworkError"));
				try {
					await answered;
				} catch (e) {
					if (current === this) current = null;
					throw e;
				}
			}

			async close() {
				if (!this.opened) return;
				this.opened = false;
				this.configurations[0].interfaces[0].claimed = false;
				deviceGone(this);
				send({ cmd: "usb_close" });
			}

			async forget() { /* nothing is kept */ }

			async selectConfiguration(value) {
				const bad = needOpen(this);
				if (bad) throw bad;
				if (value !== 1) throw dom("The configuration does not exist", "NotFoundError");
				this.configuration = this.configurations[0];
			}

			async claimInterface(number) {
				const bad = needOpen(this);
				if (bad) throw bad;
				if (number !== 0) throw dom("The interface number does not exist", "NotFoundError");
				this.configurations[0].interfaces[0].claimed = true;
			}

			async releaseInterface(number) {
				const bad = needOpen(this);
				if (bad) throw bad;
				if (number !== 0) throw dom("The interface number does not exist", "NotFoundError");
				this.configurations[0].interfaces[0].claimed = false;
			}

			async selectAlternateInterface(number, alternate) {
				const bad = needOpen(this);
				if (bad) throw bad;
				if (number !== 0 || alternate !== 0) throw dom("The interface or alternate setting does not exist", "NotFoundError");
			}

			async clearHalt() {
				const bad = needOpen(this);
				if (bad) throw bad;
			}

			async reset() {
				throw dom("the router's radio can not be reset from here", "NotSupportedError");
			}

			controlTransferIn(setup, length) {
				return control(this, "in", setup, length, null);
			}

			controlTransferOut(setup, data) {
				return control(this, "out", setup, 0, bytesOf(data));
			}

			transferIn(endpointNumber, length) {
				const bad = needOpen(this);
				if (bad) return Promise.reject(bad);
				if (endpointNumber !== 1) return Promise.reject(dom("The endpoint number does not exist", "NotFoundError"));
				if (!(length > 0)) return Promise.resolve({ status: "ok", data: new DataView(new ArrayBuffer(0)) });
				// An RTL-SDR has no start request of its own: the stream is asked for with the first read
				if (this.routerRadio === "rtlsdr" && !bulkOn && current === this) bulkOn = send({ cmd: "bulk", on: true });
				return new Promise(function (resolve, reject) {
					reads.push({ length: length, resolve: resolve, reject: reject });
					pump();
				});
			}

			transferOut() {
				return Promise.reject(dom("the router's radio receives only here", "NotSupportedError"));
			}

			isochronousTransferIn() {
				return Promise.reject(dom("the router's radio receives only here", "NotSupportedError"));
			}

			isochronousTransferOut() {
				return Promise.reject(dom("the router's radio receives only here", "NotSupportedError"));
			}
		}

		/* ---------- navigator.usb ---------- */

		// Asks the bridge to switch a PortaPack in Mayhem mode to HackRF mode (only a
		// tap on CONNECT does: opening the page never takes the PortaPack out of Mayhem).
		// Resolves with the bridge's state ("switching", "wait", "none"), or null.
		function askSwitch() {
			if (!isOpen()) return Promise.resolve(null);
			if (switchWaiter) return switchWaiter.promise;
			const w = { resolve: null, timer: null, promise: null };
			w.promise = new Promise(function (resolve) { w.resolve = resolve; });
			w.timer = globalThis.setTimeout(function () { if (switchWaiter === w) answerSwitch(null); }, ctrlWaitMs);
			switchWaiter = w;
			if (!send({ cmd: "usb_switch" })) answerSwitch(null);
			return w.promise;
		}

		function answerSwitch(state) {
			const w = switchWaiter;
			switchWaiter = null;
			if (!w) return;
			clearTimeout(w.timer);
			w.resolve(state);
		}

		class RouterUSB {
			async getDevices() {
				await listReady();
				if (!listed.length && unreachable && globalThis.console)
					globalThis.console.warn("mayhem-usb.js: " + unreachableText());
				return listed.slice();
			}

			async requestDevice(options) {
				await listReady();
				const filters = options && Array.isArray(options.filters) ? options.filters : [];
				const pick = function () {
					return listed.filter(function (d) { return !filters.length || filters.some(function (f) { return matches(d, f); }); })[0];
				};
				let found = pick();
				if (found) return found;
				if (!listed.length) {
					if (unreachable) {
						if (globalThis.console) globalThis.console.warn("mayhem-usb.js: " + unreachableText());
						throw dom(unreachableText(), "NetworkError");
					}
					// Only a HackRF is ever a PortaPack switched out of Mayhem mode
					if (mayhemRadio !== "rtlsdr") {
						const state = await askSwitch();
						found = pick();
						if (found) return found;
						if (state === "switching" || state === "wait")
							throw dom("the router's PortaPack is switching to HackRF mode, it connects by itself in a few seconds", "NotFoundError");
					}
					throw dom("there is no " + (mayhemRadio === "rtlsdr" ? "RTL-SDR" : mayhemRadio === "hackrf" ? "HackRF" : "HackRF or RTL-SDR") + " plugged into the router", "NotFoundError");
				}
				throw dom("the radio on the router is " + listed.map(function (d) { return d.routerRadio === "rtlsdr" ? "an RTL-SDR" : "a HackRF"; }).join(" and ") +
					", and none of the filters match it", "NotFoundError");
			}

			addEventListener(type, listener) {
				if (!listeners[type] || !listener) return;
				ensure();
				listeners[type].add(listener);
			}

			removeEventListener(type, listener) {
				if (listeners[type]) listeners[type].delete(listener);
			}

			dispatchEvent() { return true; }

			get onconnect() { return handlers.connect; }
			set onconnect(fn) { if (fn) ensure(); handlers.connect = typeof fn === "function" ? fn : null; }
			get ondisconnect() { return handlers.disconnect; }
			set ondisconnect(fn) { if (fn) ensure(); handlers.disconnect = typeof fn === "function" ? fn : null; }
		}

		const usb = new RouterUSB();

		function stop() {
			stopped = true;
			clearTimeout(reconnectTimer);
			reconnectTimer = null;
			answerSwitch(null);
			const ws = sock;
			sock = null;
			if (ws) { try { ws.close(); } catch (e) { /* gone */ } }
			if (current) deviceGone(current);
			wakeListWaiters();
		}

		return { usb: usb, stop: stop, started: function () { return started; } };
	}

	/* ---------- in place ---------- */

	const made = create();
	try {
		Object.defineProperty(globalThis.navigator, "usb", { value: made.usb, configurable: true, enumerable: true });
	} catch (e) {
		if (globalThis.console) globalThis.console.error("mayhem-usb.js: could not take navigator.usb over", e);
	}
	if (globalThis.__mayhemUsbTest) globalThis.__mayhemUsb = { create: create, urlFor: urlFor, toHex: toHex, fromHex: fromHex, installed: made };
})();
