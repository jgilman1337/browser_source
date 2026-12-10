#!/bin/sh
# Dev SRT preview: one ffplay window. Idle slate writes the preview FIFO immediately.
# The SRT caller is copied as MPEG-TS bytes into that same FIFO only after the slate
# writer is stopped, so the listener port stays up and the two writers never overlap.
set -eu

LISTEN_URL="${SRT_LISTEN_URL:-srt://0.0.0.0:5000?mode=listener}"
RESTART_DELAY_SEC="${LISTEN_RESTART_DELAY_SEC:-0.2}"
RESTART_DELAY_MAX_SEC="${LISTEN_RESTART_DELAY_MAX_SEC:-2}"
LISTEN_IDLE_SLATE="${LISTEN_IDLE_SLATE:-1}"
LISTEN_IDLE_SIZE="${LISTEN_IDLE_SIZE:-1280x720}"
LISTEN_IDLE_FONT="${LISTEN_IDLE_FONT:-/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf}"
# Bytes of live MPEG-TS to see before swapping the slate out (~one GOP at typical bitrate).
LIVE_BYTES="${LISTEN_LIVE_BYTES:-262144}"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)

# Live-mode receiver flags so a brief preview stall drops late packets instead of
# filling the SRT buffer (that flood is "No room to store incoming packet").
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

mpegts_pipe=
ready_file=
go_file=
ffplay_pid=
idle_feed_pid=
relay_pid=

stop_idle_feed() {
	if [ -n "${idle_feed_pid:-}" ]; then
		kill "$idle_feed_pid" 2>/dev/null || true
		wait "$idle_feed_pid" 2>/dev/null || true
		idle_feed_pid=
	fi
}

stop_relay() {
	if [ -n "${relay_pid:-}" ]; then
		kill -- "-$relay_pid" 2>/dev/null || kill "$relay_pid" 2>/dev/null || true
		wait "$relay_pid" 2>/dev/null || true
		relay_pid=
	fi
}

stop_ffplay() {
	stop_idle_feed
	stop_relay
	if [ -n "${ffplay_pid:-}" ]; then
		kill "$ffplay_pid" 2>/dev/null || true
		wait "$ffplay_pid" 2>/dev/null || true
		ffplay_pid=
	fi
	if [ -n "${mpegts_pipe:-}" ]; then
		rm -f "$mpegts_pipe"
		mpegts_pipe=
	fi
	rm -f "${ready_file:-}" "${go_file:-}"
}

ensure_ffplay() {
	if [ -n "${ffplay_pid:-}" ] && kill -0 "$ffplay_pid" 2>/dev/null; then
		return
	fi
	mpegts_pipe=$(mktemp -u "/tmp/listen-srt.XXXXXX")
	mkfifo "$mpegts_pipe"
	set +e
	_play_loglevel="${FFPLAY_LOGLEVEL:-error}"
	ffplay -stats -loglevel "$_play_loglevel" -window_title "browser_source listen" \
		-probesize 2M -analyzeduration 1000000 -framedrop \
		-f mpegts -i "$mpegts_pipe" &
	ffplay_pid=$!
	set -e
}

start_idle_feed() {
	if [ "$LISTEN_IDLE_SLATE" = "0" ]; then
		return
	fi
	if [ -n "${idle_feed_pid:-}" ] && kill -0 "$idle_feed_pid" 2>/dev/null; then
		return
	fi
	_filter=$(idle_lavfi_filter "$port")
	_loglevel="${FFMPEG_LOGLEVEL:-warning}"
	set +e
	ffmpeg -y -nostdin -hide_banner -loglevel "$_loglevel" \
		-re -f lavfi -i "$_filter" \
		-f lavfi -i anullsrc=channel_layout=stereo:sample_rate=48000 \
		-map 0:v:0 -map 1:a:0 \
		-c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -r 30 \
		-c:a aac -b:a 64k -ac 2 -ar 48000 \
		-muxdelay 0 -mpegts_flags +initial_discontinuity -flush_packets 1 \
		-f mpegts "$mpegts_pipe" &
	idle_feed_pid=$!
	set -e
}

# Forwards SRT MPEG-TS to the preview FIFO after $GO exists. Discards until $READY is signaled.
start_relay() {
	_loglevel="${LISTEN_SRT_LOGLEVEL:-error}"
	_input=$(srt_input_url "$LISTEN_URL")
	rm -f "$ready_file" "$go_file"
	set +e
	setsid sh -c '
		set -o pipefail
		ffmpeg -nostdin -hide_banner -loglevel "$1" \
			-fflags +nobuffer+discardcorrupt \
			-probesize 1M -analyzeduration 500000 \
			-i "$2" \
			-c copy -f mpegts pipe:1 \
		| READY="$3" GO="$4" PREVIEW="$5" THRESHOLD="$6" bun "$7"
	' sh "$_loglevel" "$_input" "$ready_file" "$go_file" "$mpegts_pipe" "$LIVE_BYTES" \
		"$SCRIPT_DIR/listen-srt-forward.mjs" &
	relay_pid=$!
	set -e
}

preview_loop() {
	_backoff="$RESTART_DELAY_SEC"
	while kill -0 "$ffplay_pid" 2>/dev/null; do
		if [ "$LISTEN_IDLE_SLATE" != "0" ]; then
			start_idle_feed
		fi
		start_relay
		if [ "$LISTEN_IDLE_SLATE" = "0" ]; then
			: > "$go_file"
		fi
		if [ "$LISTEN_IDLE_SLATE" != "0" ]; then
			while kill -0 "$relay_pid" 2>/dev/null && [ ! -f "$ready_file" ]; do
				sleep 0.1
			done
			if [ -f "$ready_file" ]; then
				echo "[listen] SRT caller connected; switching preview to live" >&2
				stop_idle_feed
				: > "$go_file"
			fi
		fi
		set +e
		wait "$relay_pid"
		_status=$?
		set -e
		relay_pid=
		rm -f "$ready_file" "$go_file"
		stop_idle_feed
		if [ "$_status" -ne 0 ]; then
			echo "[listen] SRT session ended (${_status}); idle slate in ${_backoff}s..." >&2
		fi
		sleep "$_backoff"
		_backoff=$((_backoff * 2))
		if [ "$_backoff" -gt "$RESTART_DELAY_MAX_SEC" ]; then
			_backoff=$RESTART_DELAY_MAX_SEC
		fi
	done
}

cleanup() {
	stop_ffplay
	exit 0
}

trap cleanup INT TERM

port=$(listen_port)
if [ -z "$port" ]; then
	port=5000
fi

ready_file=$(mktemp "/tmp/listen-srt-ready.XXXXXX")
go_file=$(mktemp "/tmp/listen-srt-go.XXXXXX")
rm -f "$ready_file" "$go_file"

ensure_ffplay
echo "[listen] preview window open; SRT listener on ${LISTEN_URL}" >&2
preview_loop
