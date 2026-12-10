// Reads MPEG-TS from stdin (the SRT relay) and never blocks that read.
// Bytes are discarded until READY is signaled and GO exists. After that, only
// whole 188-byte packets are written, starting at a keyframe when one shows up.
// A short write used to split packets and the player decoded garbage with no audio.
import fs from "fs";

const TS_PACKET = 188;
const readyPath = process.env.READY;
const goPath = process.env.GO;
const previewPath = process.env.PREVIEW;
const threshold = Number(process.env.THRESHOLD || 262144);
const stashMax = Number(process.env.STASH_MAX || 1024 * 1024);
const keyframeWaitMs = Number(process.env.KEYFRAME_WAIT_MS || 2000);

let state = "discard";
let bytes = 0;
let fd = null;
let pending = Buffer.alloc(0);
let out = Buffer.alloc(0);
let incoming = Buffer.alloc(0);
let liveAt = 0;
let sawKeyframe = false;

function openPreview() {
	fd = fs.openSync(previewPath, fs.constants.O_WRONLY | fs.constants.O_NONBLOCK);
}

function packetIsRandomAccess(packet) {
	if (packet.length < 6 || packet[0] !== 0x47) {
		return false;
	}
	const adaptation = (packet[3] >> 4) & 0x3;
	if (adaptation !== 2 && adaptation !== 3) {
		return false;
	}
	if (packet[4] < 1) {
		return false;
	}
	return (packet[5] & 0x40) !== 0;
}

function queuePackets(block) {
	incoming = incoming.length === 0 ? Buffer.from(block) : Buffer.concat([incoming, block]);
	if (incoming.length <= stashMax) {
		return;
	}
	let drop = incoming.length - stashMax;
	drop -= drop % TS_PACKET;
	if (drop > 0) {
		incoming = incoming.subarray(drop);
	}
}

function flush() {
	if (fd === null) {
		return;
	}
	if (out.length === 0 && incoming.length > 0) {
		out = incoming;
		incoming = Buffer.alloc(0);
	}
	if (out.length === 0) {
		return;
	}
	try {
		const wrote = fs.writeSync(fd, out);
		if (wrote > 0) {
			out = out.subarray(wrote);
		}
	} catch (err) {
		if (err && (err.code === "EAGAIN" || err.code === "EWOULDBLOCK")) {
			return;
		}
		if (err && err.code === "EPIPE") {
			process.exit(0);
		}
		throw err;
	}
}

function takeAligned(chunk) {
	pending = pending.length === 0 ? chunk : Buffer.concat([pending, chunk]);
	if (pending.length < TS_PACKET) {
		return Buffer.alloc(0);
	}
	let start = 0;
	if (pending[0] !== 0x47) {
		const syncAt = pending.indexOf(0x47);
		if (syncAt < 0) {
			pending = pending.subarray(Math.max(0, pending.length - (TS_PACKET - 1)));
			return Buffer.alloc(0);
		}
		start = syncAt;
	}
	const available = pending.length - start;
	const whole = available - (available % TS_PACKET);
	if (whole < TS_PACKET) {
		pending = pending.subarray(start);
		return Buffer.alloc(0);
	}
	const block = pending.subarray(start, start + whole);
	pending = pending.subarray(start + whole);
	return block;
}

function packetsAfterKeyframe(block) {
	if (sawKeyframe) {
		return block;
	}
	const waited = Date.now() - liveAt;
	for (let offset = 0; offset + TS_PACKET <= block.length; offset += TS_PACKET) {
		const packet = block.subarray(offset, offset + TS_PACKET);
		if (packetIsRandomAccess(packet) || waited >= keyframeWaitMs) {
			sawKeyframe = true;
			return block.subarray(offset);
		}
	}
	if (waited >= keyframeWaitMs) {
		sawKeyframe = true;
		return block;
	}
	return null;
}

process.stdin.on("data", (chunk) => {
	if (state === "discard") {
		bytes += chunk.length;
		if (bytes >= threshold) {
			fs.writeFileSync(readyPath, "1");
			state = "wait";
		}
		return;
	}
	if (state === "wait") {
		if (!fs.existsSync(goPath)) {
			return;
		}
		openPreview();
		liveAt = Date.now();
		state = "live";
	}
	const aligned = takeAligned(chunk);
	if (aligned.length === 0) {
		flush();
		return;
	}
	const playable = packetsAfterKeyframe(aligned);
	if (playable && playable.length > 0) {
		queuePackets(playable);
	}
	flush();
});

process.stdin.on("end", () => {
	process.exit(0);
});
