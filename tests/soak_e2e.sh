#!/bin/sh
# End-to-end for the soak tooling: tools/soakcheck.sh, tools/fault-inject.sh,
# tools/dlby-stamp and tools/soak-check.py. Usage: soak_e2e.sh <builddir>
#
# One 58 s soak with fake sensors, reports every 2 s, and every fault kind the
# checker knows: hub crash, store crash, sonar hang, radar unplug/replug, sonar
# unplug/replug. The checker must pass it, and pass it again rewritten into the
# journal's shape (how the 48 h soak is read). Then each check is shown to bite:
# a doctored copy of the same run must FAIL on that check. That includes a
# fault's degradation being taken only from inside its own window, and --strict
# never passing anything unjudged. Two positive controls: a single fd sample
# caught mid-reconnect is not a leak, and under --strict a restarted pid too
# short to judge is fine while its process is judged on another pid.
set -u
B=$(cd "$1" && pwd) || exit 1
R=$(cd "$(dirname "$0")/.." && pwd) || exit 1
T=$(mktemp -d /tmp/dlby-soak-e2e-XXXXXX) || exit 1
O="$T/out"
CHECK="$R/tools/soak-check.py"
trap 'rm -rf "$T"' EXIT

fail() {
	echo "soak_e2e: FAIL: $*"
	for f in "$O/check.txt" "$T/neg.out"; do
		[ -f "$f" ] && { echo "---- $f"; cat "$f"; }
	done
	exit 1
}

# Under `make asan` (detected from the binary): ASan turns an injected SIGSEGV
# into its own report and exit 1, so handle_segv=0 lets the hub die of SIGSEGV
# as on the Pi (ASan still checks every access, LeakSanitizer still runs at
# exit); and ASan's allocator grows RSS by design, so the checker reports memory
# N/A there (--asan-build, which it refuses with --strict). The negative cases
# and controls test the Python checker, not the build: plain build only.
asan=0
grep -a -q __asan_init "$B/dlby-super" && asan=1
if [ "$asan" = 1 ]; then
	export ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}handle_segv=0"
	export SOAK_CHECK_ARGS="--asan-build"
	XARGS="--asan-build"
else
	XARGS=""
fi

SOAK_S=58 DLBY_REPORT_S=2 SOAK_STRICT=0 SOAK_OUT="$O" \
	FAULTS="hub_segv store_kill sonar_stop unplug_radar replug_radar unplug_sonar replug_sonar" \
	FAULT_AT="10 20 28 38 43 47 50" sh "$R/tools/soakcheck.sh" "$B" >"$T/run.out" 2>&1 ||
	{ cat "$T/run.out"; fail "the soak run did not pass"; }
grep -q '^soak-check: PASS' "$O/check.txt" || fail "no PASS line"
grep -q '^PASS faults: 5 faults' "$O/check.txt" || fail "faults line"
grep -q '^soakcheck: latency dumps: [1-9]' "$T/run.out" || fail "no latency dumps"
LOG="$O/soak.log"
FLT="$O/faults.log"
LC="$O/logcat.txt"
grep -E 'AddressSanitizer|LeakSanitizer|runtime error' "$LOG" && fail "sanitizer report in the soak log"

# check <log> <faults> <logcat|-> [args...]: output in $T/neg.out, exit code in $rc
check() {
	l=$1 f=$2 c=$3
	shift 3
	if [ "$c" = - ]; then
		python3 "$CHECK" --log "$l" --faults "$f" --report-s 2 --min-faults 5 $XARGS "$@" \
			>"$T/neg.out" 2>&1
	else
		python3 "$CHECK" --log "$l" --faults "$f" --logcat "$c" --report-s 2 --min-faults 5 $XARGS \
			"$@" >"$T/neg.out" 2>&1
	fi
	rc=$?
}

# ---- the journal's shape: journalctl -u dlby / -t dlby-fault -o short-unix
sp=$(sed -n 's/^[0-9.]* dlby-super\[\([0-9]*\)\] I start .*/\1/p' "$LOG")
sed "s/^\([0-9.]*\) /\1 pi dlby-super[$sp]: /" "$LOG" >"$T/j.log"
sed 's/^\([0-9.]*\) /\1 pi dlby-fault[4242]: /' "$FLT" >"$T/j.faults"
check "$T/j.log" "$T/j.faults" "$LC"
[ "$rc" -eq 0 ] || fail "journal shape: checker exited $rc"
grep -E '^(PASS|FAIL|N/A) ' "$O/check.txt" >"$T/a"
grep -E '^(PASS|FAIL|N/A) ' "$T/neg.out" >"$T/b"
cmp -s "$T/a" "$T/b" || { diff "$T/a" "$T/b"; fail "journal shape: different check results"; }

if [ "$asan" = 1 ]; then
	grep -q '^N/A memory: ASan build' "$O/check.txt" || fail "asan: memory not reported N/A"
	python3 "$CHECK" --log "$LOG" --faults "$FLT" --logcat "$LC" --report-s 2 --asan-build --strict \
		>"$T/neg.out" 2>&1
	[ $? -eq 2 ] || fail "asan: --asan-build with --strict was not refused"
	echo "soak_e2e: ok (asan build: 58 s, 5 faults, journal shape identical, memory N/A (ASan" \
		"allocator), --asan-build refused with --strict; negative cases run in the plain build)"
	exit 0
fi

# ---- negative cases: each must FAIL on its own check
n_neg=0
# neg <what> <check...> -- <log> <faults> <logcat|-> [args...]
neg() {
	what=$1
	shift
	want=""
	while [ "$1" != "--" ]; do
		want="$want $1"
		shift
	done
	shift
	check "$@"
	[ "$rc" -eq 1 ] || fail "$what: checker exited $rc, want 1"
	for w in $want; do
		grep -q "^FAIL $w: " "$T/neg.out" || fail "$what: no 'FAIL $w'"
	done
	n_neg=$((n_neg + 1))
	echo "soak_e2e: negative ok: $what -> FAIL$want"
}

ts_mark() {	# epoch of a kind's marker
	sed -n "s/^\([0-9.]*\) inject=$1 .*/\1/p" "$FLT" | head -n 1
}
ts_line() {	# epoch of the first log line matching <regex> at or after <epoch>
	awk -v t="$2" -v re="$1" '$1 >= t && $0 ~ re { print $1; exit }' "$LOG"
}
t0=$(sed -n 's/^\([0-9.]*\) dlby-super\[[0-9]*\] I start .*/\1/p' "$LOG")
hub_pid=$(sed -n 's/^[0-9.]* fuse-hub\[\([0-9]*\)\] I start .*/\1/p' "$LOG" | tail -n 1)
alert_pid=$(sed -n 's/^[0-9.]* alert\[\([0-9]*\)\] I start .*/\1/p' "$LOG" | head -n 1)
# The last three reports carrying cap-radar (it runs the whole time, never restarted).
last3=$(sed -n 's/^[0-9.]* dlby-super\[[0-9]*\] I report_child n=\([0-9]*\) name=cap-radar .*/\1/p' "$LOG" |
	tail -n 3 | tr '\n' ' ')
last1=$(echo $last3 | awk '{ print $3 }')
[ -n "$t0" ] && [ -n "$hub_pid" ] && [ -n "$alert_pid" ] && [ -n "$last1" ] || fail "cannot parse the run"

# start, duration, cadence, liveness
sed '/ dlby-super\[[0-9]*\] I start /s/ version=[^ ]*//' "$LOG" >"$T/l"
neg "start line without version=" start -- "$T/l" "$FLT" "$LC"

awk '{ print } / dlby-super\[[0-9]+\] I start / { print }' "$LOG" >"$T/l"
neg "a second start line" start -- "$T/l" "$FLT" "$LC"

neg "--min-hours 1" duration -- "$LOG" "$FLT" "$LC" --min-hours 1

sed '/ dlby-super\[[0-9]*\] I report n=5 /d' "$LOG" >"$T/l"
neg "report n=5 deleted" cadence -- "$T/l" "$FLT" "$LC"

sed '/ dlby-super\[[0-9]*\] I report_child n=4 name=alert /d' "$LOG" >"$T/l"
neg "alert's report_child in report n=4 deleted" cadence -- "$T/l" "$FLT" "$LC"
grep -q '^FAIL cadence: .*report n=4 has no report_child for alert' "$T/neg.out" ||
	fail "cadence did not name the missing report_child"

sed '/ I report_child n=3 name=cap-radar /s/ up=1 / up=0 /' "$LOG" >"$T/l"
neg "cap-radar up=0 before any fault" liveness -- "$T/l" "$FLT" "$LC"

# memory, fds
awk -v n="$last1" '$0 ~ (" I report_child n=" n " name=cap-radar ") {
	match($0, /rss_kb=[0-9]+/); v = substr($0, RSTART + 7, RLENGTH - 7) + 2048
	$0 = substr($0, 1, RSTART - 1) "rss_kb=" v substr($0, RSTART + RLENGTH) } { print }' "$LOG" >"$T/l"
neg "cap-radar rss_kb +2048 in the last report" memory -- "$T/l" "$FLT" "$LC"

# fds_plus <report numbers>: cap-radar's fds + 1 in those reports
fds_plus() {
	awk -v ns=" $1 " '{
		if (match($0, / I report_child n=[0-9]+ name=cap-radar /)) {
			n = substr($0, RSTART, RLENGTH)
			sub(/.* n=/, "", n)
			sub(/ .*/, "", n)
			if (index(ns, " " n " ") && match($0, /fds=[0-9]+/)) {
				v = substr($0, RSTART + 4, RLENGTH - 4) + 1
				$0 = substr($0, 1, RSTART - 1) "fds=" v substr($0, RSTART + RLENGTH)
			}
		}
		print }' "$LOG"
}
fds_plus "$last3" >"$T/l"
[ "$(cmp "$LOG" "$T/l" >/dev/null; echo $?)" -eq 1 ] || fail "doctoring: fds_plus changed nothing"
neg "cap-radar fds +1 held through the last 3 reports" fds -- "$T/l" "$FLT" "$LC"

# restarts, faults
grep -v ' inject=hub_segv ' "$FLT" >"$T/f"
neg "hub_segv marker removed" restarts faults -- "$LOG" "$T/f" "$LC"

sed '/ E heartbeat_lost name=cap-sonar$/d' "$LOG" >"$T/l"
grep -q ' heartbeat_lost ' "$T/l" && fail "doctoring: heartbeat_lost still there"
neg "heartbeat_lost deleted" faults -- "$T/l" "$FLT" "$LC"

rp=$(ts_mark replug_radar)
awk -v t="$rp" '!($1 >= t && $1 <= t + 10 && / fuse-hub\[[0-9]+\] I sensor_up name=radar$/)' "$LOG" >"$T/l"
neg "sensor_up name=radar after the replug deleted" faults -- "$T/l" "$FLT" "$LC"

up=$(ts_mark unplug_radar)
{ cat "$LOG"; awk -v t="$up" -v p="$sp" \
	'BEGIN { printf "%.6f dlby-super[%s] I child_restart name=cap-radar in_ms=100\n", t + 1, p }'; } >"$T/l"
neg "a cap-radar restart inside the unplug" restarts -- "$T/l" "$FLT" "$LC"

awk '/ inject=hub_segv / { $1 = sprintf("%.6f", $1 - 20) } { print }' "$FLT" >"$T/f"
neg "hub_segv marker 20 s early" faults -- "$LOG" "$T/f" "$LC"

neg "--min-faults 6" faults -- "$LOG" "$FLT" "$LC" --min-faults 6

: >"$T/f"
neg "empty faults file" faults -- "$LOG" "$T/f" "$LC"

# Degradation is taken only from inside its own fault: with the real one gone,
# a lookalike later in the log (or another fault's) must not count.
hx=$(ts_line ' dlby-super\[[0-9]+\] E child_exit name=fuse-hub signal=SEGV$' "$t0")
{ awk -v t="$hx" '!($1 >= t && $1 <= t + 2 && / alert\[[0-9]+\] I pattern side=[a-z]+ state=BLIND /)' "$LOG"
  awk -v t="$hx" -v p="$alert_pid" \
	'BEGIN { printf "%.6f alert[%s] I pattern side=right state=BLIND t_ms=0\n", t + 5, p }'; } >"$T/l"
neg "hub_segv: BLIND only 5 s after the crash" faults -- "$T/l" "$FLT" "$LC"
grep -q '^FAIL faults: hub_segv at +[0-9]*s: no degradation' "$T/neg.out" || fail "hub_segv: not failed on degradation"

sm=$(ts_mark sonar_stop)
awk -v t="$sm" '!($1 >= t && $1 <= t + 1.5 && / fuse-hub\[[0-9]+\] W degraded lost=sonar /)' "$LOG" >"$T/l"
grep -q ' W degraded lost=sonar ' "$T/l" || fail "doctoring: no later degraded lost=sonar left"
neg "sonar_stop: its degraded gone, only the sonar unplug's left" faults -- "$T/l" "$FLT" "$LC"
grep -q '^FAIL faults: sonar_stop at +[0-9]*s: no degradation' "$T/neg.out" || fail "sonar_stop: not failed on degradation"

rd=$(ts_line ' fuse-hub\[[0-9]+\] W degraded lost=radar ' "$up")
awk -v t="$rd" '!($1 >= t && $1 <= t + 1 && / alert\[[0-9]+\] I pattern side=right state=DEG_/)' "$LOG" >"$T/l"
neg "unplug_radar: its DEG pattern gone, only the sonar unplug's left" faults -- "$T/l" "$FLT" "$LC"
grep -q '^FAIL faults: unplug_radar at +[0-9]*s: no degradation' "$T/neg.out" || fail "unplug_radar: not failed on degradation"

# errors, end
{ cat "$LOG"; awk -v t="$t0" -v p="$hub_pid" \
	'BEGIN { printf "%.6f fuse-hub[%s] E poll_failed err=injected\n", t + 5, p }'; } >"$T/l"
neg "an E line before any fault" errors -- "$T/l" "$FLT" "$LC"

sed 's/\(dlby-super\[[0-9]*\] I exit\) code=0$/\1 code=70/' "$LOG" >"$T/l"
neg "dlby-super exit code=70" end -- "$T/l" "$FLT" "$LC"

sed 's/ bad=0 / bad=3 /' "$LC" >"$T/c"
neg "logcat bad=3" end -- "$LOG" "$FLT" "$T/c"

# --strict: nothing passes unjudged
neg "--strict, nothing judgeable" memory fds -- "$LOG" "$FLT" "$LC" --strict --warmup-s 100000

sed '/ I report_child n=[0-9]* name=cap-sonar /{
	s/ rss_kb=[0-9]* / rss_kb=-1 /
	s/ fds=[0-9]* / fds=-1 /
}' "$LOG" >"$T/l"
check "$T/l" "$FLT" "$LC"
[ "$rc" -eq 0 ] || fail "cap-sonar unjudged, not strict: checker exited $rc, want 0"
grep -q '^PASS fds: .*not judged: .*cap-sonar' "$T/neg.out" || fail "not strict: cap-sonar not listed as unjudged"
neg "--strict, cap-sonar never judged" memory fds -- "$T/l" "$FLT" "$LC" --strict
grep -q '^FAIL fds: not judged for .*cap-sonar' "$T/neg.out" || fail "strict: cap-sonar not named"

neg "--strict without --logcat" end -- "$LOG" "$FLT" - --strict

# --partial: the early check of a soak still running (docs/SOAK.md)
awk -v t="$t0" '$1 <= t + 56' "$LOG" >"$T/l"	# every fault recovered, no stop yet
grep -q ' I stop ' "$T/l" && fail "doctoring: the cut log still has the stop line"
check "$T/l" "$FLT" - --partial
[ "$rc" -eq 0 ] || fail "--partial on the running soak: checker exited $rc, want 0"
grep -q '^soak-check: PARTIAL OK ' "$T/neg.out" || fail "--partial: no PARTIAL OK line"
grep -q '^N/A end: in progress' "$T/neg.out" || fail "--partial: end not N/A"
[ "$(grep -c ' end: ' "$T/neg.out")" -eq 1 ] || fail "--partial: end reported more than once"
grep -q 'PASS' "$T/neg.out" && grep -q '^soak-check: PASS' "$T/neg.out" && fail "--partial printed PASS"
awk -v t="$t0" '!($1 > t + 30 && / dlby-super\[[0-9]+\] I report n=/)' "$T/l" >"$T/l2"
neg "--partial, reports stopped after +30 s" cadence -- "$T/l2" "$FLT" - --partial
grep -q '^soak-check: PARTIAL FAIL ' "$T/neg.out" || fail "--partial: no PARTIAL FAIL line"
python3 "$CHECK" --log "$LOG" --faults "$FLT" --logcat "$LC" --report-s 2 --partial --strict >"$T/neg.out" 2>&1
[ $? -eq 2 ] || fail "--partial with --strict was not refused"

# ---- positive controls
# One fd sample caught mid-reconnect is not a leak.
fds_plus "$last1" >"$T/l"
[ "$(cmp "$LOG" "$T/l" >/dev/null; echo $?)" -eq 1 ] || fail "doctoring: fds_plus changed nothing"
check "$T/l" "$FLT" "$LC"
[ "$rc" -eq 0 ] || fail "one fds +1 sample failed the run (rc $rc)"
grep -q '^PASS fds: ' "$T/neg.out" || fail "positive control: no PASS fds"

# --strict judges per process, not per pid: a restarted pid too short to judge
# passes as long as its process was judged on another pid.
check "$LOG" "$FLT" "$LC" --strict
[ "$rc" -eq 0 ] || fail "--strict on the real run: checker exited $rc, want 0"
short=$(awk '/^Processes/ { p = 1; next } p && /^$/ { exit } p && /n\/a \(/ { print $1 "[" $2 "]" }' "$T/neg.out")
[ -n "$short" ] || fail "--strict on the real run: no short pid in the table, the control shows nothing"

echo "soak_e2e: ok (58 s, 5 faults, journal shape identical, $n_neg negative cases," \
	"2 positive controls (short pids under --strict: $(echo $short)); $(grep -c '^PASS ' "$O/check.txt") checks passed)"
