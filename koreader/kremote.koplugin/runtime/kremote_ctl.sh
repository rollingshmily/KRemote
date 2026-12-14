#!/bin/sh
# KRemote Daemon Control Script (BusyBox ash / POSIX sh compatible)
set -eu

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export PATH

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PLUGIN_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
PLUGINS_PARENT=$(cd "$PLUGIN_DIR/.." && pwd)
KOREADER_ROOT=$(cd "$PLUGINS_PARENT/.." && pwd)
DEFAULT_DATA_DIR="$KOREADER_ROOT/settings/kremote"
DATA_DIR="${KREMOTE_DATA_DIR:-$DEFAULT_DATA_DIR}"
RUN_DIR="/tmp/kremote_run"
BIN_SRC="$SCRIPT_DIR/bin/kremote"
BIN_RUN="$RUN_DIR/kremote"
PID_FILE="$RUN_DIR/kremote.pid"
STOPPING_FILE="$RUN_DIR/kremote.stopping"
BT_OP_PID_FILE="$RUN_DIR/kremote.btop.pid"
LOG_FILE="$RUN_DIR/kremote.log"
ERR_LOG_FILE="$RUN_DIR/kremote.err.log"
CFG_DEFAULT="$SCRIPT_DIR/config.default.json"
CFG_FILE="${KREMOTE_CONFIG:-$DATA_DIR/config.json}"
LOG_MAX_BYTES=65536

mkdir -p "$RUN_DIR"

ensure_config() {
	mkdir -p "$DATA_DIR"
	if [ "$DATA_DIR" != "$SCRIPT_DIR" ]; then
		for fname in config.json pairing_keys.json gatt_cache.json kremote.log; do
			if [ ! -f "$DATA_DIR/$fname" ] && [ -f "$SCRIPT_DIR/$fname" ]; then
				cp -f "$SCRIPT_DIR/$fname" "$DATA_DIR/$fname.tmp" 2>/dev/null && mv -f "$DATA_DIR/$fname.tmp" "$DATA_DIR/$fname" 2>/dev/null || true
			fi
		done
	fi
	if [ ! -f "$CFG_FILE" ] && [ -f "$CFG_DEFAULT" ]; then
		cp -f "$CFG_DEFAULT" "$CFG_FILE"
	fi
}

binary_needs_sync() {
	if [ ! -x "$BIN_RUN" ]; then
		return 0
	fi
	if command -v cmp >/dev/null 2>&1; then
		if ! cmp -s "$BIN_SRC" "$BIN_RUN" 2>/dev/null; then
			return 0
		fi
		return 1
	fi
	src_sz=$(wc -c <"$BIN_SRC" 2>/dev/null | tr -d '[:space:]')
	run_sz=$(wc -c <"$BIN_RUN" 2>/dev/null | tr -d '[:space:]')
	if [ "$src_sz" != "$run_sz" ] || [ "$BIN_SRC" -nt "$BIN_RUN" ]; then
		return 0
	fi
	return 1
}

sync_binary() {
	if [ ! -f "$BIN_SRC" ]; then
		printf 'missing binary: %s\n' "$BIN_SRC" >&2
		return 1
	fi
	if binary_needs_sync; then
		cp -f "$BIN_SRC" "$BIN_RUN.tmp"
		chmod 755 "$BIN_RUN.tmp"
		mv -f "$BIN_RUN.tmp" "$BIN_RUN"
	fi
}

trim_log() {
	for lf in "$LOG_FILE" "$ERR_LOG_FILE"; do
		if [ -f "$lf" ]; then
			cur_sz=$(wc -c <"$lf" 2>/dev/null | tr -d '[:space:]')
			case "$cur_sz" in
				''|*[!0-9]*) continue ;;
			esac
			if [ "$cur_sz" -gt "$LOG_MAX_BYTES" ] 2>/dev/null; then
				tail -n 200 "$lf" >"$lf.tmp" 2>/dev/null && mv -f "$lf.tmp" "$lf" || true
			fi
		fi
	done
}

sleep_100ms() {
	if usleep 100000 2>/dev/null; then
		return 0
	fi
	if sleep 0.1 2>/dev/null; then
		return 0
	fi
	sleep 1
	return 1
}

read_pid() {
	if [ -f "$PID_FILE" ]; then
		p=$(tr -d '[:space:]' <"$PID_FILE" 2>/dev/null || true)
		case "$p" in
			''|*[!0-9]*) return 1 ;;
		esac
		if kill -0 "$p" 2>/dev/null; then
			printf '%s' "$p"
			return 0
		fi
		rm -f "$PID_FILE"
	fi
	return 1
}

close_inherited_fds() {
	if [ -d /proc/self/fd ]; then
		for fd_path in /proc/self/fd/*; do
			fd="${fd_path##*/}"
			case "$fd" in
				''|*[!0-9]*|0|1|2) continue ;;
			esac
			eval "exec ${fd}>&-" 2>/dev/null || true
		done
	fi
}

stop_pending_bt_op() {
	if [ -f "$BT_OP_PID_FILE" ]; then
		bp=$(tr -d '[:space:]' <"$BT_OP_PID_FILE" 2>/dev/null || true)
		case "$bp" in
			''|*[!0-9]*) ;;
			*)
				if kill -0 "$bp" 2>/dev/null; then
					kill -TERM "$bp" 2>/dev/null || true
					bk=0
					while [ "$bk" -lt 10 ] && kill -0 "$bp" 2>/dev/null; do
						sleep_100ms || bk=$((bk + 9))
						bk=$((bk + 1))
					done
					kill -KILL "$bp" 2>/dev/null || true
				fi
				;;
		esac
		rm -f "$BT_OP_PID_FILE"
	fi
}

do_start() {
	if p=$(read_pid); then
		if [ -f "$BIN_SRC" ] && binary_needs_sync; then
			do_stop 40 >/dev/null 2>&1 || true
		else
			printf 'already running pid=%s\n' "$p"
			return 0
		fi
	fi
	# Cancel any cold-start background bt-off/bt-restore helper so it cannot turn BT off after daemon starts.
	stop_pending_bt_op
	# A previous fast stop may still be releasing /dev/stpbt: wait briefly, then force it out.
	if [ -f "$STOPPING_FILE" ]; then
		op=$(tr -d '[:space:]' <"$STOPPING_FILE" 2>/dev/null || true)
		case "$op" in
			''|*[!0-9]*) ;;
			*)
				k=0
				while [ "$k" -lt 30 ] && kill -0 "$op" 2>/dev/null; do
					sleep_100ms || k=$((k + 9))
					k=$((k + 1))
				done
				if kill -0 "$op" 2>/dev/null; then
					kill -KILL "$op" 2>/dev/null || true
					sleep_100ms || true
					sleep_100ms || true
				fi
				;;
		esac
		rm -f "$STOPPING_FILE"
	fi
	ensure_config
	sync_binary
	trim_log

	(
		trap '' HUP
		close_inherited_fds
		exec "$BIN_RUN" --daemon --config "$CFG_FILE"
	) </dev/null >/dev/null 2>>"$ERR_LOG_FILE" &
	new_pid=$!
	printf '%s\n' "$new_pid" >"$PID_FILE"

	# Brief wait to confirm process stayed alive
	i=0
	while [ "$i" -lt 10 ]; do
		if ! kill -0 "$new_pid" 2>/dev/null; then
			rm -f "$PID_FILE"
			printf 'failed to start (see %s)\n' "$ERR_LOG_FILE" >&2
			return 1
		fi
		if [ "$i" -ge 2 ]; then
			break
		fi
		if sleep_100ms; then
			i=$((i + 1))
		else
			i=$((i + 4))
		fi
	done
	printf 'started pid=%s\n' "$new_pid"
}

# do_stop [wait_ticks]
#   Called from KOReader's single UI thread: by default wait at most 3 x 100ms, then finish the
#   (possibly slow: BLE disconnect + btmanagerd restore) shutdown in a detached background subshell
#   so KOReader never freezes. `restart` passes a long wait so the new daemon never races the old one.
sync_log_snapshot() {
	if [ -f "$LOG_FILE" ]; then
		mkdir -p "$DATA_DIR" 2>/dev/null || true
		tail -n 220 "$LOG_FILE" >"$DATA_DIR/kremote.log.tmp" 2>/dev/null && mv -f "$DATA_DIR/kremote.log.tmp" "$DATA_DIR/kremote.log" 2>/dev/null || true
	fi
}

do_stop() {
	max_ticks="${1:-3}"
	p=$(read_pid || true)
	if [ -z "$p" ]; then
		# Also clean any stray kremote instance started manually
		if command -v pgrep >/dev/null 2>&1; then
			p=$(pgrep -f "$BIN_RUN" 2>/dev/null | head -n 1 || true)
		fi
	fi
	if [ -z "$p" ]; then
		rm -f "$PID_FILE"
		sync_log_snapshot
		printf 'stopped\n'
		return 0
	fi

	kill -TERM "$p" 2>/dev/null || true
	i=0
	while [ "$i" -lt "$max_ticks" ]; do
		if ! kill -0 "$p" 2>/dev/null; then
			rm -f "$PID_FILE"
			sync_log_snapshot
			printf 'stopped\n'
			return 0
		fi
		if sleep_100ms; then
			i=$((i + 1))
		else
			i=$((i + 10))
		fi
	done

	if [ "$max_ticks" -le 3 ]; then
		printf '%s\n' "$p" >"$STOPPING_FILE"
		rm -f "$PID_FILE"
		# Detached reaper: give the daemon up to ~6s to release /dev/stpbt & power off / restore BT.
		(
			trap '' HUP
			close_inherited_fds
			j=0
			while [ "$j" -lt 60 ] && kill -0 "$p" 2>/dev/null; do
				sleep_100ms || j=$((j + 9))
				j=$((j + 1))
			done
			kill -KILL "$p" 2>/dev/null || true
			sync_log_snapshot
			cur=$(tr -d '[:space:]' <"$STOPPING_FILE" 2>/dev/null || true)
			if [ "$cur" = "$p" ]; then
				rm -f "$STOPPING_FILE"
			fi
		) </dev/null >/dev/null 2>&1 &
		printf 'stopped (finishing in background)\n'
		return 0
	fi

	kill -KILL "$p" 2>/dev/null || true
	rm -f "$PID_FILE"
	sync_log_snapshot
	printf 'stopped (forced)\n'
}

do_status() {
	if p=$(read_pid); then
		printf 'running pid=%s\n' "$p"
		return 0
	fi
	printf 'stopped\n'
	return 1
}

do_check_bt() {
	sync_binary
	exec "$BIN_RUN" --check-bt --config "$CFG_FILE"
}

do_bt_off() {
	if read_pid >/dev/null 2>&1; then
		printf 'skipped (daemon running)\n'
		return 0
	fi
	stop_pending_bt_op
	sync_binary
	(
		trap '' HUP
		close_inherited_fds
		"$BIN_RUN" --bt-off >/dev/null 2>>"$ERR_LOG_FILE" || true
		rm -f "$BT_OP_PID_FILE"
	) </dev/null >/dev/null 2>&1 &
	printf '%s\n' "$!" >"$BT_OP_PID_FILE"
	printf 'bt-off scheduled\n'
}

do_bt_restore() {
	if read_pid >/dev/null 2>&1; then
		printf 'skipped (daemon running)\n'
		return 0
	fi
	stop_pending_bt_op
	sync_binary
	(
		trap '' HUP
		close_inherited_fds
		"$BIN_RUN" --bt-restore >/dev/null 2>>"$ERR_LOG_FILE" || true
		rm -f "$BT_OP_PID_FILE"
	) </dev/null >/dev/null 2>&1 &
	printf '%s\n' "$!" >"$BT_OP_PID_FILE"
	printf 'bt-restore scheduled\n'
}

cmd="${1:-status}"
case "$cmd" in
    lan-input)
        sync_binary
        exec "$BIN_RUN" --lan-input
        ;;
    ai-stdio)
        sync_binary
        exec "$BIN_RUN" --ai-stdio
        ;;
	start) do_start ;;
	stop) do_stop ;;
	restart) do_stop 40; do_start ;;
	status) do_status ;;
	check-bt) do_check_bt ;;
	bt-off) do_bt_off ;;
	bt-restore) do_bt_restore ;;
	*)
		printf 'Usage: %s {start|stop|restart|status|ai-stdio|lan-input|check-bt|bt-off|bt-restore}\n' "$0" >&2
		exit 2
		;;
esac
