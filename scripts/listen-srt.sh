#!/bin/sh
# Dev SRT preview. One mpv window plays the slate, then loadfile swaps in the live
# MPEG-TS when a caller connects. Each swap is a new demuxer, so audio and video
# start clean. ffmpeg holds the SRT port the whole time and only opens the live
# FIFO after the caller is actually sending.
set -eu

LISTEN_URL="${SRT_LISTEN_URL:-srt://0.0.0.0:5000?mode=listener}"
RESTART_DELAY_SEC="${LISTEN_RESTART_DELAY_SEC:-0.5}"
LISTEN_IDLE_SLATE="${LISTEN_IDLE_SLATE:-1}"
LISTEN_IDLE_SIZE="${LISTEN_IDLE_SIZE:-1280x720}"
LISTEN_IDLE_FONT="${LISTEN_IDLE_FONT:-/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf}"

srt_input_url() {
	_url=$1
	_sep='?'
	case $_url in
	*\?*) _sep='&' ;;
	esac
	case $_url in
	*latency=*) ;;
	*) _url="${_url}${_sep}latency=200"; _sep='&' ;;
	esac
	case $_url in
	*tlpktdrop=*) ;;
	*) _url="${_url}${_sep}tlpktdrop=1"; _sep='&' ;;
	esac
	case $_url in
	*transtype=*) ;;
	*) _url="${_url}${_sep}transtype=live" ;;
	esac
	printf '%s' "$_url"
}

listen_port() {
	_port=$(printf '%s' "$LISTEN_URL" | sed -n 's/.*:\([0-9][0-9]*\)[^0-9].*/\1/p')
	if [ -z "$_port" ]; then
		printf '%s' "$LISTEN_URL" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p'
	else
		printf '%s' "$_port"
	fi
}

idle_lavfi_filter() {
	_port="$1"
	if [ -f "$LISTEN_IDLE_FONT" ]; then
		printf "color=c=#1e1e1e:s=%s:rate=30," "$LISTEN_IDLE_SIZE"
		printf "drawtext=fontfile=%s:text='No stream':fontsize=42:fontcolor=white:x=(w-text_w)/2:y=(h-text_h)/2-24," "$LISTEN_IDLE_FONT"
		printf "drawtext=fontfile=%s:text='Waiting for SRT caller on port %s':fontsize=26:fontcolor=#aaaaaa:x=(w-text_w)/2:y=(h-text_h)/2+28" "$LISTEN_IDLE_FONT" "$_port"
	else
		printf "color=c=#1e1e1e:s=%s:rate=30" "$LISTEN_IDLE_SIZE"
	fi
}

slate_fifo=
live_fifo=
live_log=
ipc_sock=
mpv_pid=
slate_pid=
live_pid=

stop_pid() {
	_pid=$1
	if [ -n "$_pid" ]; then
		kill "$_pid" 2>/dev/null || true
		wait "$_pid" 2>/dev/null || true
	fi
}

cleanup() {
	stop_pid "${slate_pid:-}"
	stop_pid "${live_pid:-}"
	stop_pid "${mpv_pid:-}"
	rm -f "${slate_fifo:-}" "${live_fifo:-}" "${live_log:-}" "${ipc_sock:-}"
	exit 0
}

mpv_load() {
	MPV_IPC="$ipc_sock" MPV_PATH="$1" bun -e '
const net = require("net");
const payload = JSON.stringify({ command: ["loadfile", process.env.MPV_PATH, "replace"] }) + "\n";
const sock = net.createConnection(process.env.MPV_IPC);
const timer = setTimeout(() => process.exit(1), 15000);
sock.on("connect", () => sock.write(payload));
sock.on("data", () => {
	clearTimeout(timer);
	sock.end();
	process.exit(0);
});
sock.on("error", () => process.exit(1));
'
}

ensure_mpv() {
	mpv --idle=yes --force-window=immediate --keep-open=yes \
		--profile=low-latency \
		--input-ipc-server="$ipc_sock" \
		--title="browser_source listen" \
		--force-media-title="browser_source listen" \
		--demuxer-lavf-format=mpegts \
		--demuxer-lavf-analyzeduration=1 \
		--demuxer-lavf-probesize=2000000 \
		--hwdec="${MPV_HWDEC:-no}" \
		--audio-buffer=0.2 \
		--msg-level=ffmpeg=error,ipc=no &
	mpv_pid=$!
	_tries=0
	while [ ! -S "$ipc_sock" ]; do
		if ! kill -0 "$mpv_pid" 2>/dev/null; then
			echo "[listen] mpv exited before it was ready" >&2
			exit 1
		fi
		_tries=$((_tries + 1))
		if [ "$_tries" -gt 100 ]; then
			echo "[listen] timed out waiting for mpv" >&2
			exit 1
		fi
		sleep 0.05
	done
}

show_slate() {
	if [ "$LISTEN_IDLE_SLATE" = "0" ]; then
		return
	fi
	_filter=$(idle_lavfi_filter "$port")
	ffmpeg -y -nostdin -hide_banner -loglevel error \
		-re -f lavfi -i "$_filter" \
		-f lavfi -i anullsrc=channel_layout=stereo:sample_rate=48000 \
		-map 0:v:0 -map 1:a:0 \
		-c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -r 30 \
		-c:a aac -b:a 64k -ac 2 -ar 48000 \
		-muxdelay 0 -flush_packets 1 \
		-f mpegts "$slate_fifo" >/dev/null 2>&1 &
	slate_pid=$!
	mpv_load "$slate_fifo"
}

# Blocks until the caller disconnects. ffmpeg accepts SRT before it opens the FIFO.
# stderr is line-buffered so "Input #0" is visible before ffmpeg blocks on the FIFO.
play_caller() {
	: > "$live_log"
	stdbuf -eL ffmpeg -y -nostdin -hide_banner -loglevel info \
		-fflags +discardcorrupt \
		-i "$(srt_input_url "$LISTEN_URL")" \
		-c copy -f mpegts "$live_fifo" >"$live_log" 2>&1 &
	live_pid=$!
	while kill -0 "$live_pid" 2>/dev/null; do
		if ! kill -0 "$mpv_pid" 2>/dev/null; then
			stop_pid "$live_pid"
			live_pid=
			return 1
		fi
		if grep -q "Input #0" "$live_log" 2>/dev/null; then
			echo "[listen] SRT caller connected" >&2
			mpv_load "$live_fifo"
			stop_pid "${slate_pid:-}"
			slate_pid=
			set +e
			wait "$live_pid"
			set -e
			live_pid=
			return 0
		fi
		sleep 0.1
	done
	set +e
	wait "$live_pid"
	_status=$?
	set -e
	live_pid=
	echo "[listen] SRT listener exited (${_status}) before a caller connected" >&2
	tail -n 20 "$live_log" >&2 || true
	return 2
}

trap cleanup INT TERM

port=$(listen_port)
if [ -z "$port" ]; then
	port=5000
fi

slate_fifo=$(mktemp -u "/tmp/listen-srt-slate.XXXXXX")
live_fifo=$(mktemp -u "/tmp/listen-srt-live.XXXXXX")
ipc_sock=$(mktemp -u "/tmp/listen-srt-ipc.XXXXXX")
live_log=$(mktemp "/tmp/listen-srt-live.XXXXXX.log")
mkfifo "$slate_fifo"
mkfifo "$live_fifo"

ensure_mpv
echo "[listen] preview window open; SRT listener on ${LISTEN_URL}" >&2

while kill -0 "$mpv_pid" 2>/dev/null; do
	if ! kill -0 "$mpv_pid" 2>/dev/null; then
		break
	fi
	show_slate
	set +e
	play_caller
	_rc=$?
	set -e
	stop_pid "${slate_pid:-}"
	slate_pid=
	if [ "$_rc" -eq 1 ] || ! kill -0 "$mpv_pid" 2>/dev/null; then
		break
	fi
	if [ "$_rc" -eq 0 ]; then
		echo "[listen] caller gone; slate again in ${RESTART_DELAY_SEC}s" >&2
	fi
	sleep "$RESTART_DELAY_SEC"
done

cleanup
