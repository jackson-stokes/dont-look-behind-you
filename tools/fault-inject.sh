#!/bin/sh
# Injects one fault into a running dlby tree and records a marker for
# tools/soak-check.py. Never deployed. Usage: fault-inject.sh <kind>
#
#   hub_segv           kill -SEGV fuse-hub     crash: super sees SIGCHLD, restarts it
#   sonar_stop         kill -STOP cap-sonar    hang: super's heartbeat timeout, KILL, restart
#   store_kill         kill -KILL store        crash: store restarts, a GAP in the log
#   unplug_radar       pull the right radar's data wire (replug_radar: put it back)
#   unplug_radar_left  pull the left radar's data wire  (replug_radar_left)
#   unplug_sonar       pull the sonar's ECHO wire        (replug_sonar)
#
# The marker is written before the fault, so it always precedes its effects:
#   $FAULTS_FILE set   appends "<epoch.us> inject=<kind> target=<name> pid=<pid>"
#   otherwise          logger -t dlby-fault "inject=<kind> target=<name> pid=<pid>"
#                      (into the journal, next to the soak's log)
# The target pid is $PID if given (tools/soakcheck.sh), else `pgrep -x <name>`,
# which must find exactly one process.
#
# unplug_* / replug_* are done by a person: the script writes the marker, then
# says to pull or replug the wire NOW. Pull the data wire only, never a module's
# 5 V: a power glitch could reset the Pi. With $UNPLUG_SIGNAL set (fake sensors,
# tools/soakcheck.sh) it sends that signal to the fake sender instead.
#
# Exit: 0 done, 64 usage, 69 target not found or not unique, 70 marker or signal failed.
set -u

usage() {
	echo "usage: fault-inject.sh hub_segv|sonar_stop|store_kill|unplug_radar|replug_radar|unplug_radar_left|replug_radar_left|unplug_sonar|replug_sonar" >&2
	exit 64
}

[ $# -eq 1 ] || usage
kind=$1
sig=""
wire=""
case $kind in
hub_segv) target=fuse-hub sig=SEGV ;;
sonar_stop) target=cap-sonar sig=STOP ;;
store_kill) target=store sig=KILL ;;
unplug_radar | replug_radar) target=cap-radar wire="right radar's data (TX) wire" ;;
unplug_radar_left | replug_radar_left) target=cap-radar-left wire="left radar's data (TX) wire" ;;
unplug_sonar | replug_sonar) target=cap-sonar wire="sonar's ECHO wire" ;;
*) usage ;;
esac

if [ -n "${PID:-}" ]; then
	pid=$PID
else
	pids=$(pgrep -x "$target")
	n=$(echo "$pids" | grep -c '[0-9]')
	if [ "$n" -ne 1 ]; then
		echo "fault-inject: found $n processes named $target, want exactly 1:" $pids >&2
		exit 69
	fi
	pid=$pids
fi
kill -0 "$pid" 2>/dev/null || { echo "fault-inject: no process $pid ($target)" >&2; exit 69; }

marker="inject=$kind target=$target pid=$pid"
if [ -n "${FAULTS_FILE:-}" ]; then
	echo "$(date +%s.%6N) $marker" >>"$FAULTS_FILE" ||
		{ echo "fault-inject: cannot write $FAULTS_FILE" >&2; exit 70; }
else
	logger -t dlby-fault "$marker" || { echo "fault-inject: logger failed" >&2; exit 70; }
fi

if [ -n "$sig" ]; then
	kill "-$sig" "$pid" || { echo "fault-inject: kill -$sig $pid failed" >&2; exit 70; }
	echo "fault-inject: $marker (sent SIG$sig at $(date -u +%H:%M:%SZ))"
elif [ -n "${UNPLUG_SIGNAL:-}" ]; then
	kill "-$UNPLUG_SIGNAL" "$pid" || { echo "fault-inject: kill -$UNPLUG_SIGNAL $pid failed" >&2; exit 70; }
	echo "fault-inject: $marker (fake: sent SIG$UNPLUG_SIGNAL)"
else
	case $kind in
	unplug_*) echo ">>> Pull the $wire NOW. ($marker, $(date -u +%H:%M:%SZ))" ;;
	replug_*) echo ">>> Plug the $wire back in NOW. ($marker, $(date -u +%H:%M:%SZ))" ;;
	esac
fi

case $kind in
hub_segv) echo "watch for: child_exit name=fuse-hub signal=SEGV, child_restart, first_heartbeat name=fuse-hub, healthy" ;;
sonar_stop) echo "watch for (about 5 s later): heartbeat_lost name=cap-sonar, child_kill, child_restart, sensor_up name=sonar, healthy" ;;
store_kill) echo "watch for: child_exit name=store signal=KILL, first_heartbeat name=store, store_back" ;;
unplug_radar) echo "watch for (about 3 s later): degraded lost=radar; then nothing restarts until replug_radar" ;;
unplug_radar_left) echo "watch for (about 3 s later): degraded lost=radar_left; then nothing restarts until replug_radar_left" ;;
unplug_sonar) echo "watch for: degraded lost=sonar; then nothing restarts until replug_sonar" ;;
replug_radar) echo "watch for: sensor_up name=radar, healthy" ;;
replug_radar_left) echo "watch for: sensor_up name=radar_left, healthy" ;;
replug_sonar) echo "watch for: sensor_up name=sonar, healthy" ;;
esac
