/* The stand-in for WebUSB (mayhem-usb.js, which pirate-mayhem puts in the copy
   of Mayhem Mobile it serves) against an in-process mock of the bridge's
   pass-through (DESIGN.md, Part 5), over a real WebSocket on this machine.

   The stand-in is driven the way the app's HackRF driver (hackrf.ts in
   RocketGod-git/mayhem-mobile) drives WebUSB: getDevices, open,
   selectConfiguration, claimInterface, vendor control transfers for the
   bring-up, then a pool of bulk reads kept in flight. Each test loads the
   script into a context of its own, as a page would, with the page's own
   globals (navigator, location, WebSocket) given to it.

   node tests/sdr/usb.test.js */
"use strict";

const fs = require("fs"), path = require("path"), vm = require("vm");
const { createServer, WebSocket } = require("./ws-lite.js");
const { test, run, ok, equal } = require("./harness.js");

const SCRIPT = fs.readFileSync(path.join(__dirname, "../../feed/utils/pirate-radio-ui/root/usr/share/pirate-mayhem/mayhem-usb.js"), "utf8");

const SERIAL = "0000000000000000a06063c8234e925f";
const FRAME = 65536;
const ALLOWED = [1, 6, 7, 14, 15, 16, 17, 18, 19, 20, 23, 29, 45];

function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }

async function waitFor(cond, what, ms) {
	const t0 = Date.now();
	while (!cond()) {
		if (Date.now() - t0 > (ms || 3000)) throw new Error("timed out waiting for " + what);
		await sleep(5);
	}
}

// What frame k carries: a pattern that tells the frames, and the places in them, apart
function framePattern(k, n) {
	const b = Buffer.alloc(n);
	for (let j = 0; j < n; j++) b[j] = (k * 31 + j * 7) & 255;
	return b;
}

function bytes(dv) { return Buffer.from(dv.buffer, dv.byteOffset, dv.byteLength); }

/* ---------- the bridge's pass-through, as Part 5 has it ---------- */

function startBridge() {
	const b = {
		commands: [], clients: [], connections: 0,
		devices: [{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }],
		portapack: false,
		openError: null,       // { code, message }: usb_open fails
		hang: false,           // ctrl is not answered
		stall: [],             // requests the device stalls
		fail: [],              // requests libusb fails
		frames: 20,            // frames sent after a receive
		seq: 0
	};
	function list() { return { type: "usb_list", devices: b.devices, portapack_mayhem: b.portapack }; }
	function stream(c) {
		c.seq = 0;
		const sendOne = function () {
			const k = c.seq++;
			const f = Buffer.alloc(8 + FRAME);
			f[0] = 2;
			f.writeUInt32LE(k, 4);
			framePattern(k, FRAME).copy(f, 8);
			c.conn.send(f);
		};
		if (b.frames > 40) {
			for (let i = 0; i < b.frames; i++) sendOne();
			return;
		}
		c.timer = setInterval(function () {
			if (c.seq >= b.frames) { clearInterval(c.timer); c.timer = null; return; }
			sendOne();
		}, 3);
	}
	function stopStream(c) {
		if (c.timer) clearInterval(c.timer);
		c.timer = null;
	}
	function ctrl(c, m) {
		const r = { type: "ctrl", id: m.id };
		if (ALLOWED.indexOf(m.request) < 0 || (m.request === 1 && m.value > 1)) {
			r.status = "refused";
			r.message = "not let through: transmitting, and writing the radio's firmware, are off here";
		} else if (b.stall.indexOf(m.request) >= 0) r.status = "stall";
		else if (b.fail.indexOf(m.request) >= 0) { r.status = "error"; r.message = "LIBUSB_ERROR_IO"; }
		else {
			r.status = "ok";
			if (m.dir === "in") {
				const table = { 14: "02", 15: Buffer.from("2024.02.1").toString("hex"), 45: "00", 19: "01", 20: "01" };
				r.data = table[m.request] || "00".repeat(Math.min(m.length, 4));
			} else r.written = (m.data || "").length / 2;
			if (m.request === 1 && m.dir === "out") {
				if (m.value === 1) { stopStream(c); stream(c); }
				else stopStream(c);
			}
		}
		c.conn.send(JSON.stringify(r));
	}
	const server = createServer({
		onConnection: function (conn) {
			const c = { conn: conn, subscribed: false, open: false, timer: null, seq: 0 };
			b.clients.push(c);
			b.connections++;
			conn.send(JSON.stringify({ type: "hello", proto: 1, server: "mock", sim: true, open: null }));
			conn.onmessage = function (data, isBinary) {
				if (isBinary) return;
				const m = JSON.parse(data);
				b.commands.push(m);
				if (m.cmd === "usb_list") { c.subscribed = true; conn.send(JSON.stringify(list())); }
				else if (m.cmd === "usb_open") {
					if (b.openError) conn.send(JSON.stringify({ type: "error", code: b.openError.code, message: b.openError.message }));
					else {
						c.open = true;
						conn.send(JSON.stringify({
							type: "usb_open", vendorId: 7504, productId: 24713, productName: "HackRF One", manufacturerName: "Great Scott Gadgets",
							serialNumber: SERIAL, deviceVersion: "1.0.4", usbVersion: "2.0"
						}));
					}
				} else if (m.cmd === "usb_switch") {
					// as the bridge: a PortaPack in Mayhem mode and no HackRF is asked to switch
					const sw = b.devices.length === 0 && b.portapack;
					conn.send(JSON.stringify({ type: "usb_switch", state: sw ? "switching" : "none" }));
				} else if (m.cmd === "ctrl") {
					if (b.hang) return;
					if (!c.open) conn.send(JSON.stringify({ type: "error", code: "badrequest", message: "no device open" }));
					else ctrl(c, m);
				} else if (m.cmd === "usb_close") { c.open = false; stopStream(c); }
			};
			conn.onclose = function () { stopStream(c); b.clients = b.clients.filter(function (x) { return x !== c; }); };
		}
	});
	b.change = function (devices, portapack) {
		b.devices = devices;
		if (portapack !== undefined) b.portapack = portapack;
		b.clients.forEach(function (c) { if (c.subscribed) c.conn.send(JSON.stringify(list())); });
	};
	b.gone = function (reason) {
		b.clients.forEach(function (c) { c.open = false; stopStream(c); c.conn.send(JSON.stringify({ type: "usb_gone", reason: reason })); });
	};
	b.hangup = function () { b.clients.slice().forEach(function (c) { stopStream(c); c.conn.close(1001); }); };
	return new Promise(function (resolve) {
		server.listen(0, "127.0.0.1", function () {
			b.port = server.address().port;
			b.url = "ws://127.0.0.1:" + b.port + "/";
			b.close = function () { b.hangup(); server.close(); server.closeAllConnections && server.closeAllConnections(); };
			resolve(b);
		});
	});
}

/* ---------- a page ---------- */

// Loads the script into a context of its own, as a page does. options are the stand-in's own (the tests' knobs)
function page(bridge, options) {
	const sandbox = {
		navigator: {}, location: { protocol: "http:", hostname: "127.0.0.1" }, WebSocket: WebSocket, DOMException: DOMException,
		setTimeout: setTimeout, clearTimeout: clearTimeout, console: { warn: function () {}, error: function () {}, log: function () {} },
		__mayhemUsbTest: true
	};
	vm.runInNewContext(SCRIPT, sandbox, { filename: "mayhem-usb.js" });
	const api = sandbox.__mayhemUsb;
	const made = api.create(Object.assign({ url: bridge.url, WebSocket: WebSocket, reconnectMs: 150, listWaitMs: 1000 }, options || {}));
	const events = [];
	made.usb.addEventListener("connect", function (e) { events.push(["connect", e.device]); });
	made.usb.addEventListener("disconnect", function (e) { events.push(["disconnect", e.device]); });
	return { sandbox: sandbox, api: api, usb: made.usb, stop: made.stop, events: events, navigator: sandbox.navigator };
}

const SETUP = function (request, value, index) { return { requestType: "vendor", recipient: "device", request: request, value: value || 0, index: index || 0 }; };

// What hackrf.ts does from open() to the first read
async function bringUp(dev) {
	await dev.open();
	if (dev.configuration === null) await dev.selectConfiguration(1);
	await dev.claimInterface(0);
	const alt = dev.configuration.interfaces[0].alternate;
	const ep = alt.endpoints.find(function (e) { return e.type === "bulk" && e.direction === "in"; });
	equal(ep.endpointNumber, 1, "the bulk IN endpoint");
	const id = await dev.controlTransferIn(SETUP(14), 1);
	equal(id.status, "ok", "board id");
	equal(id.data.getUint8(0), 2, "board id value");
	const v = await dev.controlTransferIn(SETUP(15), 255);
	equal(new TextDecoder("ascii").decode(new Uint8Array(v.data.buffer, v.data.byteOffset, v.data.byteLength)).trim(), "2024.02.1", "version string");
	equal((await dev.controlTransferOut(SETUP(1, 0))).status, "ok", "transceiver off");
	const rate = new DataView(new ArrayBuffer(8));
	rate.setUint32(0, 2000000, true);
	rate.setUint32(4, 1, true);
	const r = await dev.controlTransferOut(SETUP(6), rate.buffer);
	equal(r.status, "ok", "sample rate");
	equal(r.bytesWritten, 8, "sample rate bytes written");
	const fr = new DataView(new ArrayBuffer(8));
	fr.setUint32(0, 98, true);
	fr.setUint32(4, 0, true);
	equal((await dev.controlTransferOut(SETUP(16), fr.buffer)).status, "ok", "frequency");
	equal((await dev.controlTransferOut(SETUP(17, 0))).status, "ok", "amp");
	equal((await dev.controlTransferIn(SETUP(19, 0, 24), 1)).status, "ok", "LNA");
	equal((await dev.controlTransferIn(SETUP(20, 0, 20), 1)).status, "ok", "VGA");
}

/* ---------- tests ---------- */

test("it takes navigator.usb over, so that 'usb' in navigator holds, and the address is the page's host", async function () {
	const bridge = await startBridge();
	const p = page(bridge);
	try {
		ok("usb" in p.navigator, "usb in navigator");
		ok(p.navigator.usb && typeof p.navigator.usb.getDevices === "function", "has getDevices");
		ok(p.api.installed.usb === p.navigator.usb, "the installed object is the one on navigator");
		const d = Object.getOwnPropertyDescriptor(p.navigator, "usb");
		ok(d.configurable, "configurable");
		equal(p.api.urlFor({ protocol: "https:", hostname: "192.168.8.1" }), "wss://192.168.8.1:8074/", "an https page");
		equal(p.api.urlFor({ protocol: "http:", hostname: "192.168.8.1" }), "ws://192.168.8.1:8073/", "an http page");
		equal(p.api.urlFor({ protocol: "https:", hostname: "mayhem.lan" }), "wss://mayhem.lan:8074/", "a name");
		equal(p.api.urlFor({ protocol: "https:", hostname: "::1" }), "wss://[::1]:8074/", "an IPv6 address");
		equal(bridge.connections, 0, "the page that was installed has not opened a socket before a call");
	} finally {
		p.stop();
		p.api.installed.stop();
		bridge.close();
	}
});

test("getDevices gives the router's HackRF, the same object every time; requestDevice by filter", async function () {
	const bridge = await startBridge();
	const p = page(bridge);
	try {
		const a = await p.usb.getDevices();
		equal(a.length, 1, "one device");
		const dev = a[0];
		equal(dev.vendorId, 0x1d50, "vendor");
		equal(dev.productId, 0x6089, "product");
		equal(dev.serialNumber, SERIAL, "serial");
		equal(dev.productName, "HackRF One", "name");
		equal(dev.opened, false, "closed");
		equal(dev.configuration, null, "no configuration chosen yet");
		const b = await p.usb.getDevices();
		ok(a[0] === b[0], "the same USBDevice object again");
		const r = await p.usb.requestDevice({ filters: [{ vendorId: 0x1d50, productId: 0x604b }, { vendorId: 0x1d50, productId: 0x6089 }] });
		ok(r === dev, "requestDevice gives that object");
		let err = null;
		await p.usb.requestDevice({ filters: [{ vendorId: 0x0bda, productId: 0x2838 }] }).catch(function (e) { err = e; });
		ok(err && err.name === "NotFoundError", "a filter that does not match: NotFoundError");
		equal(bridge.commands.filter(function (c) { return c.cmd === "usb_list"; }).length, 1, "one usb_list, once the socket was open");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("no radio on the router: getDevices is empty, requestDevice says NotFoundError and why; a PortaPack in Mayhem mode is said", async function () {
	const bridge = await startBridge();
	bridge.devices = [];
	const p = page(bridge);
	try {
		const switches = function () { return bridge.commands.filter(function (c) { return c.cmd === "usb_switch"; }).length; };
		equal((await p.usb.getDevices()).length, 0, "none");
		equal(switches(), 0, "getDevices does not ask for a switch");
		let err = null;
		await p.usb.requestDevice({ filters: [{ vendorId: 0x1d50 }] }).catch(function (e) { err = e; });
		ok(err && err.name === "NotFoundError" && /no HackRF/.test(err.message), "NotFoundError, saying there is no HackRF: " + (err && err.message));
		equal(switches(), 1, "a tap on CONNECT (requestDevice) asks the bridge, which says there is nothing to switch");
		bridge.change([], true);
		await sleep(50);
		equal(switches(), 1, "a list that shows a PortaPack in Mayhem mode asks for nothing");
		equal((await p.usb.getDevices()).length, 0, "getDevices: still none");
		equal(switches(), 1, "and getDevices asks for nothing either");
		err = null;
		await p.usb.requestDevice({ filters: [{ vendorId: 0x1d50 }] }).catch(function (e) { err = e; });
		ok(err && err.name === "NotFoundError" && /PortaPack is switching to HackRF mode, it connects by itself in a few seconds/.test(err.message),
			"NotFoundError, saying the PortaPack is switching: " + (err && err.message));
		equal(switches(), 2, "that tap asked for the switch");
		equal(p.events.length, 0, "no event for nothing");
		// the HackRF shows when the PortaPack is through: connect, as for any radio that appears
		bridge.change([{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }], false);
		await waitFor(function () { return p.events.length >= 1; }, "connect");
		equal(p.events[0][0], "connect", "the radio that came when the PortaPack switched is a connect");
		equal(switches(), 2, "and nothing more was asked");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("getDevices with no bridge answers [] after the wait, and does not hang", async function () {
	const p = page({ url: "ws://127.0.0.1:1/" }, { listWaitMs: 200 });
	try {
		const t0 = Date.now();
		equal((await p.usb.getDevices()).length, 0, "none");
		ok(Date.now() - t0 < 2000, "not long");
	} finally {
		p.stop();
	}
});

test("the bring-up as the app's driver does it, then sixteen reads in flight: the bytes arrive in order and whole", async function () {
	const bridge = await startBridge();
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		ok(dev.opened, "opened");
		equal(dev.manufacturerName, "Great Scott Gadgets", "manufacturer from usb_open");
		equal(dev.deviceVersionMajor + "." + dev.deviceVersionMinor + "." + dev.deviceVersionSubminor, "1.0.4", "device version");
		equal(dev.usbVersionMajor, 2, "usb version");
		const rateCmd = bridge.commands.filter(function (c) { return c.cmd === "ctrl" && c.request === 6; })[0];
		equal(rateCmd.data, "80841e0001000000", "the sample rate bytes as they were given (2 Msps, divider 1)");
		equal((await dev.controlTransferOut(SETUP(1, 1))).status, "ok", "receive");
		const reads = [];
		for (let i = 0; i < 16; i++) reads.push(dev.transferIn(1, FRAME));
		const got = await Promise.all(reads);
		for (let i = 0; i < 16; i++) {
			equal(got[i].status, "ok", "read " + i + " ok");
			const dv = got[i].data;
			equal(dv.byteLength, FRAME, "read " + i + " whole");
			// the app hands dv.buffer to a worker: it must be this read's own bytes alone
			equal(dv.byteOffset, 0, "read " + i + " starts its buffer");
			equal(dv.buffer.byteLength, FRAME, "read " + i + " has a buffer of its own");
			ok(bytes(dv).equals(framePattern(i, FRAME)), "read " + i + " carries frame " + i);
		}
		// and the app tops them up as they finish
		const more = await dev.transferIn(1, FRAME);
		ok(bytes(more.data).equals(framePattern(16, FRAME)), "a further read gets the next frame");
		equal((await dev.controlTransferOut(SETUP(1, 0))).status, "ok", "off");
		await dev.releaseInterface(0);
		await dev.close();
		equal(dev.opened, false, "closed");
		await waitFor(function () { return bridge.commands.some(function (c) { return c.cmd === "usb_close"; }); }, "usb_close");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("a read shorter than a frame gets the frame over several calls, in order", async function () {
	const bridge = await startBridge();
	bridge.frames = 3;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		await dev.controlTransferOut(SETUP(1, 1));
		const parts = [];
		let n = 0;
		while (n < 3 * FRAME) {
			const r = await dev.transferIn(1, 20000);
			ok(r.data.byteLength <= 20000, "at most what was asked");
			parts.push(bytes(r.data));
			n += r.data.byteLength;
		}
		equal(n, 3 * FRAME, "all of it, no more");
		ok(Buffer.concat(parts).equals(Buffer.concat([0, 1, 2].map(function (k) { return framePattern(k, FRAME); }))), "the same bytes, in order");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("a request the bridge refuses, or the device stalls, is {status:'stall'}; a libusb failure rejects", async function () {
	const bridge = await startBridge();
	bridge.stall = [45];
	bridge.fail = [14];
	const warned = [];
	const p = page(bridge);
	p.sandbox.console.warn = function (m) { warned.push(m); };
	try {
		const dev = (await p.usb.getDevices())[0];
		await dev.open();
		// transmit mode, and a transmit gain (21): not let through
		const tx = await dev.controlTransferOut(SETUP(1, 2));
		equal(tx.status, "stall", "refused is a stall");
		equal((await dev.controlTransferIn(SETUP(21, 0, 10), 1)).status, "stall", "TX VGA gain refused");
		equal((await dev.controlTransferIn(SETUP(45), 1)).status, "stall", "a stall from the device");
		equal((await dev.controlTransferIn(SETUP(45), 1)).data, undefined, "and no data with it");
		ok(warned.some(function (m) { return /refused/.test(m); }), "a refusal is written to the console");
		let err = null;
		await dev.controlTransferIn(SETUP(14), 1).catch(function (e) { err = e; });
		ok(err && err.name === "NetworkError" && /LIBUSB_ERROR_IO/.test(err.message), "an error rejects with NetworkError");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("what WebUSB would reject: bulk OUT, the wrong request type, a closed device, reset", async function () {
	const bridge = await startBridge();
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		let err = null;
		await dev.controlTransferIn(SETUP(14), 1).catch(function (e) { err = e; });
		ok(err && err.name === "InvalidStateError", "a transfer on a closed device: InvalidStateError");
		await dev.open();
		await dev.selectConfiguration(1);
		await dev.claimInterface(0);
		err = null;
		await dev.transferOut(2, new Uint8Array(512)).catch(function (e) { err = e; });
		ok(err && err.name === "NotSupportedError" && /receives only/.test(err.message), "transferOut rejects");
		err = null;
		await dev.controlTransferOut({ requestType: "class", recipient: "interface", request: 0x20, value: 0, index: 0 }).catch(function (e) { err = e; });
		ok(err && err.name === "NotSupportedError", "a class request rejects");
		err = null;
		await dev.controlTransferIn({ requestType: "vendor", recipient: "interface", request: 14, value: 0, index: 0 }, 1).catch(function (e) { err = e; });
		ok(err && err.name === "NotSupportedError", "an interface recipient rejects");
		err = null;
		await dev.reset().catch(function (e) { err = e; });
		ok(err && err.name === "NotSupportedError", "reset rejects");
		await dev.clearHalt("in", 1);
		await dev.selectAlternateInterface(0, 0);
		await dev.releaseInterface(0);
		await dev.forget();
		equal(bridge.commands.filter(function (c) { return c.cmd === "ctrl"; }).length, 0, "none of those reached the bridge");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("open refused: the bridge's message is the rejection, and the device stays closed", async function () {
	const bridge = await startBridge();
	bridge.openError = { code: "busy", message: "the Listen page has the HackRF" };
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		let err = null;
		await dev.open().catch(function (e) { err = e; });
		ok(err && /the Listen page has the HackRF/.test(err.message), "the message: " + (err && err.message));
		equal(err.name, "NetworkError", "a NetworkError (the app's hint treats it as busy)");
		equal(dev.opened, false, "closed");
		bridge.openError = null;
		await dev.open();
		ok(dev.opened, "and it opens when the radio is free");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("usb_gone: reads waiting reject, disconnect fires with the same device, nothing is open", async function () {
	const bridge = await startBridge();
	bridge.frames = 0;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		const waiting = [dev.transferIn(1, FRAME), dev.transferIn(1, FRAME)].map(function (pr) {
			return pr.then(function () { return "resolved"; }, function (e) { return e.name; });
		});
		await sleep(30);
		bridge.gone("the radio was handed to another job");
		const results = await Promise.all(waiting);
		equal(results.join(","), "NetworkError,NetworkError", "both reads rejected with NetworkError");
		equal(dev.opened, false, "not open");
		const d = p.events.filter(function (e) { return e[0] === "disconnect"; });
		equal(d.length, 1, "one disconnect");
		ok(d[0][1] === dev, "with the same device object");
		let err = null;
		await dev.transferIn(1, FRAME).catch(function (e) { err = e; });
		ok(err && err.name === "InvalidStateError", "a read now is on a closed device");
		// (the app compares the device with the one it opened: the object is the same on return)
		ok((await p.usb.getDevices())[0] === dev, "getDevices still gives that object");
		await dev.open();
		ok(dev.opened, "and it can be opened again");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("a list that gains the HackRF fires connect, one that loses it fires disconnect; on(dis)connect handlers too", async function () {
	const bridge = await startBridge();
	bridge.devices = [];
	const p = page(bridge);
	const viaHandler = [];
	p.usb.ondisconnect = function (e) { viaHandler.push("disconnect:" + e.device.serialNumber); };
	p.usb.onconnect = function (e) { viaHandler.push("connect:" + e.device.serialNumber); };
	try {
		equal((await p.usb.getDevices()).length, 0, "none at first");
		bridge.change([{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }]);
		await waitFor(function () { return p.events.length >= 1; }, "connect");
		equal(p.events[0][0], "connect", "connect");
		const dev = (await p.usb.getDevices())[0];
		ok(p.events[0][1] === dev, "with the device getDevices gives");
		bridge.change([]);
		await waitFor(function () { return p.events.length >= 2; }, "disconnect");
		equal(p.events[1][0], "disconnect", "disconnect");
		ok(p.events[1][1] === dev, "of the same object");
		bridge.change([{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }]);
		await waitFor(function () { return p.events.length >= 3; }, "connect again");
		ok(p.events[2][1] === dev, "and back, the same object for the same serial");
		equal(viaHandler.join(" "), "connect:" + SERIAL + " disconnect:" + SERIAL + " connect:" + SERIAL, "the handlers heard them");
		// removeEventListener
		const fn = function () { p.events.push(["late"]); };
		p.usb.addEventListener("connect", fn);
		p.usb.removeEventListener("connect", fn);
		bridge.change([]);
		bridge.change([{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }]);
		await waitFor(function () { return p.events.length >= 5; }, "more events");
		ok(!p.events.some(function (e) { return e[0] === "late"; }), "a removed listener is not called");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("usb_gone, then the same radio in the lists: no connect until a list has lost it and a later one shows it again", async function () {
	const bridge = await startBridge();
	bridge.frames = 0;
	const p = page(bridge);
	const listed = [{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: false }];
	const busyList = [{ radio: "hackrf", label: "HackRF One", serial: SERIAL, busy: true }];
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		// the router hands the radio to a job: usb_gone, then the list shows it busy, then free
		bridge.gone("the radio was handed to another job");
		await waitFor(function () { return p.events.length >= 1; }, "disconnect");
		equal(p.events[0][0], "disconnect", "disconnect");
		bridge.change(busyList);
		bridge.change(listed);
		bridge.change(busyList);
		bridge.change(listed);
		await sleep(150);
		equal(p.events.length, 1, "the radio is still listed all the while: no connect (the app would take it back from the job)");
		ok((await p.usb.getDevices())[0] === dev, "getDevices still lists it, for a tap on CONNECT");
		// the radio really goes (unplugged, or the job's end re-enumerated it), and comes back
		bridge.change([]);
		await sleep(80);
		equal(p.events.length, 1, "its loss is no news: the app was told already");
		bridge.change(listed);
		await waitFor(function () { return p.events.length >= 2; }, "connect");
		equal(p.events[1][0], "connect", "and its coming back is a connect");
		ok(p.events[1][1] === dev, "of the same device");
		// the same again: usb_gone and the radio gone and back in the one list that follows
		await bringUp(dev);
		bridge.gone("the radio stopped answering");
		await waitFor(function () { return p.events.length >= 3; }, "disconnect again");
		bridge.change([]);
		bridge.change(listed);
		await waitFor(function () { return p.events.length >= 4; }, "connect again");
		equal(p.events.map(function (e) { return e[0]; }).join(" "), "disconnect connect disconnect connect", "the events, in order");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("a control transfer the bridge never answers rejects after the wait, and the app is not wedged", async function () {
	const bridge = await startBridge();
	const p = page(bridge, { ctrlWaitMs: 150 });
	try {
		const dev = (await p.usb.getDevices())[0];
		await dev.open();
		bridge.hang = true;
		const t0 = Date.now();
		let err = null;
		await dev.controlTransferIn(SETUP(14), 1).catch(function (e) { err = e; });
		ok(err && err.name === "NetworkError" && /did not answer/.test(err.message), "NetworkError: " + (err && err.message));
		ok(Date.now() - t0 >= 140 && Date.now() - t0 < 2000, "after the wait, not before, not for ever: " + (Date.now() - t0) + " ms");
		bridge.hang = false;
		const r = await dev.controlTransferIn(SETUP(14), 1);
		equal(r.status, "ok", "and the next one is answered as ever");
		equal(r.data.getUint8(0), 2, "with its own answer");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("no socket at all (refused): getDevices says so in the console; requestDevice's error says the service could not be reached", async function () {
	const warned = [];
	const p = page({ url: "ws://127.0.0.1:1/" }, { listWaitMs: 1500 });
	p.sandbox.console.warn = function (m) { warned.push(m); };
	try {
		equal((await p.usb.getDevices()).length, 0, "none");
		ok(warned.some(function (m) { return /could not be reached/.test(m) && /127\.0\.0\.1:1/.test(m); }), "the console says it: " + warned.join(" | "));
		let err = null;
		await p.usb.requestDevice({ filters: [{ vendorId: 0x1d50 }] }).catch(function (e) { err = e; });
		ok(err && /radio service at ws:\/\/127\.0\.0\.1:1\/ could not be reached/.test(err.message), "the error says so: " + (err && err.message));
		ok(!/no HackRF/.test(err.message), "and does not say there is no HackRF");
		equal(err.name, "NetworkError", "a NetworkError");
	} finally {
		p.stop();
	}
});

test("a list that loses the open device ends its reads", async function () {
	const bridge = await startBridge();
	bridge.frames = 0;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		const read = dev.transferIn(1, FRAME).then(function () { return "resolved"; }, function (e) { return e.name; });
		bridge.change([]);
		equal(await read, "NetworkError", "rejected");
		equal(dev.opened, false, "closed");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("the socket dropping: disconnect, reads rejected; it opens again by itself and the radio is back as a connect", async function () {
	const bridge = await startBridge();
	bridge.frames = 0;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		const read = dev.transferIn(1, FRAME).then(function () { return "resolved"; }, function (e) { return e.name; });
		bridge.hangup();
		equal(await read, "NetworkError", "the read rejected");
		equal(dev.opened, false, "closed");
		await waitFor(function () { return p.events.some(function (e) { return e[0] === "disconnect"; }); }, "disconnect");
		ok(p.events.filter(function (e) { return e[0] === "disconnect"; })[0][1] === dev, "disconnect of the same device");
		await waitFor(function () { return bridge.connections >= 2; }, "the socket to open again");
		await waitFor(function () { return p.events.some(function (e) { return e[0] === "connect"; }); }, "connect after the reconnect");
		const again = (await p.usb.getDevices())[0];
		ok(again === dev, "the same object");
		await bringUp(again);
		ok(again.opened, "and it can be used");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("transceiver off drops what was waiting (stale), and 8 MB at most wait for reads, the oldest going first", async function () {
	const bridge = await startBridge();
	bridge.frames = 5;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		await dev.controlTransferOut(SETUP(1, 1));
		await sleep(150);     // five frames, and nobody reading
		await dev.controlTransferOut(SETUP(1, 0));
		let got = null;
		const r = dev.transferIn(1, FRAME).then(function (x) { got = x; });
		await sleep(100);
		equal(got, null, "a read after 'off' does not get what was before it");
		bridge.frames = 3;
		await dev.controlTransferOut(SETUP(1, 1));
		await r;
		ok(bytes(got.data).equals(framePattern(0, FRAME)), "it gets the first frame of the new stream");
		await dev.controlTransferOut(SETUP(1, 0));
		// the cap: 200 frames at once, 128 fit
		bridge.frames = 200;
		await dev.controlTransferOut(SETUP(1, 1));
		await sleep(600);
		const first = await dev.transferIn(1, FRAME);
		const pattern = bytes(first.data);
		let k = -1;
		for (let i = 0; i < 200 && k < 0; i++) if (pattern.equals(framePattern(i, FRAME))) k = i;
		ok(k >= 200 - 128 - 1 && k <= 200 - 128 + 2, "the oldest went: the first read is frame " + k + " (of 200; about 72 expected)");
	} finally {
		p.stop();
		bridge.close();
	}
});

test("close() lets go, and the reads waiting reject", async function () {
	const bridge = await startBridge();
	bridge.frames = 0;
	const p = page(bridge);
	try {
		const dev = (await p.usb.getDevices())[0];
		await bringUp(dev);
		const read = dev.transferIn(1, FRAME).then(function () { return "resolved"; }, function (e) { return e.name; });
		await dev.close();
		equal(await read, "NetworkError", "rejected");
		await waitFor(function () { return bridge.commands.some(function (c) { return c.cmd === "usb_close"; }); }, "usb_close");
		equal(dev.opened, false, "closed");
		// the device is still the router's: it can be opened again
		await dev.open();
		ok(dev.opened, "reopened");
	} finally {
		p.stop();
		bridge.close();
	}
});

if (require.main === module) run("mayhem-usb.js: the stand-in for WebUSB").then(function (failed) { process.exit(failed ? 1 : 0); });
else module.exports = function () { return run("mayhem-usb.js: the stand-in for WebUSB"); };
