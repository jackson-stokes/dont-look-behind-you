#!/bin/sh
# make soakcheck: a miniature of the 48 h soak (DESIGN.md §6). Never deployed.
# Usage: soakcheck.sh <builddir>
#
# Runs dlby-super and its children for $SOAK_S seconds, injects $FAULTS with
# tools/fault-inject.sh, stops the tree with SIGTERM, then checks the log with
# tools/soak-check.py. Everything lands in $SOAK_OUT:
#   soak.log    every line, stamped by dlby-stamp (same shape as the journal)
#   faults.log  the fault markers        logcat.txt  dlby-logcat's summary
#   check.txt   the checker's output     log/, lat/  the store log, latency dumps
#
#   SOAK_S         run length, seconds (default 3600)
#   DLBY_REPORT_S  report period (default 120: 30 an hour, so even a child
#                  restarted mid-run has enough samples for the strict check)
#   SOAK_STRICT    1 (default): soak-check.py --strict, nothing passes unjudged;
#                  0 only for runs too short to judge every process (soak_e2e)
#   FAULTS         kinds in order (default "hub_segv sonar_stop store_kill");
#                  unplug_X needs its replug_X later in the list
#   FAULT_AT       seconds for each fault (default: evenly spaced)
#   SENSORS        fake (default): fake-sensors as cap-*, no GPIO, SCHED_OTHER
#                  real: the real capture binaries and GPIO (on the Pi, as root;
#                  refuses while dlby.service is active)
#   SOAK_OUT       output directory (default <builddir>/soak/<UTC time>)
#
# The fusion mode is deploy/soak.conf's DLBY_FUSE_RADAR unless set, so the
# rehearsal runs what the soak will; empty or unknown is refused. A failed
# fault injection stops the run. Missing latency dumps fail it.
# Exit: the checker's (0 = pass), 1 if the dumps are missing; 64 usage, 70 setup.
set -u
[ $# -eq 1 ] || { echo "usage: soakcheck.sh <builddir>" >&2; exit 64; }
B=$(cd "$1" && pwd) || exit 64
R=$(cd "$(dirname "$0")/.." && pwd) || exit 70
SOAK_S=${SOAK_S:-3600}
REPORT_S=${DLBY_REPORT_S:-120}
STRICT=${SOAK_STRICT:-1}
FAULTS=${FAULTS:-hub_segv sonar_stop store_kill}
SENSORS=${SENSORS:-fake}
OUT=${SOAK_OUT:-$B/soak/$(date -u +%Y%m%dT%H%M%SZ)}
KIDS="store fuse-hub alert cap-radar cap-radar-left cap-sonar"
super=""
stamper=""

die() {
	echo "soakcheck: $*" >&2
	exit 70
}

case $SENSORS in
fake | real) ;;
*) echo "soakcheck: SENSORS=$SENSORS, want fake or real" >&2; exit 64 ;;
esac
if [ "$SENSORS" = real ] && command -v systemctl >/dev/null 2>&1 &&
	systemctl is-active --quiet dlby 2>/dev/null; then
	die "dlby.service is running; stop it first: sudo systemctl stop dlby"
fi

nf=$(echo $FAULTS | wc -w)
if [ -n "${FAULT_AT:-}" ]; then
	[ "$(echo $FAULT_AT | wc -w)" -eq "$nf" ] || die "FAULT_AT has $(echo $FAULT_AT | wc -w) times for $nf faults"
	at=$FAULT_AT
else
	at=""
	i=1
	for f in $FAULTS; do
		at="$at $((SOAK_S * i / (nf + 1)))"
		i=$((i + 1))
	done
fi
# Faults the checker counts: an unplug and its replug are one.
counted=0
for f in $FAULTS; do
	case $f in replug_*) ;; *) counted=$((counted + 1)) ;; esac
done

T=$(mktemp -d /tmp/dlby-soak-XXXXXX) || die "mktemp"
mkdir -p "$OUT/log" "$OUT/lat" "$T/bin" || die "mkdir $OUT"
LOG="$OUT/soak.log"
FAULTS_FILE="$OUT/faults.log"
: >"$FAULTS_FILE" || die "cannot write $FAULTS_FILE"

pids_in_log() {
	sed -n 's/^[0-9.]* dlby-super\[[0-9]*\] I child_start name=[^ ]* pid=\([0-9]*\).*/\1/p' "$LOG" 2>/dev/null
}

cleanup() {
	[ -n "$super" ] && kill -KILL "$super" 2>/dev/null
	for p in $(pids_in_log); do
		kill -KILL "$p" 2>/dev/null
	done
	[ -n "$stamper" ] && kill "$stamper" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

pid_of() {
	sed -n "s/^[0-9.]* dlby-super\[[0-9]*\] I child_start name=$1 pid=\([0-9]*\).*/\1/p" "$LOG" | tail -n 1
}

for n in store fuse-hub alert; do
	ln -s "$B/$n" "$T/bin/$n" || die "symlink $n"
done
if [ "$SENSORS" = fake ]; then
	for n in cap-radar cap-radar-left cap-sonar; do
		ln -s "$B/tools/fake-sensors" "$T/bin/$n" || die "symlink $n"
	done
	export FAKE_PASS_S=${FAKE_PASS_S:-12} DLBY_ALERT_CHIP=${DLBY_ALERT_CHIP:-none}
	export DLBY_SCHED=${DLBY_SCHED:-other} UNPLUG_SIGNAL=USR1
else
	ln -s "$B/cap-radar" "$T/bin/cap-radar" || die "symlink cap-radar"
	ln -s "$B/cap-radar" "$T/bin/cap-radar-left" || die "symlink cap-radar-left"
	ln -s "$B/cap-sonar" "$T/bin/cap-sonar" || die "symlink cap-sonar"
fi
# fuse-hub reads an empty DLBY_FUSE_RADAR as "tracks" without a word, so an
# empty or unknown mode is refused here rather than run by accident.
if [ -z "${DLBY_FUSE_RADAR:-}" ]; then
	DLBY_FUSE_RADAR=$(sed -n 's/^Environment=DLBY_FUSE_RADAR=//p' "$R/deploy/soak.conf")
fi
case $DLBY_FUSE_RADAR in
tracks | presence) ;;
"") die "no fusion mode: deploy/soak.conf has no Environment=DLBY_FUSE_RADAR= line" ;;
*) die "fusion mode '$DLBY_FUSE_RADAR', want tracks or presence" ;;
esac
export DLBY_FUSE_RADAR DLBY_REPORT_S="$REPORT_S" DLBY_BIN_DIR="$T/bin"
export DLBY_RUN_DIR="$T/run" DLBY_LOG_DIR="$OUT/log" DLBY_LAT_DIR="$OUT/lat"

mkfifo "$T/out" || die "mkfifo"
"$B/tools/dlby-stamp" <"$T/out" >"$LOG" &
stamper=$!
"$B/dlby-super" >"$T/out" 2>&1 &
super=$!
start=$(date +%s)
echo "soakcheck: $SENSORS sensors, ${SOAK_S}s, reports every ${REPORT_S}s, faults:$(
	set -- $at; for f in $FAULTS; do printf ' %s@%ss' "$f" "$1"; shift; done) -> $OUT"

# wait_until <seconds since start>; fails if super died.
wait_until() {
	while [ $(($(date +%s) - start)) -lt "$1" ]; do
		kill -0 "$super" 2>/dev/null || return 1
		sleep 1
	done
}

set -- $at
for f in $FAULTS; do
	wait_until "$1" || die "dlby-super died before ${1}s; see $LOG"
	shift
	case $f in
	hub_segv) t=fuse-hub ;;
	store_kill) t=store ;;
	sonar_stop | unplug_sonar | replug_sonar) t=cap-sonar ;;
	unplug_radar_left | replug_radar_left) t=cap-radar-left ;;
	unplug_radar | replug_radar) t=cap-radar ;;
	*) die "unknown fault $f" ;;
	esac
	p=$(pid_of "$t")
	[ -n "$p" ] || die "$t has no pid in the log"
	# Its own exit code, not a pipeline's: a failed injection stops the run.
	FAULTS_FILE=$FAULTS_FILE PID=$p sh "$R/tools/fault-inject.sh" "$f" >"$T/inject.out" 2>&1
	frc=$?
	if [ "$frc" -ne 0 ]; then
		cat "$T/inject.out" >&2
		die "fault-inject $f exited $frc"
	fi
	sed -n 1p "$T/inject.out"
done
wait_until "$SOAK_S" || die "dlby-super died before the end; see $LOG"

kill -TERM "$super" || die "dlby-super already gone"
wait "$super"
rc=$?
super=""
wait "$stamper"
stamper=""
echo "soakcheck: dlby-super exited $rc"
"$B/tools/dlby-logcat" "$OUT/log" >"$OUT/logcat.txt" 2>&1 ||
	echo "soakcheck: dlby-logcat exited $? (the checker will say why)"
python3 "$R/tools/soak-check.py" --log "$LOG" --faults "$FAULTS_FILE" --logcat "$OUT/logcat.txt" \
	--report-s "$REPORT_S" --min-faults "$counted" $([ "$STRICT" = 0 ] || echo --strict) \
	${SOAK_CHECK_ARGS:-} >"$OUT/check.txt" 2>&1
rc=$?
cat "$OUT/check.txt"
# The latency dumps are evidence too (EVALUATION.md): each process that exited
# cleanly writes its .hist files into $OUT/lat; a failed write is logged.
nhist=$(find "$OUT/lat" -name '*.hist' -size +0 | wc -l)
if [ "$nhist" -eq 0 ] || grep -q ' W lat_dump_failed ' "$LOG"; then
	echo "soakcheck: FAIL: latency dumps missing ($nhist .hist files in $OUT/lat)"
	grep ' W lat_dump_failed ' "$LOG"
	[ "$rc" -eq 0 ] && rc=1
else
	echo "soakcheck: latency dumps: $nhist .hist files in $OUT/lat"
fi
echo "soakcheck: evidence in $OUT"
exit "$rc"
