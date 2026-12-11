#!/usr/bin/env python3
"""Plot per-process RSS and CPU over a soak, from dlby-super's report lines.

Usage: tools/soak-plot.py <journal-final.log> <out-dir>

Reads the `report n=` and `report_child n=` lines written every DLBY_REPORT_S by
the dlby-super of the run (the last one that logged `start wall=`), and writes:
  <out-dir>/footprint.csv  one row per process per report
  <out-dir>/footprint.png  one row of panels per process: RSS, and CPU % over
                           each report interval (needs matplotlib)

Development tool only: never deployed, no part of a graded mechanism.
"""
import csv
import os
import re
import sys

START = re.compile(r"dlby-super\[(\d+)\] I start wall=")
REPORT = re.compile(r"dlby-super\[(\d+)\] I report n=(\d+) uptime_s=(\d+) ")
CHILD = re.compile(r"dlby-super\[(\d+)\] I report_child n=(\d+) name=(\S+) pid=(\d+) "
                   r".*?restarts=(\d+) rss_kb=(\d+) cpu_s=([\d.]+) fds=(\d+)")

ORDER = ["dlby-super", "alert", "fuse-hub", "cap-radar", "cap-radar-left", "cap-sonar", "store"]

# Reference palette (dataviz skill, references/palette.md), light mode.
INK, INK2, GRID, AXIS, SERIES = "#191919", "#666666", "#e7e7e7", "#c2c2c2", "#257de0"


def parse(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
    supers = [m.group(1) for m in map(START.search, lines) if m]
    if not supers:
        sys.exit("soak-plot: no 'dlby-super ... I start wall=' line in " + path)
    sup = supers[-1]
    uptime = {}
    rows = []
    for line in lines:
        m = REPORT.search(line)
        if m and m.group(1) == sup:
            uptime[int(m.group(2))] = int(m.group(3))
            continue
        m = CHILD.search(line)
        if m and m.group(1) == sup:
            rows.append({"n": int(m.group(2)), "name": m.group(3), "pid": int(m.group(4)),
                         "restarts": int(m.group(5)), "rss_kb": int(m.group(6)),
                         "cpu_s": float(m.group(7)), "fds": int(m.group(8))})
    rows = [r for r in rows if r["n"] in uptime]
    if not rows:
        sys.exit("soak-plot: no report_child lines for dlby-super[%s]" % sup)
    for r in rows:
        r["hours"] = uptime[r["n"]] / 3600.0
    # CPU % over the interval since the previous report; blank across a restart,
    # because the new process's cpu_s starts from 0 at an unknown time.
    prev = {}
    for r in rows:
        p = prev.get(r["name"])
        r["cpu_pct"] = ""
        if p and p["pid"] == r["pid"] and uptime[r["n"]] > uptime[p["n"]]:
            r["cpu_pct"] = 100.0 * (r["cpu_s"] - p["cpu_s"]) / (uptime[r["n"]] - uptime[p["n"]])
        prev[r["name"]] = r
    return sup, rows


def write_csv(rows, path):
    cols = ["n", "hours", "name", "pid", "restarts", "rss_kb", "fds", "cpu_s", "cpu_pct"]
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            out = dict(r, hours="%.3f" % r["hours"])
            if out["cpu_pct"] != "":
                out["cpu_pct"] = "%.4f" % out["cpu_pct"]
            w.writerow(out)


def plot(rows, path):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("soak-plot: matplotlib not installed; wrote the CSV only", file=sys.stderr)
        return False
    names = [n for n in ORDER if any(r["name"] == n for r in rows)]
    names += sorted({r["name"] for r in rows} - set(names))
    rss_max = max(r["rss_kb"] for r in rows)
    cpu_max = max([r["cpu_pct"] for r in rows if r["cpu_pct"] != ""] or [0.0])
    end = max(r["hours"] for r in rows)

    plt.rcParams.update({"font.size": 9, "text.color": INK, "axes.labelcolor": INK2,
                         "xtick.color": INK2, "ytick.color": INK2})
    fig, axes = plt.subplots(len(names), 2, figsize=(10, 1.25 * len(names) + 1.2),
                             sharex=True, squeeze=False)
    for i, name in enumerate(names):
        mine = [r for r in rows if r["name"] == name]
        restarts = [b["hours"] for a, b in zip(mine, mine[1:]) if b["pid"] != a["pid"]]
        rss = axes[i][0]
        cpu = axes[i][1]
        rss.plot([r["hours"] for r in mine], [r["rss_kb"] / 1024 for r in mine],
                 color=SERIES, linewidth=2)
        pts = [r for r in mine if r["cpu_pct"] != ""]
        cpu.plot([r["hours"] for r in pts], [r["cpu_pct"] for r in pts],
                 color=SERIES, linewidth=2)
        rss.set_ylim(0, rss_max / 1024 * 1.25)
        cpu.set_ylim(0, max(cpu_max * 1.25, 0.05))
        last = mine[-1]
        rss.text(1.0, 0.92, "%.2f MiB" % (last["rss_kb"] / 1024), transform=rss.transAxes,
                 ha="right", va="top", color=INK2)
        rss.text(0.0, 1.04, name, transform=rss.transAxes, ha="left", va="bottom",
                 color=INK, fontweight="bold")
        # Two restarts inside one report interval show as one pid change, so the
        # count comes from super's own restarts= field.
        n_restarts = mine[-1]["restarts"] - mine[0]["restarts"]
        if restarts:
            for h in restarts:
                for ax in (rss, cpu):
                    ax.axvline(h, color=INK2, linewidth=1, linestyle=":")
            cpu.text(0.0, 1.04, "%d restarts; dotted = first report with a new pid" % n_restarts,
                     transform=cpu.transAxes, ha="left", va="bottom", color=INK2)
        for ax in (rss, cpu):
            ax.set_xlim(0, end)
            ax.grid(axis="y", color=GRID, linewidth=0.8)
            ax.set_axisbelow(True)
            for side in ("top", "right"):
                ax.spines[side].set_visible(False)
            for side in ("left", "bottom"):
                ax.spines[side].set_color(AXIS)
    axes[0][0].set_title("RSS (MiB)", loc="right", color=INK2, fontsize=9)
    axes[0][1].set_title("CPU % per report interval", loc="right", color=INK2, fontsize=9)
    for ax in axes[-1]:
        ax.set_xlabel("hours since start")
    fig.suptitle("Per-process footprint over the soak (dlby-super report lines)",
                 x=0.01, ha="left", color=INK, fontsize=11)
    fig.tight_layout()
    fig.savefig(path, dpi=150, facecolor="#ffffff")
    plt.close(fig)
    return True


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: soak-plot.py <journal-final.log> <out-dir>")
    sup, rows = parse(sys.argv[1])
    os.makedirs(sys.argv[2], exist_ok=True)
    csv_path = os.path.join(sys.argv[2], "footprint.csv")
    write_csv(rows, csv_path)
    print("soak-plot: dlby-super[%s], %d rows -> %s" % (sup, len(rows), csv_path))
    png = os.path.join(sys.argv[2], "footprint.png")
    if plot(rows, png):
        print("soak-plot: -> " + png)


if __name__ == "__main__":
    main()
