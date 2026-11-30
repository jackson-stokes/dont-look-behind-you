#!/bin/sh
# make memcheck: valgrind over the plain (shipped, -O2 -g) build. Usage: memcheck_e2e.sh <builddir>
#
#   1. every unit test under valgrind
#   2. the supervised tree under valgrind (~30 s): dlby-super, store, fuse-hub,
#      alert (no GPIO) and fake-sensors in pass mode as the three cap-*; fuse-hub,
#      store and alert KILLed and restarted mid-run; then TERM, and dlby-logcat
#   3. the real cap-radar / cap-radar-left (fake-ld2451 ptys) and every capture
#      missing-device exit-78 path under valgrind
#
# A log passes when it has an ERROR SUMMARY (no summary: valgrind was killed before
# it reported), every fd open at exit was inherited (fd 0-2, and fd 3, super's
# heartbeat socket), and the error count is exactly the inherited-fd entries.
# Valgrind >= 3.24 counts an inherited fd still open as an error it can't
# suppress; older ones don't; probed once below, so the check means the same on
# both. Definite and indirect leaks count as errors (--errors-for-leak-kinds).
# The three KILLed instances can't report a summary; they're checked for error
# records printed while they ran.
#
# DLBY_SCHED=other: no SCHED_FIFO under valgrind. Not part of `make test`: valgrind
# is needed, and its absence is a FAIL, never a skip.
set -u
B=$(cd "$1" && pwd) || exit 1
T=$(mktemp -d /tmp/dlby-memcheck-XXXXXX) || exit 1
KIDS="store fuse-hub alert cap-radar cap-radar-left cap-sonar"
VG="--leak-check=full --errors-for-leak-kinds=definite,indirect --show-leak-kinds=definite,indirect --track-fds=yes --child-silent-after-fork=yes"
LOG="$T/super.log"
super=""
pids=""

cleanup() {
	[ -n "$super" ] && kill -KILL "$super" 2>/dev/null
	for p in $pids $(sed -n 's/^dlby-super\[[0-9]*\] I child_start name=[^ ]* pid=\([0-9]*\).*/\1/p' \
			"$LOG" 2>/dev/null); do
		kill -KILL "$p" 2>/dev/null
	done
	rm -rf "$T"
}
trap cleanup EXIT

fail() {
	echo "memcheck: FAIL: $*"
	[ -f "$LOG" ] && { echo "---- $LOG"; cat "$LOG"; }
	[ -n "${badlog:-}" ] && { echo "---- $badlog"; cat "$badlog"; }
	exit 1
}

count() {
	grep -c -E "$1" "$2" 2>/dev/null
}

# wait_count <regex> <file> <n> <timeout_ms>
wait_count() {
	i=0
	while [ "$(count "$1" "$2")" -lt "$3" ]; do
		i=$((i + 1))
		[ "$i" -gt $(($4 / 50)) ] && return 1
		sleep 0.05
	done
}

pid_of() {
	sed -n "s/^dlby-super\[[0-9]*\] I child_start name=$1 pid=\([0-9]*\).*/\1/p" "$LOG" | tail -n 1
}

# check_vg_log <file> <what>. Its variables are vg_*: sh has no locals.
check_vg_log() {
	badlog=$1
	vg_errs=$(sed -n 's/^==[0-9]*== ERROR SUMMARY: \([0-9]*\) errors.*/\1/p' "$1")
	[ -n "$vg_errs" ] || fail "$2: no ERROR SUMMARY (valgrind killed before it reported?)"
	vg_open=$(count '^==[0-9]+== Open .* [0-9]+: ' "$1")
	vg_inh=$(count '^==[0-9]+==  +<inherited from parent>' "$1")
	[ "$vg_open" -eq "$vg_inh" ] ||
		fail "$2: $((vg_open - vg_inh)) fd(s) opened and left open at exit"
	vg_allowed=$((vg_inh * fd_err))
	[ "$vg_errs" -eq "$vg_allowed" ] || fail "$2: $((vg_errs - vg_allowed)) valgrind error(s)"
	badlog=""
	checked=$((checked + 1))
}

# no_error_records <file> <what>: for an instance KILLed before its summary.
no_error_records() {
	badlog=$1
	grep -q -E '^==[0-9]+== (Invalid|Conditional jump|Use of uninitialised|Syscall param|Mismatched|Source and destination overlap)' \
		"$1" && fail "$2: valgrind error while it ran"
	badlog=""
}

# vg_log <prefix>: the one log valgrind wrote for that prefix.
vg_log() {
	set -- "$T"/vg/"$1".*.log
	[ $# -eq 1 ] && [ -f "$1" ] || fail "want 1 valgrind log for $(basename "$1"), found $#"
	echo "$1"
}

command -v valgrind >/dev/null 2>&1 || fail "valgrind not installed"
mkdir -p "$T/vg" "$T/real" "$T/bin" "$T/lat" || fail "mkdir"
checked=0

# Does this valgrind count an inherited fd still open at exit as an error?
valgrind --track-fds=yes --log-file="$T/vg/probe.%p.log" /bin/true 3</dev/null ||
	fail "valgrind probe failed"
p=$(vg_log probe)
pn=$(sed -n 's/^==[0-9]*== ERROR SUMMARY: \([0-9]*\) errors.*/\1/p' "$p")
pi=$(count '^==[0-9]+==  +<inherited from parent>' "$p")
if [ "$pn" = 0 ]; then
	fd_err=0
elif [ -n "$pn" ] && [ "$pn" = "$pi" ]; then
	fd_err=1
else
	badlog=$p
	fail "probe: $pn errors for $pi inherited fds"
fi
rm -f "$p"

# ---- 1. unit tests
nunit=0
for t in "$B"/tests/test_*; do
	name=$(basename "$t")
	echo "== $name"
	valgrind $VG --log-file="$T/vg/unit-$name.%p.log" "$t" || fail "$name exited $?"
	check_vg_log "$(vg_log "unit-$name")" "$name"
	nunit=$((nunit + 1))
done

# ---- 2. the supervised tree
echo "== supervised tree"
for n in store fuse-hub alert; do
	ln -s "$B/$n" "$T/real/$n" || fail "symlink $n"
done
for n in cap-radar cap-radar-left cap-sonar; do
	ln -s "$B/tools/fake-sensors" "$T/real/$n" || fail "symlink $n"
done
for n in $KIDS; do
	printf '#!/bin/sh\nexec valgrind %s --log-file=%s/vg/%s.%%p.log %s/real/%s "$@"\n' \
		"$VG" "$T" "$n" "$T" "$n" >"$T/bin/$n" || fail "wrapper $n"
	chmod +x "$T/bin/$n" || fail "chmod $n"
done

(
	export DLBY_RUN_DIR="$T/run" DLBY_LOG_DIR="$T/log" DLBY_BIN_DIR="$T/bin"
	export DLBY_SCHED=other DLBY_ALERT_CHIP=none DLBY_ALERT_TRACE="$T/trace"
	export DLBY_REPORT_S=5 FAKE_PASS_S=8 DLBY_LAT_DIR="$T/lat"
	exec valgrind $VG --log-file="$T/vg/dlby-super.%p.log" "$B/dlby-super"
) 2>"$LOG" &
super=$!

for n in $KIDS; do
	wait_count "^dlby-super\[[0-9]+\] I first_heartbeat name=$n " "$LOG" 1 20000 ||
		fail "no first_heartbeat for $n"
done
IN_ZONE='^fuse-hub\[[0-9]+\] I state side=right from=[A-Z_]+ to=IN_ZONE$'
wait_count "$IN_ZONE" "$LOG" 1 12000 || fail "no IN_ZONE"

killed=""
for n in fuse-hub store alert; do
	p=$(pid_of "$n")
	killed="$killed $n.$p"
	kill -KILL "$p" || fail "kill $n"
	wait_count "^dlby-super\[[0-9]+\] I first_heartbeat name=$n " "$LOG" 2 20000 ||
		fail "$n not restarted"
done
c=$(count "$IN_ZONE" "$LOG")
wait_count "$IN_ZONE" "$LOG" $((c + 1)) 12000 || fail "no IN_ZONE after the restarts"

kill -TERM "$super" || fail "super already gone"
wait "$super"
rc=$?
super=""
[ "$rc" -eq 0 ] || fail "dlby-super exited $rc"
grep -q -E '^dlby-super\[[0-9]+\] I exit code=0$' "$LOG" || fail "no exit code=0 line"
for n in $KIDS; do
	sed -n '/^dlby-super\[[0-9]*\] I stop signal=TERM$/,$p' "$LOG" |
		grep -q -E "^dlby-super\[[0-9]+\] I child_exit name=$n code=0$" ||
		fail "$n: no child_exit code=0 at shutdown"
done
grep -q -E ' W child_kill ' "$LOG" && fail "child_kill: a child outlived super's stop grace"
grep -q -E ' heartbeat_lost ' "$LOG" && fail "heartbeat_lost under valgrind"
[ "$(count '^dlby-super\[[0-9]+\] I child_restart ' "$LOG")" -eq 3 ] ||
	fail "want exactly the 3 injected restarts"

ninst=0
check_vg_log "$(vg_log dlby-super)" dlby-super
ninst=$((ninst + 1))
for n in $KIDS; do
	set -- "$T"/vg/"$n".*.log
	case $n in
	store | fuse-hub | alert) want=2 ;;
	*) want=1 ;;
	esac
	[ $# -eq "$want" ] && [ -f "$1" ] || fail "$n: want $want valgrind logs, found $#"
	for f in "$@"; do
		p=$(basename "$f" .log)
		p=${p##*.}
		case " $killed " in
		*" $n.$p "*) no_error_records "$f" "$n (killed, pid $p)" ;;
		*) check_vg_log "$f" "$n (pid $p)"; ninst=$((ninst + 1)) ;;
		esac
	done
done

valgrind $VG --log-file="$T/vg/dlby-logcat.%p.log" "$B/tools/dlby-logcat" "$T/log" \
	>"$T/logcat.out" 2>&1 || fail "dlby-logcat exited $?: $(cat "$T/logcat.out")"
grep -q -E ' bad=0 .* contiguous=1$' "$T/logcat.out" || fail "logcat: $(cat "$T/logcat.out")"
check_vg_log "$(vg_log dlby-logcat)" dlby-logcat

# ---- 3. the real capture binaries
echo "== capture"
ncap=0
ln -s "$B/cap-radar" "$T/cap-radar-left" || fail "symlink cap-radar-left"
# vg_exit78 <name> <cmd> [VAR=value ...]
vg_exit78() {
	tag=$1
	cmd=$2
	shift 2
	env "$@" valgrind $VG --log-file="$T/vg/cap78-$tag.%p.log" "$cmd" 2>"$T/cap78-$tag.err"
	rc=$?
	[ "$rc" -eq 78 ] || fail "$tag exited $rc, want 78: $(cat "$T/cap78-$tag.err")"
	check_vg_log "$(vg_log "cap78-$tag")" "$tag (exit 78)"
	ncap=$((ncap + 1))
}
vg_exit78 radar-nodev "$B/cap-radar" DLBY_RADAR_DEV="$T/no-such-tty"
vg_exit78 left-nodev "$T/cap-radar-left" DLBY_RADAR_LEFT_DEV="$T/no-such-left"
vg_exit78 sonar-nochip "$B/cap-sonar" DLBY_SONAR_CHIP="$T/no-such-chip"
vg_exit78 sonar-trig "$B/cap-sonar" DLBY_SONAR_TRIG=24

export DLBY_RUN_DIR="$T/run3" DLBY_LOG_DIR="$T/log3"
"$B/store" 2>"$T/store3.log" &
pids="$pids $!"
wait_count ' I start ' "$T/store3.log" 1 2000 || fail "store did not start"
"$B/fuse-hub" 2>"$T/hub3.log" &
pids="$pids $!"
i=0
while [ ! -S "$DLBY_RUN_DIR/fuse-hub.sock" ]; do
	i=$((i + 1))
	[ "$i" -gt 40 ] && fail "hub socket did not appear within 2 s"
	sleep 0.05
done
"$B/tools/fake-ld2451" "$T/ttyRADAR" 4 2>"$T/fake.log" &
pids="$pids $!"
"$B/tools/fake-ld2451" "$T/ttyLEFT" 4 2>"$T/fake-left.log" &
pids="$pids $!"
i=0
while [ ! -L "$T/ttyRADAR" ] || [ ! -L "$T/ttyLEFT" ]; do
	i=$((i + 1))
	[ "$i" -gt 40 ] && fail "fake radar ptys did not appear within 2 s"
	sleep 0.05
done
export DLBY_RADAR_DEV="$T/ttyRADAR" DLBY_RADAR_LEFT_DEV="$T/ttyLEFT"
valgrind $VG --log-file="$T/vg/cap-real-radar.%p.log" "$B/cap-radar" 2>"$T/radar.log" &
radar=$!
valgrind $VG --log-file="$T/vg/cap-real-left.%p.log" "$T/cap-radar-left" 2>"$T/left.log" &
left=$!
pids="$pids $radar $left"
sleep 3
kill -TERM "$radar" || fail "cap-radar already gone: $(cat "$T/radar.log")"
kill -TERM "$left" || fail "cap-radar-left already gone: $(cat "$T/left.log")"
wait "$radar"
rc=$?
[ "$rc" -eq 0 ] || fail "cap-radar exited $rc on SIGTERM: $(cat "$T/radar.log")"
wait "$left"
rc=$?
[ "$rc" -eq 0 ] || fail "cap-radar-left exited $rc on SIGTERM: $(cat "$T/left.log")"
# Every decode path ran under valgrind: a target, a bad payload, tail and length.
for f in radar left; do
	ex=$(grep -E '^cap-radar(-left)?\[[0-9]+\] I exit code=0 ' "$T/$f.log")
	[ -n "$ex" ] || fail "$f: no clean exit line: $(cat "$T/$f.log")"
	for k in target_frames bad_payload bad_tail bad_len; do
		v=$(echo "$ex" | tr ' ' '\n' | sed -n "s/^$k=//p")
		[ "${v:-0}" -ge 1 ] || fail "$f: $k=${v:-none}, want >= 1: $ex"
	done
done
check_vg_log "$(vg_log cap-real-radar)" "cap-radar"
check_vg_log "$(vg_log cap-real-left)" "cap-radar-left"
ncap=$((ncap + 2))

echo "memcheck: ok ($nunit unit tests, $ninst daemon instances, $ncap capture runs;" \
	"$checked logs: 0 errors, 0 definite/indirect leaks, no fd opened and left open)"
