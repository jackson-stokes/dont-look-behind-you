#!/usr/bin/env python3
"""Checks a dlby soak log (DESIGN.md §6). Never deployed; standard library only.

  soak-check.py --log F --faults F --report-s N [--logcat F] [--min-hours H]
                [--min-faults K] [--warmup-s S] [--strict] [--md]

The log is either tools/soakcheck.sh's soak.log ("<epoch> <line>", stamped by
dlby-stamp) or `journalctl -u dlby -o short-unix` ("<epoch> host ident[pid]:
<line>"); our "<proc>[<pid>] <I|W|E> <event> k=v..." is found anywhere in the
line. The faults file is either tools/fault-inject.sh's FAULTS_FILE or
`journalctl -t dlby-fault -o short-unix`: any line with inject= target= pid=.

--strict (the 1 h soakcheck and the 48 h soak): nothing may pass unjudged.
N/A is a FAIL, every process needs a judged memory and fd series, and --logcat
is required. Without it (short runs), a series too short to judge is N/A.

--asan-build (tests/soak_e2e.sh under `make asan` only): memory is N/A, because
ASan's allocator grows RSS by design. Refused with --strict.

--partial: an early look at a soak still running (docs/SOAK.md), to catch a
journal or logging problem in the first hour instead of after 48. duration and
end are N/A, reports must still be arriving, an unplug not yet replugged is in
progress. It ends "PARTIAL OK" or "PARTIAL FAIL", never PASS. Refused with --strict.

Every check prints PASS, FAIL or N/A with its numbers. Exit 0 if none fails,
1 if one does, 2 if a file can't be read.
"""
import argparse
import re
import sys
from collections import Counter, defaultdict

TS_RE = re.compile(r"^(\d+(?:\.\d+)?)\s")
LINE_RE = re.compile(r"(?:^|\s)([a-z][a-z0-9-]*)\[(\d+)\] ([IWE]) ([a-z_]+)(.*)$")
KV_RE = re.compile(r"([a-z_0-9]+)=(\S*)")
SUPER = "dlby-super"
HUB = "fuse-hub"

HUMAN_SLACK_S = 30.0	# a person pulling or replugging a wire after the marker
GRACE_S = 2.0		# after a fault's recovery: E lines, fd/RSS samples still excused
MEM_MIN_SAMPLES = 3
FD_MIN_SAMPLES = 6	# first 3 and last 3 never overlap
FD_BURST = 3		# fds above the baseline in any one sample that fail outright


class Ev:
    __slots__ = ("ts", "proc", "pid", "lvl", "event", "kv", "raw")

    def __init__(self, ts, proc, pid, lvl, event, rest, raw):
        self.ts, self.proc, self.pid, self.lvl, self.event = ts, proc, int(pid), lvl, event
        self.kv = dict(KV_RE.findall(rest))
        self.raw = raw


def ev(proc, event, **kv):
    """Matcher: process name, event, and every k=v (a value ending in * is a prefix)."""
    def match(e):
        if e.proc != proc or e.event != event:
            return False
        for k, v in kv.items():
            got = e.kv.get(k)
            if got is None:
                return False
            if v.endswith("*") and not got.startswith(v[:-1]):
                return False
            if not v.endswith("*") and got != v:
                return False
        return True
    match.desc = proc + " " + event + "".join(" %s=%s" % p for p in kv.items())
    match.proc = proc
    return match


def any_of(*ms):
    def match(e):
        return any(m(e) for m in ms)
    match.desc = " or ".join(m.desc for m in ms)
    match.proc = None
    return match


# What each fault must show (DESIGN.md §3); timings from a real run (tests/soak_e2e.sh).
#   detect   within detect_s of the marker (an unplug: also before its replug)
#   degrade  within degrade_s of its cause: the marker, or (degrade_from="detect")
#            the detect event; never past the next fault's marker, this fault's
#            recovery or its replug. So it can't be another fault's event or a
#            later, unrelated one.
#   recover  in order, all within recover_s of the marker (an unplug: of its
#            replug); for a restart, the restarted process's lines must come from
#            its new pid.
KINDS = {
    "hub_segv": dict(
        target=HUB, restarts=True,
        detect=ev(SUPER, "child_exit", name=HUB, signal="SEGV"), detect_s=1.0,
        # The hub is back in ~0.1 s, under alert's 1 s hub_lost; what shows is
        # alert going BLIND while the new hub waits for its sensors.
        degrade=any_of(ev("alert", "hub_lost"), ev("alert", "pattern", state="BLIND")),
        degrade_from="detect", degrade_s=2.0,
        recover=[ev(SUPER, "first_heartbeat", name=HUB), ev(HUB, "healthy")], recover_s=15.0),
    "sonar_stop": dict(
        target="cap-sonar", restarts=True,
        detect=ev(SUPER, "heartbeat_lost", name="cap-sonar"), detect_s=6.0,
        # The hub loses the sonar after 480 ms of silence, long before super's 5 s.
        degrade=ev(HUB, "degraded", lost="sonar"), degrade_from="marker", degrade_s=1.5,
        recover=[ev(SUPER, "child_exit", name="cap-sonar", signal="KILL"),
                 ev(SUPER, "first_heartbeat", name="cap-sonar"),
                 ev(HUB, "sensor_up", name="sonar"), ev(HUB, "healthy")], recover_s=15.0),
    "store_kill": dict(
        target="store", restarts=True,
        detect=ev(SUPER, "child_exit", name="store", signal="KILL"), detect_s=1.0,
        degrade=None,	# the GAP record shows in dlby-logcat
        recover=[ev(SUPER, "first_heartbeat", name="store"), ev(HUB, "store_back")],
        recover_s=15.0),
    # alert follows the hub's state at once, so an unplug's degradation is the
    # pattern change right after the hub's own degraded line.
    "unplug_radar": dict(
        target="cap-radar", restarts=False, replug="replug_radar",
        detect=ev(HUB, "degraded", lost="radar"), detect_s=4.0,
        degrade=ev("alert", "pattern", side="right", state="DEG_*"),
        degrade_from="detect", degrade_s=1.0,
        recover=[ev(HUB, "sensor_up", name="radar"), ev(HUB, "healthy")], recover_s=10.0,
        extra=[ev("cap-radar", "radar_silent"), ev("cap-radar", "radar_back")]),
    "unplug_radar_left": dict(
        target="cap-radar-left", restarts=False, replug="replug_radar_left",
        detect=ev(HUB, "degraded", lost="radar_left"), detect_s=4.0,
        degrade=ev("alert", "pattern", side="left", state="BLIND"),
        degrade_from="detect", degrade_s=1.0,
        recover=[ev(HUB, "sensor_up", name="radar_left"), ev(HUB, "healthy")],
        recover_s=10.0,
        extra=[ev("cap-radar-left", "radar_silent"), ev("cap-radar-left", "radar_back")]),
    "unplug_sonar": dict(
        target="cap-sonar", restarts=False, replug="replug_sonar",
        detect=ev(HUB, "degraded", lost="sonar"), detect_s=1.5,
        degrade=ev("alert", "pattern", side="right", state="DEG_*"),
        degrade_from="detect", degrade_s=1.0,
        recover=[ev(HUB, "sensor_up", name="sonar"), ev(HUB, "healthy")], recover_s=10.0,
        extra=[ev("cap-sonar", "sonar_lost"), ev("cap-sonar", "sonar_back")]),
}
REPLUGS = {k["replug"]: name for name, k in KINDS.items() if "replug" in k}


def read_log(path):
    evs, foreign = [], []
    with open(path, errors="replace") as f:
        for raw in f:
            raw = raw.rstrip("\n")
            t = TS_RE.match(raw)
            m = LINE_RE.search(raw)
            if not t or not m:
                if raw.strip() and not raw.startswith("-- "):	# journalctl's "-- Boot ..."
                    foreign.append(raw)
                continue
            evs.append(Ev(float(t.group(1)), m.group(1), m.group(2), m.group(3), m.group(4),
                          m.group(5), raw))
    evs.sort(key=lambda e: e.ts)	# stable: lines with the same stamp keep their order
    return evs, foreign


class Marker:
    def __init__(self, ts, kind, target, pid, human):
        self.ts, self.kind, self.target, self.pid, self.human = ts, kind, target, pid, human
        self.replug = None


def read_faults(path):
    out, bad = [], []
    with open(path, errors="replace") as f:
        for raw in f:
            raw = raw.strip()
            if not raw or raw.startswith("-- "):
                continue
            t = TS_RE.match(raw + " ")
            k = re.search(r"\binject=(\S+)", raw)
            g = re.search(r"\btarget=(\S+)", raw)
            p = re.search(r"\bpid=(\d+)", raw)
            if not (t and k and g and p):
                bad.append(raw)
                continue
            out.append(Marker(float(t.group(1)), k.group(1), g.group(1), int(p.group(1)),
                              "dlby-fault[" in raw))
    out.sort(key=lambda m: m.ts)
    return out, bad


def find(evs, t0, t1, match, pid=None):
    """First event matching in [t0, t1]; with pid, also from that pid."""
    for e in evs:
        if e.ts < t0:
            continue
        if e.ts > t1:
            return None
        if match(e) and (pid is None or e.pid == pid):
            return e
    return None


def table(md, head, rows):
    if md:
        print("| " + " | ".join(head) + " |")
        print("|" + "---|" * len(head))
        for r in rows:
            print("| " + " | ".join(str(c) for c in r) + " |")
        return
    widths = [max(len(str(x)) for x in col) for col in zip(head, *rows)]
    for r in [head] + rows:
        print("  " + "  ".join(str(c).ljust(w) for c, w in zip(r, widths)).rstrip())


def ms(dt):
    return "-" if dt is None else "%d" % round(dt * 1000)


def check_fault(evs, m, next_ts, t_start):
    """(problems, window end, table row) for one fault; next_ts bounds every search."""
    k = KINDS[m.kind]
    slack = HUMAN_SLACK_S if (m.human and "replug" in k) else 0.0
    probs = []
    if "replug" in k and m.replug is None:
        probs.append("no %s marker" % k["replug"])

    # detect
    det_end = min(m.ts + k["detect_s"] + slack, next_ts)
    if m.replug is not None:
        det_end = min(det_end, m.replug.ts)
    det = find(evs, m.ts, det_end, k["detect"])
    if det is None:
        probs.append("no detection within %d ms (%s)" % ((det_end - m.ts) * 1000, k["detect"].desc))

    # recover, in order; a restarted process's lines must come from its new pid
    t0 = m.replug.ts if m.replug is not None else m.ts
    t_lim = min(t0 + k["recover_s"] + slack, next_ts)
    new_pid, t, last, missing = None, t0, None, None
    for want in k["recover"]:
        pid = new_pid if (k["restarts"] and want.proc == m.target) else None
        got = find(evs, t, t_lim, want, pid)
        if got is None:
            missing = want.desc + ("" if pid is None else " from the new pid %d" % pid)
            break
        if k["restarts"] and got.event == "first_heartbeat":
            starts = [e for e in evs if m.ts <= e.ts <= got.ts and e.proc == SUPER and
                      e.event == "child_start" and e.kv.get("name") == m.target]
            new_pid = int(starts[-1].kv["pid"]) if starts else -1
        t, last = got.ts, got
    rec_end = last.ts if (last is not None and missing is None) else t_lim

    # degrade: bounded to this fault
    deg = None
    if k["degrade"] is not None:
        cause = det if k["degrade_from"] == "detect" else m
        if cause is None:
            probs.append("no degradation: no detection to anchor it")
        else:
            g1 = min(cause.ts + k["degrade_s"], next_ts,
                     m.replug.ts if m.replug is not None else rec_end)
            deg = find(evs, cause.ts, g1, k["degrade"])
            if deg is None:
                probs.append("no degradation within %d ms of the %s (%s)" % (
                    k["degrade_s"] * 1000, k["degrade_from"], k["degrade"].desc))
            elif deg.event == "hub_lost" and missing is None:
                back = find(evs, deg.ts, t_lim, ev("alert", "hub_back"))
                if back is None:
                    missing = "alert hub_back (after hub_lost)"
                elif back.ts > last.ts:
                    last = back
    if missing:
        probs.append("no recovery within %d ms of the %s: %s" % (
            (t_lim - t0) * 1000, "replug" if m.replug else "marker", missing))
        last = None

    w_end = last.ts if last is not None else t_lim
    extra = []
    for x in k.get("extra", []):
        e = find(evs, m.ts, min(w_end + 1.0, next_ts), x)
        if e is not None:
            extra.append("%s +%sms" % (x.desc.split()[1], ms(e.ts - m.ts)))
    rec = ms(None if last is None else last.ts - m.ts)
    if m.replug is not None:
        rec += " (%s after replug)" % ms(None if last is None else last.ts - m.replug.ts)
    row = [m.kind + (" (includes human)" if slack else ""), "+%ds" % (m.ts - t_start),
           ms(None if det is None else det.ts - m.ts), ms(None if deg is None else deg.ts - m.ts),
           rec, ", ".join(extra) or "-"]
    return probs, w_end, row


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--log", required=True)
    ap.add_argument("--faults", required=True)
    ap.add_argument("--report-s", type=float, required=True)
    ap.add_argument("--logcat")
    ap.add_argument("--min-hours", type=float, default=0.0)
    ap.add_argument("--min-faults", type=int, default=0)
    ap.add_argument("--warmup-s", type=float)
    ap.add_argument("--strict", action="store_true",
                    help="nothing passes unjudged: N/A fails, every process judged, logcat needed")
    ap.add_argument("--asan-build", action="store_true",
                    help="the binaries were built with ASan: RSS is ASan's allocator, memory is N/A")
    ap.add_argument("--partial", action="store_true",
                    help="the soak is still running: an early check of the journal, never a verdict")
    ap.add_argument("--md", action="store_true", help="tables as markdown (EVALUATION.md)")
    a = ap.parse_args()
    if a.asan_build and a.strict:
        print("soak-check: --asan-build is refused with --strict: a real soak's memory must be judged")
        return 2
    if a.partial and a.strict:
        print("soak-check: --partial is refused with --strict: an early check is not the verdict")
        return 2

    try:
        evs, foreign = read_log(a.log)
        markers, bad_markers = read_faults(a.faults)
        logcat = None
        if a.logcat:
            with open(a.logcat, errors="replace") as f:
                logcat = f.read()
    except OSError as e:
        print("soak-check: cannot read %s: %s" % (e.filename, e.strerror))
        return 2

    results = []
    na = "FAIL" if a.strict else "N/A"

    def add(check, status, msg):
        results.append((check, status))
        print("%s %s: %s" % (status, check, msg))

    sup = [e for e in evs if e.proc == SUPER]

    # start
    starts = [e for e in sup if e.event == "start"]
    t_start = starts[0].ts if starts else (evs[0].ts if evs else 0.0)
    kids = []
    if len(starts) != 1:
        add("start", "FAIL", "%d dlby-super start lines, want exactly 1 (a restart of the "
            "whole tree?)" % len(starts))
    else:
        kv = starts[0].kv
        kids = [c for c in kv.get("children", "").split(",") if c]
        probs = ["no %s=" % k for k in ("wall", "version", "children") if not kv.get(k)]
        try:
            rs_ok = float(kv.get("report_s", "nan")) == a.report_s
        except ValueError:
            rs_ok = False
        if not rs_ok:
            probs.append("report_s=%s, want %g" % (kv.get("report_s"), a.report_s))
        add("start", "FAIL" if probs else "PASS", "; ".join(probs) if probs else
            "wall=%s version=%s report_s=%s children=%d" % (
                kv["wall"], kv["version"], kv["report_s"], len(kids)))
    procs = [SUPER] + kids	# every process a report must cover

    # duration
    exits = [e for e in sup if e.event == "exit"]
    t_last = evs[-1].ts if evs else t_start
    t_end = exits[-1].ts if exits else t_last
    dur = t_end - t_start
    if a.partial:
        add("duration", "N/A", "in progress: %.2f h so far" % (dur / 3600))
    else:
        add("duration", "PASS" if dur >= a.min_hours * 3600 else "FAIL",
            "%.2f h (%d s), want >= %g h" % (dur / 3600, dur, a.min_hours))

    # faults
    faults, probs = [], ["unparsed marker: " + b for b in bad_markers]
    pending = {}
    for m in markers:
        if m.kind in REPLUGS:
            u = pending.pop(REPLUGS[m.kind], None)
            if u is None:
                probs.append("%s with no %s before it" % (m.kind, REPLUGS[m.kind]))
            else:
                u.replug = m
        elif m.kind not in KINDS:
            probs.append("unknown fault kind %s" % m.kind)
        else:
            if "replug" in KINDS[m.kind]:
                pending[m.kind] = m
            faults.append(m)
    if len(faults) < a.min_faults:
        probs.insert(0, "%d faults, want >= %d" % (len(faults), a.min_faults))
    windows, rows = [], []	# windows: (start, end, target)
    for m in faults:
        if a.partial and "replug" in KINDS[m.kind] and m.replug is None:
            # Still unplugged: nothing to judge yet; its window runs to the end.
            windows.append((m.ts, t_last, m.target))
            rows.append([m.kind, "+%ds" % (m.ts - t_start), "-", "-", "in progress (not replugged)", "-"])
            continue
        end_of_m = m.replug.ts if m.replug is not None else m.ts
        nexts = [x.ts for x in markers if x.ts > end_of_m]
        p, w_end, row = check_fault(evs, m, min(nexts) if nexts else float("inf"), t_start)
        probs += ["%s at +%ds: %s" % (m.kind, m.ts - t_start, x) for x in p]
        windows.append((m.ts, w_end, m.target))
        rows.append(row)
    add("faults", "FAIL" if probs else "PASS", "; ".join(probs) if probs else
        "%d faults, each detected, degraded and recovered within its own window" % len(faults))

    def in_window(t, name=None, grace=0.0):
        return any(w0 <= t <= w1 + grace and (name is None or name == tgt)
                   for w0, w1, tgt in windows)

    # cadence: on time, numbered, and each report covering every process
    reps = [e for e in sup if e.event == "report"]
    rcs = [e for e in sup if e.event == "report_child"]
    covered = defaultdict(set)
    for e in rcs:
        covered[e.kv.get("n")].add(e.kv.get("name"))
    # n=0 is super's startup baseline (dlby-super.c: report_system before the
    # main loop starts any child): system line only. Every later report comes
    # from report_all, which logs every child, up or not.
    probs, prev_t, prev_n, worst = [], t_start, -1, 0.0
    for e in reps:
        n = int(e.kv.get("n", "-1"))
        if n != prev_n + 1:
            probs.append("report n=%d after n=%d" % (n, prev_n))
        gap = e.ts - prev_t
        worst = max(worst, gap)
        if gap > a.report_s * 1.1:
            probs.append("%.1f s gap before report n=%d" % (gap, n))
        miss = [] if n == 0 else [p for p in procs if p not in covered[str(n)]]
        if miss:
            probs.append("report n=%d has no report_child for %s" % (n, ",".join(miss)))
        prev_t, prev_n = e.ts, n
    if not reps:
        probs.append("no report lines")
    elif a.partial:
        # Reports must still be coming: the newest line can't be much past the last one.
        if t_last - reps[-1].ts > a.report_s * 1.1:
            probs.append("no report for %.0f s before the newest line (limit %.0f s)" % (
                t_last - reps[-1].ts, a.report_s * 1.1))
    elif reps[-1].kv.get("final") != "1":
        probs.append("the last report is not final=1")
    add("cadence", "FAIL" if probs else "PASS", "; ".join(probs[:5]) if probs else
        "%d reports, each covering all %d processes, worst gap %.2f s (limit %.1f s)" % (
            len(reps), len(procs), worst, a.report_s * 1.1))

    # liveness
    down = [e for e in rcs if e.kv.get("up") != "1" and not in_window(e.ts, e.kv.get("name"))]
    if not rcs:
        add("liveness", "FAIL", "no report_child lines")
    else:
        add("liveness", "FAIL" if down else "PASS",
            "; ".join("%s up=%s in report n=%s" % (e.kv.get("name"), e.kv.get("up"), e.kv.get("n"))
                      for e in down[:5]) if down else
            "%d report_child lines, every child up outside its own fault window" % len(rcs))

    # memory and fds, per (name, pid), after warm-up, away from every fault window
    born = defaultdict(dict)
    for s in starts:
        born[SUPER][s.pid] = s.ts
    for e in sup:
        if e.event == "child_start":
            born[e.kv.get("name")][int(e.kv.get("pid", "0"))] = e.ts
    warm = a.warmup_s if a.warmup_s is not None else max(a.report_s, 0.1 * dur)
    series = defaultdict(list)
    for e in rcs:
        name, pid = e.kv.get("name"), int(e.kv.get("pid", "-1"))
        if pid <= 0 or e.kv.get("up") != "1" or in_window(e.ts, grace=GRACE_S):
            continue
        if e.ts - born[name].get(pid, t_start) < warm:
            continue
        series[(name, pid)].append((int(e.kv.get("rss_kb", "-1")), int(e.kv.get("fds", "-1")),
                                    e.kv.get("cpu_s", "?")))
    proc_rows, mem_bad, fd_bad = [], [], []
    mem_judged, fd_judged = set(), set()
    for (name, pid), s in sorted(series.items(), key=lambda x: born[x[0][0]].get(x[0][1], 0)):
        rss = [x[0] for x in s if x[0] >= 0]
        fds = [x[1] for x in s if x[1] >= 0]
        # RSS (DESIGN §6: growth < 1 MB): no reconnect blips, so max - first.
        if len(rss) >= MEM_MIN_SAMPLES:
            mem_judged.add(name)
            g = max(rss) - rss[0]
            if g >= 1024:
                mem_bad.append("%s[%d] +%d kB (%d -> max %d)" % (name, pid, g, rss[0], max(rss)))
            mem_col = "%d/%d/+%d" % (rss[0], rss[-1], g)
        else:
            mem_col = "n/a (%d samples)" % len(rss)
        # fds: a leak is an fd still held at the end. The min of the first 3 and
        # of the last 3 samples ignores one caught mid-reconnect or mid-rotation.
        if len(fds) >= FD_MIN_SAMPLES:
            fd_judged.add(name)
            base, tail, top = min(fds[:3]), min(fds[-3:]), max(fds)
            if tail > base:
                fd_bad.append("%s[%d] %d fds at the start, %d through the last 3 reports" % (
                    name, pid, base, tail))
            elif top > base + FD_BURST:
                fd_bad.append("%s[%d] fds burst to %d over a baseline of %d" % (name, pid, top, base))
            fd_col = "%d/%d/%d" % (base, tail, top)
        else:
            fd_col = "n/a (%d samples)" % len(fds)
        proc_rows.append([name, pid, len(s), mem_col, fd_col, s[-1][2]])
    # Strict: every process must have been judged, or a leak could hide unjudged.
    for check, bad, judged, need in (("memory", mem_bad, mem_judged, MEM_MIN_SAMPLES),
                                     ("fds", fd_bad, fd_judged, FD_MIN_SAMPLES)):
        unjudged = [p for p in procs if p not in judged]
        if check == "memory" and a.asan_build:
            # ASan's quarantine and metadata grow RSS by design (soak_e2e saw
            # ~100 kB per report); the plain build's soak_e2e judges memory.
            add(check, "N/A", "ASan build: RSS is ASan's allocator, not ours; judged in the plain build")
            continue
        if bad:
            add(check, "FAIL", "; ".join(bad))
        elif not judged or (a.strict and unjudged):
            add(check, na, "not judged for %s (no series with >= %d samples after %.0f s warm-up "
                "away from faults)" % (",".join(unjudged) or "any process", need, warm))
        else:
            add(check, "PASS", "%d processes judged (>= %d samples)%s, %s after %.0f s warm-up" % (
                len(judged), need,
                (", not judged: " + ",".join(unjudged)) if unjudged else "",
                "every RSS growth < 1024 kB" if check == "memory" else
                "none holding more fds at the end than at the start, no burst > +%d" % FD_BURST,
                warm))

    # restarts: each one follows its own, unused marker for that child
    rmarks = [m for m in faults if KINDS[m.kind]["restarts"]]
    used, probs = set(), []
    for e in sup:
        if e.event != "child_restart":
            continue
        name = e.kv.get("name")
        hit = next((i for i, m in enumerate(rmarks) if i not in used and m.target == name and
                    m.ts <= e.ts <= m.ts + KINDS[m.kind]["recover_s"]), None)
        if hit is None:
            probs.append("unexplained restart of %s at +%ds" % (name, e.ts - t_start))
        else:
            used.add(hit)
    ends = [e for e in sup if e.event == "report_end"]
    if a.partial:
        pass	# no report_end until the tree stops
    elif not ends:
        probs.append("no report_end line")
    elif int(ends[-1].kv.get("restarts", "-1")) != len(rmarks):
        probs.append("report_end restarts=%s, %d injected" % (ends[-1].kv.get("restarts"), len(rmarks)))
    add("restarts", "FAIL" if probs else "PASS", "; ".join(probs[:5]) if probs else
        "%d restarts, each explained by its fault" % len(used))

    # errors: E lines outside every fault window
    errs = [e for e in evs if e.lvl == "E" and not in_window(e.ts, grace=GRACE_S)]
    add("errors", "FAIL" if errs else "PASS", "; ".join(e.raw for e in errs[:5]) if errs else
        "no E line outside a fault window (%d inside)" % sum(1 for e in evs if e.lvl == "E"))

    # orderly end: one result, N/A while the soak is still running
    def check_end():
        if a.partial:
            stopped = any(e.event == "stop" for e in sup)
            add("end", "N/A", "in progress: the tree hasn't stopped" if not stopped else
                "a stop line is present: run without --partial for the verdict")
            return
        probs = []
        if not exits or exits[-1].kv.get("code") != "0":
            probs.append("dlby-super exit %s" % (exits[-1].kv.get("code") if exits else "line missing"))
        stops = [e for e in sup if e.event == "stop"]
        if not stops:
            probs.append("no stop line")
        else:
            after = [e for e in sup if e.ts >= stops[-1].ts]
            cexit = [e for e in after if e.event == "child_exit"]
            names = sorted({e.kv.get("name") for e in sup if e.event == "child_start"} | set(kids))
            for n in names:
                if not any(e.kv.get("name") == n and e.kv.get("code") == "0" for e in cexit):
                    probs.append("%s: no child_exit code=0 after stop" % n)
            if "store" in names and cexit and cexit[-1].kv.get("name") != "store":
                probs.append("the last child_exit is %s, want store" % cexit[-1].kv.get("name"))
            kills = [e.kv.get("name") for e in after if e.event == "child_kill"]
            if kills:
                probs.append("child_kill after stop: %s" % ",".join(kills))
        lc = ""
        if logcat is not None:
            kv = dict(KV_RE.findall(logcat))
            lc = " logcat bad=%s contiguous=%s" % (kv.get("bad"), kv.get("contiguous"))
            if kv.get("bad") != "0" or kv.get("contiguous") != "1":
                probs.append("logcat bad=%s contiguous=%s, want 0 and 1" % (
                    kv.get("bad"), kv.get("contiguous")))
        elif a.strict:
            probs.append("no --logcat (required with --strict)")
        add("end", "FAIL" if probs else "PASS", "; ".join(probs) if probs else
            "dlby-super exit 0, every child exit 0, store last, no kills;" + (lc or " no logcat given"))

    check_end()

    # summary
    hub_starts = [e for e in evs if e.proc == HUB and e.event == "start"]
    modes = sorted({e.kv.get("fuse", "?") for e in hub_starts}) or ["?"]
    tf = {}
    for name in ("cap-radar", "cap-radar-left"):
        xs = [e for e in evs if e.proc == name and e.event == "exit" and "target_frames" in e.kv]
        tf[name] = str(sum(int(e.kv["target_frames"]) for e in xs)) if xs else "n/a"
    wcount = Counter("%s %s" % (e.proc, e.event) for e in evs if e.lvl == "W")
    h = "## " if a.md else ""
    print()
    print("%sSummary" % h)
    print("duration %.2f h, %d reports every %g s, fusion mode %s%s" % (
        dur / 3600, len(reps), a.report_s, ",".join(modes), ", strict" if a.strict else ""))
    print("radar targets: right=%s left=%s" % (tf["cap-radar"], tf["cap-radar-left"]))
    print()
    print("%sProcesses (after %.0f s warm-up, away from fault windows)" % (h, warm))
    table(a.md, ["process", "pid", "samples", "rss_kb first/last/growth",
                 "fds start/end/max", "cpu_s"], proc_rows)
    print()
    print("%sFaults (ms from the marker)" % h)
    table(a.md, ["fault", "at", "detect", "degrade", "recover", "capture lines"], rows)
    print()
    print("%sWarnings by event (never fail)" % h)
    table(a.md, ["count", "event"], [[c, k] for k, c in sorted(wcount.items())])
    print("lines not in our format: %d" % len(foreign))
    for line in foreign[:5]:
        print("  " + line[:160])
    print()
    bad = [c for c, s in results if s == "FAIL"]
    if a.partial:
        # Never "PASS": this is an early look at a running soak, not its verdict.
        if bad:
            print("soak-check: PARTIAL FAIL (%s)" % ", ".join(bad))
            return 1
        print("soak-check: PARTIAL OK (in progress; not the soak's verdict)")
        return 0
    if bad:
        print("soak-check: FAIL (%s)" % ", ".join(bad))
        return 1
    print("soak-check: PASS (%d checks%s)" % (len(results), ", strict" if a.strict else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
