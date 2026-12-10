# The 48-hour soak: a walkthrough for Gage

This runs the graded 48 h soak on your Pi, alone. You run a 1 h rehearsal first. Then you
start the soak under systemd and check the journal early. You inject three faults at set times,
stop the soak after 48 h, export the log, run the checker, and send everything back to Jackson.

**Time:** about 1 h 15 min for the rehearsal, 48 h 10 min for the soak, and 20 min to wrap up.
During the soak you're needed four times: a 10-minute early check at the start, then the three
faults (the radar unplug takes about 15 minutes, the other two about 5 each).

Every command runs from your clone of the repo, on the Pi. Lines starting with `$` are commands.
The other lines show what you should see. `…` stands for numbers and times that vary.

**Ground rules for the whole 48 h:**
- Don't reboot, redeploy, move or unplug the Pi, and don't stop or restart `dlby`.
- If something looks wrong, write it down (the time and what you saw) and tell Jackson. **Don't
  fix it during the soak.** A fix in the middle invalidates the run, and the log already
  records everything. The one exception is the early check (section 4), which comes before
  anything is lost.
- The fusion mode comes from `deploy/soak.conf` as committed (`DLBY_FUSE_RADAR=tracks`).
  Don't edit that file.

## 1. Before you start

- [ ] Everything is wired as in `docs/HARDWARE.md`:
  - right radar on UART2 (`/dev/ttyAMA2`), left radar on UART4 (`/dev/ttyAMA4`)
  - sonar TRIG on GPIO 23, ECHO on GPIO 24 (through the divider)
  - right mirror LED on GPIO 17, left mirror LED on GPIO 27, buzzer on GPIO 22
- [ ] Find and label the wire you'll pull during the soak (section 5, fault 2). **Data wire
  only, never 5 V or GND:** the **right radar's data wire**, radar TX → Pi RX, GPIO 5 (UART2).
  The HARDWARE.md pin map is marked draft, so confirm it against your actual wiring. Pulling a
  power wire could brown out the Pi, and that would end the soak.
- [ ] The Pi has stable power (not a laptop USB port) and won't be moved for two days.
- [ ] The journal is kept on disk, not only in RAM. If this prints nothing, tell Jackson
  before going on:
  ```
  $ ls -d /var/log/journal
  /var/log/journal
  ```
- [ ] Build and install:
  ```
  $ git fetch origin && git checkout jackson-m4-2 && git pull
  $ make && make test
  …
  all tests passed (build)
  $ sudo make install
  ```

## 2. Rehearsal (1 hour)

This is a full miniature of the soak, with three faults injected automatically. It runs
everything directly from `build/`, not through systemd.

```
$ sudo systemctl stop dlby
$ sudo make soakcheck SENSORS=real
soakcheck: real sensors, 3600s, reports every 120s, faults: hub_segv@900s sonar_stop@1800s store_kill@2700s -> …/build/soak/<UTC time>
fault-inject: inject=hub_segv target=fuse-hub pid=… (sent SIGSEGV at …)
fault-inject: inject=sonar_stop target=cap-sonar pid=… (sent SIGSTOP at …)
fault-inject: inject=store_kill target=store pid=… (sent SIGKILL at …)
soakcheck: dlby-super exited 0
PASS start: …
…
soak-check: PASS (10 checks, strict)
soakcheck: latency dumps: … .hist files in …
soakcheck: evidence in …/build/soak/<UTC time>
```
A full checker output is quoted at the end of this file (section 9).

**While it runs,** walk or ride past behind the right radar a few times, from about 10 m out, so
the radar has real targets to report.

**When it ends:**
1. Check the last lines:
   - `soak-check: PASS (10 checks, strict)`
   - `soakcheck: latency dumps: N .hist files`, with N of 1 or more
2. **Check the summary's `radar targets` line:**
   ```
   radar targets: right=… left=…
   ```
   **If `right=0`, stop here and tell Jackson before starting the 48 h soak.** It means the
   right radar never produced a target in the hour, and the soak's fusion mode (`tracks`)
   depends on its targets.
3. Send the rehearsal folder to Jackson **whether it passed or not**:
   ```
   $ sudo chown -R "$USER" build/soak
   $ tar czf ~/rehearsal-$(date -u +%Y%m%d).tgz -C build/soak .
   ```
4. **Start the 48 h soak only if the rehearsal passed and `right` is above 0.**

## 3. Start the soak

```
$ sudo systemctl stop dlby
$ [ -d /var/lib/dlby/log ] && sudo mv /var/lib/dlby/log /var/lib/dlby/log.pre-soak-$(date -u +%Y%m%d)
$ sudo install -D -m 0644 deploy/soak.conf /etc/systemd/system/dlby.service.d/soak.conf
$ sudo systemctl daemon-reload
$ sudo systemd-analyze verify /etc/systemd/system/dlby.service
$ date -u +%s > ~/soak-start; date -u
$ sudo systemctl start dlby
$ sudo touch /var/lib/dlby/SOAK_ACTIVE
```
`systemd-analyze verify` should print nothing. **Write down the time `date -u` printed.** That's
the soak's start, and it ends at least 48 h 10 min later.

Check that it came up correctly:
```
$ journalctl -u dlby --since @$(cat ~/soak-start) --no-pager | grep -E ' I (start|first_heartbeat|healthy)'
… dlby-super[…]: dlby-super[…] I start wall=… version=… report_s=600 sched=fifo rt_runtime_us=950000 bin_dir=/opt/dlby/bin children=store,fuse-hub,alert,cap-radar,cap-radar-left,cap-sonar
… dlby-super[…]: store[…] I start dir=/var/lib/dlby/log segment=seg-000001.log next_seq=…
… dlby-super[…]: fuse-hub[…] I start sock=/run/dlby/fuse-hub.sock fuse=tracks hold_ms=500
… (six lines: dlby-super[…] I first_heartbeat name=… ms=…, one per child)
… dlby-super[…]: fuse-hub[…] I healthy
```
- [ ] `report_s=600`, `fuse=tracks`, `sched=fifo`
- [ ] six `first_heartbeat` lines and one `healthy`
- [ ] the latency folder exists:
  ```
  $ sudo ls -ld /var/lib/dlby/lat
  drwx------ … root root … /var/lib/dlby/lat
  ```
- [ ] the scheduling policies:
  ```
  $ ps -eLo pid,cls,rtprio,ni,comm | grep -E 'dlby|cap-|fuse|alert|store'
  ```
  Expect `FF 90` for dlby-super, `FF 80` alert, `FF 70` fuse-hub, `FF 60` for the three cap-*,
  and `TS - 5` for store.

## 4. Early check, about 30 minutes in

This catches a journal problem now rather than after 48 h: lines dropped by journald, a journal
that rotates or isn't kept, or an export the checker can't read. It runs the real checker on the
journal so far, in `--partial` mode, which never prints PASS.

```
$ S=$(cat ~/soak-start)
$ journalctl -u dlby -o short-unix --since @$S --no-pager > /tmp/soak-so-far.log
$ journalctl -t dlby-fault -o short-unix --since @$S --no-pager > /tmp/soak-faults-so-far.log
$ python3 tools/soak-check.py --log /tmp/soak-so-far.log --faults /tmp/soak-faults-so-far.log \
    --report-s 600 --partial | grep -E '^(PASS|FAIL|N/A) |^soak-check:|^lines not'
PASS start: wall=… version=… report_s=600 children=6
N/A duration: in progress: 0.5… h so far
PASS faults: 0 faults, each detected, degraded and recovered within its own window
PASS cadence: … reports, each covering all 7 processes, worst gap 600.… s (limit 660.0 s)
PASS liveness: … report_child lines, every child up outside its own fault window
…
N/A end: in progress: the tree hasn't stopped
lines not in our format: …
soak-check: PARTIAL OK (in progress; not the soak's verdict)
$ journalctl -u systemd-journald --since @$S --no-pager | grep -i -E 'suppressed|rotat|vacuum'
$ journalctl --disk-usage
Archived and active journals take up … on disk.
```
- [ ] `soak-check: PARTIAL OK`, with `start` and `cadence` both PASS (at least 3 reports by
  30 minutes: the start baseline n=0, then one every 10 minutes)
- [ ] `lines not in our format` is small, and the lines it lists are systemd's own (`Started
  dlby.service`, …)
- [ ] the `journalctl -u systemd-journald` line prints **nothing** (nothing suppressed, rotated or
  vacuumed)
- [ ] disk usage is well under 64 M

**If any box isn't ticked, stop the soak (`sudo systemctl stop dlby`) and send Jackson the
output.** It's cheaper to restart now than to lose 48 h.

## 5. During the soak

**Check-ins (any time, they change nothing):**
```
$ journalctl -u dlby --since -15min --no-pager | grep ' I report '
$ journalctl -u dlby --since @$(cat ~/soak-start) --no-pager | grep -E ' E | child_restart | I start '
```
- **Normal:**
  - one `I report n=…` every 10 minutes
  - `state … to=APPROACHING/IN_ZONE` when someone passes
  - `W send_dropped …` during a fault
- **Write down and tell Jackson, but don't fix:**
  - an `E` line, `child_restart` or `child_exit` that isn't one of your three faults
  - a second `dlby-super … I start` (the whole tree restarted)

**About 2 minutes after each fault** (after the replug, for fault 2), run the section 4 commands
again. The `faults` line must count that fault, with nothing listed as missing, and the run must
still end `PARTIAL OK`. That shows the marker and the fault both reached the journal.
```
PASS faults: 1 faults, each detected, degraded and recovered within its own window
```
If it says `FAIL faults`, write the line down and send it to Jackson. Don't inject the fault
again.

### Fault 1: hub crash, between hour 4 and hour 16
```
$ sudo sh tools/fault-inject.sh hub_segv
fault-inject: inject=hub_segv target=fuse-hub pid=… (sent SIGSEGV at …)
watch for: child_exit name=fuse-hub signal=SEGV, child_restart, first_heartbeat name=fuse-hub, healthy
```
In the journal, within about 2 seconds (from a real run, with the prefixes left out):
```
dlby-super[…] E child_exit name=fuse-hub signal=SEGV
dlby-super[…] I child_restart name=fuse-hub in_ms=100
dlby-super[…] I child_start name=fuse-hub pid=… sched=fifo:70
fuse-hub[…] I start sock=/run/dlby/fuse-hub.sock fuse=tracks hold_ms=500
alert[…] I pattern side=right state=BLIND t_ms=…
dlby-super[…] I first_heartbeat name=fuse-hub ms=…
fuse-hub[…] I sensor_up name=sonar
fuse-hub[…] I sensor_up name=radar
fuse-hub[…] I healthy
```
**What you see:** for under 2 seconds, the mirror LEDs blink fast (4 Hz) and the buzzer
chirps twice: that's BLIND, "not protected". Then they go back to normal.
**Write down** the time.

### Fault 2: right radar unplugged for about 10 minutes, between hour 20 and hour 28
```
$ sudo sh tools/fault-inject.sh unplug_radar
>>> Pull the right radar's data (TX) wire NOW. (inject=unplug_radar target=cap-radar pid=…, …)
watch for (about 3 s later): degraded lost=radar; then nothing restarts until replug_radar
```
**Pull the right radar's data wire as soon as you see the prompt.** Leave the radar powered.
Within about 3 seconds:
```
cap-radar[…] W radar_silent dev=/dev/ttyAMA2
fuse-hub[…] W degraded lost=radar reason=stale
alert[…] I pattern side=right state=DEG_CLEAR t_ms=…
```
**What you see and hear:** one short chirp, then the right mirror LED blinks twice every 2 s
(DEG_CLEAR, "sonar only").

Leave it out **for about 10 minutes**. Nothing may restart in that time: no `child_exit` and no
`child_restart` for `cap-radar`. Then:
```
$ sudo sh tools/fault-inject.sh replug_radar
>>> Plug the right radar's data (TX) wire back in NOW. (inject=replug_radar target=cap-radar pid=…, …)
watch for: sensor_up name=radar, healthy
```
**Plug it back in as soon as you see the prompt.** Within a couple of seconds:
```
cap-radar[…] I radar_back silent_ms=…
fuse-hub[…] I sensor_up name=radar
fuse-hub[…] I healthy
alert[…] I pattern side=right state=CLEAR t_ms=…
```
The right LED goes back to its normal "clear" blink (one short blink every 2 s).
**Write down** both times.

### Fault 3: sonar hang, between hour 32 and hour 44
```
$ sudo sh tools/fault-inject.sh sonar_stop
fault-inject: inject=sonar_stop target=cap-sonar pid=… (sent SIGSTOP at …)
watch for (about 5 s later): heartbeat_lost name=cap-sonar, child_kill, child_restart, sensor_up name=sonar, healthy
```
cap-sonar is frozen, not killed. The hub notices in half a second, and the supervisor about
5 seconds later (from a real run):
```
fuse-hub[…] W degraded lost=sonar reason=stale
alert[…] I pattern side=right state=DEG_… t_ms=…
dlby-super[…] E heartbeat_lost name=cap-sonar
dlby-super[…] W child_kill name=cap-sonar signal=KILL
dlby-super[…] E child_exit name=cap-sonar signal=KILL
dlby-super[…] I child_restart name=cap-sonar in_ms=100
dlby-super[…] I first_heartbeat name=cap-sonar ms=…
fuse-hub[…] I sensor_up name=sonar
fuse-hub[…] I healthy
```
**What you see:** a chirp and the right LED's degraded pattern for about 5 seconds, then normal.
**Write down** the time.

## 6. Finish (at least 48 h 10 min after the start)

```
$ sudo systemctl stop dlby
```
- [ ] The mirror LEDs and the buzzer are off and stay off.
- [ ] The latency histograms were written when the processes exited. Expect at least 5: alert's
  `origin_gpio` and `hub_gpio`, and fuse-hub's `cap_radar`, `cap_radar_left` and `cap_sonar`.
  ```
  $ sudo ls -l /var/lib/dlby/lat/
  -rw-r--r-- 1 root root … alert-hub_gpio-….hist
  -rw-r--r-- 1 root root … alert-origin_gpio-….hist
  -rw-r--r-- 1 root root … fuse-hub-cap_radar-….hist
  -rw-r--r-- 1 root root … fuse-hub-cap_radar_left-….hist
  -rw-r--r-- 1 root root … fuse-hub-cap_sonar-….hist
  $ journalctl -u dlby --since @$(cat ~/soak-start) --no-pager | grep lat_dump_failed
  ```
  The second command should print nothing. If files are missing or it prints something, carry
  on anyway, and say so when you send the results.

Then export, check and pack. Run these lines exactly as written:
```
$ S=$(cat ~/soak-start); D=soak-48h-$(date -u +%Y%m%d); mkdir -p ~/$D
$ journalctl -u dlby -o short-unix --since @$S --no-pager > ~/$D/soak-48h.log
$ journalctl -t dlby-fault -o short-unix --since @$S --no-pager > ~/$D/soak-faults.log
$ sudo build/tools/dlby-logcat /var/lib/dlby/log > ~/$D/logcat.txt
$ python3 tools/soak-check.py --log ~/$D/soak-48h.log --faults ~/$D/soak-faults.log \
    --logcat ~/$D/logcat.txt --report-s 600 --min-hours 48 --min-faults 3 --strict --md \
    > ~/$D/check.md; echo "checker exit $?"
$ tail -n 1 ~/$D/check.md
soak-check: PASS (10 checks, strict)
$ sudo cp /var/lib/dlby/lat/*.hist ~/$D/; sudo chown "$USER" ~/$D/*
$ { git describe --always --dirty; uname -a; journalctl --disk-usage; } > ~/$D/system.txt
$ tar czf ~/$D.tgz -C ~ $D
```
**Whatever the checker says, don't rerun the soak and don't edit anything.** Send it as it is.

Put the Pi back to normal:
```
$ sudo rm /etc/systemd/system/dlby.service.d/soak.conf /var/lib/dlby/SOAK_ACTIVE
$ sudo systemctl daemon-reload && sudo systemctl start dlby
```

## 7. What to send Jackson

- [ ] `~/soak-48h-<date>.tgz`, plus `~/rehearsal-<date>.tgz` if you haven't sent it yet
- [ ] the output of the early check (section 4)
- [ ] the soak's start time, and the times of the three faults (and the replug)
- [ ] what you saw and heard at each fault, especially if it differed from this page
- [ ] anything odd during the 48 h (times, and what you noticed), and whether the `.hist` files
  were all there

## 8. Troubleshooting

| Symptom | Meaning | What to do |
|---|---|---|
| `soakcheck: dlby.service is running; stop it first` | the installed service would fight the rehearsal over sensors and GPIO | `sudo systemctl stop dlby`, then run it again |
| `fault-inject: found 0 processes named …` or `found 2 …` | dlby isn't running, or an old copy is still around | `pgrep -a 'dlby\|cap-\|fuse\|alert\|store'`; tell Jackson before going on |
| rehearsal `radar targets: right=0` | the right radar produced no targets | stop and tell Jackson (section 2) |
| `ls -d /var/log/journal`: no such file | the journal lives only in RAM | tell Jackson before starting; it can be made persistent first |
| early check `FAIL cadence` or `FAIL start` | the journal is missing or dropping lines | stop the soak, send the early-check output |
| early check: journald printed `Suppressed …` | journald's rate limit dropped lines | stop the soak, send the early-check output |
| `FAIL faults: … no detection` for the unplug | the wire wasn't pulled within about 30 s of the prompt, or the wrong wire was pulled | send it as it is, with what you pulled and when |
| final `FAIL start: 2 dlby-super start lines` | systemd restarted the whole tree during the soak (super crashed, or the watchdog fired) | send everything as it is; `journalctl -u dlby \| grep -E 'Watchdog\|dlby-super.*I start'` |
| `systemd-analyze verify` prints errors | the drop-in didn't install cleanly | don't start the soak; send the output to Jackson |
| `ls -ld /var/lib/dlby/lat`: no such file | the drop-in's `StateDirectory=dlby/lat` didn't take effect | don't start the soak; send `systemctl cat dlby` to Jackson |

## 9. Reference: a full checker output

From `make soakcheck` in Docker on 2026-12-01 (fake sensors, so `radar targets` is `n/a`; yours
shows numbers, and real sensors make the timings a little different):

```
PASS start: wall=2026-12-01T16:51:25Z version=b8a33d3-dirty report_s=120 children=6
PASS duration: 1.00 h (3600 s), want >= 0 h
PASS faults: 3 faults, each detected, degraded and recovered within its own window
PASS cadence: 32 reports, each covering all 7 processes, worst gap 120.03 s (limit 132.0 s)
PASS liveness: 217 report_child lines, every child up outside its own fault window
PASS memory: 7 processes judged (>= 3 samples), every RSS growth < 1024 kB after 360 s warm-up
PASS fds: 7 processes judged (>= 6 samples), none holding more fds at the end than at the start, no burst > +3 after 360 s warm-up
PASS restarts: 3 restarts, each explained by its fault
PASS errors: no E line outside a fault window (4 inside)
PASS end: dlby-super exit 0, every child exit 0, store last, no kills; logcat bad=0 contiguous=1

Summary
duration 1.00 h, 32 reports every 120 s, fusion mode tracks, strict
radar targets: right=n/a left=n/a

Processes (after 360 s warm-up, away from fault windows)
  process         pid   samples  rss_kb first/last/growth  fds start/end/max  cpu_s
  dlby-super      292   28       2248/2248/+0              10/10/10           1.52
  store           295   19       1420/1420/+0              9/9/9              8.08
  fuse-hub        296   4        2084/2084/+0              n/a (4 samples)    2.03
  alert           297   28       2084/2084/+0              7/7/7              1.11
  cap-radar       299   28       1480/1480/+0              5/5/5              2.59
  cap-radar-left  300   28       1412/1480/+68             5/5/5              2.35
  cap-sonar       301   12       1420/1488/+68             5/5/5              2.69
  fuse-hub        2103  21       2084/2084/+0              11/11/11           6.82
  cap-sonar       3912  13       1420/1420/+0              5/5/5              2.91
  store           5697  6        1448/1448/+0              9/9/9              2.74

Faults (ms from the marker)
  fault       at      detect  degrade  recover  capture lines
  hub_segv    +900s   2       106      2634     -
  sonar_stop  +1800s  4712    459      5318     -
  store_kill  +2700s  3       -        185      -

Warnings by event (never fail)
  count  event
  2      cap-radar send_dropped
  1      cap-radar-left send_dropped
  1      cap-sonar send_dropped
  1      dlby-super child_kill
  1      fuse-hub degraded
lines not in our format: 0

soak-check: PASS (10 checks, strict)
```

`n/a (4 samples)` for the first fuse-hub is fine: that pid was crashed at 15 min. The process is
judged on its restarted pid, and `--strict` needs every process judged, not every pid.
