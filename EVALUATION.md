# Evaluation: Don't Look Behind You

Still to come: latency under CPU load, the SCHED_FIFO vs normal scheduling
comparison (mechanism C), and the domain metric.

## 48-hour soak
**Raw evidence:** `docs/evidence/soak/`: the journal, `dlby-logcat` output and the
fault notes, unedited. That folder's README matches every fault to its log lines.

### Method
- **Build and service:** build 497e09f, installed with `sudo make install` and run by systemd as `dlby.service` (root, SCHED_FIFO).
- **Processes:** all six children: store, fuse-hub, alert, cap-radar, cap-radar-left and cap-sonar.
- **Hardware and power:** Pi 5 on wall power, indoors, with both LD2451 radars and the HC-SR04 on a breadboard. The mirror LEDs and buzzer weren't wired yet, so alert drove GPIO 17, 27 and 22 with nothing attached.
- **Logging:** the journal was made persistent first, so a reset couldn't lose the log. dlby-super logged a system line and one line per process every 30 min.
- **Faults:** injected by hand and noted with a timestamp in `NOTES`.

### Result
| | |
|---|---|
| Runtime | **58 h 6 min** (2026-12-05 12:35:20 to 12-07 22:41:21 MST), 117 reports |
| End | Orderly: every child `exit code=0`, then dlby-super, then `outputs_off`, then systemd `Deactivated successfully` |
| Unplanned restarts | **0**. All 4 restarts were the injected `kill -9` |
| Stored records | 3 718 478 in 17 segments; `dlby-logcat`: **`bad=0 contiguous=1`** |
| Records lost | 1: the hub's first message, sent before store was connected, counted as `gap_dropped=1` |
| Radar frames | right 143 240, left 153 572; **0 bad, 0 dropped** |

### Resource footprint
All values are from the 30-minute `report_child` lines, n = 116–117 per process.

| Process | Scheduling | RSS (KiB), min / max | Open fds, min / max | CPU over 58 h (s) |
|---|---|---|---|---|
| dlby-super | FIFO 90 | 2336 / 2336 | 10 / 10 | 26.0 |
| alert | FIFO 80 | 2176 / 2176 | 8 / 8 | 16.7 |
| fuse-hub | FIFO 70 | 2176 / 2176 | 11 / 11 | 66.5 |
| cap-radar | FIFO 60 | 2160 / 2160 | 7 / 7 | 21.6 |
| cap-radar-left | FIFO 60 | 2160 / 2160 | 7 / 7 | 21.7 |
| cap-sonar | FIFO 60 | 2160 / 2160 | 9 / 9 | (restarted 4 times) |
| store | normal | 1568 / 1568 | 9 / 9 | 80.9 |

- **No leaks:** RSS and open-fd counts didn't change by a single KiB or fd over 58 h. That includes cap-sonar across its 4 restarts.
- **CPU:** the system averaged **0.13%** (max 0.4%). systemd counted 5 min 54 s of CPU for the whole tree.
- **Temperature and memory:** 40.3–43.6 °C. Available memory stayed between 3.67 and 3.69 GB.

![Per-process RSS and CPU over the soak](docs/evidence/soak/footprint.png)

The plot and `footprint.csv` are made by `tools/soak-plot.py docs/evidence/soak/journal-final.log docs/evidence/soak`.
- **RSS** is flat for every process.
- **CPU per 30-minute interval** stays under 0.07% for every process.
- **The CPU dip in store and fuse-hub at hours 54–58** is the 4-hour right-radar outage (Dec 7 18:25–22:31): fewer radar messages to fuse and store.

### Fault injection
Each row of DESIGN.md §3, and whether the soak exercised it:

| DESIGN §3 row | Injected | What the system did | Log |
|---|---|---|---|
| radar dead or unplugged | right radar TX (pin 29) pulled; 3 real breaks | Loss detected 3 s after the last frame (the limit then); the right side ran on the ultrasonic alone, once for **4 h**; recovered on replug | `cap-radar W radar_silent dev=/dev/ttyAMA2`, then `fuse-hub W degraded lost=radar reason=stale`, then `sensor_up name=radar` |
| left radar dead or unplugged | unplanned: the breadboard was handled twice (11 min and 2.6 min) | Detected, the left side went BLIND, recovered | `radar_silent dev=/dev/ttyAMA4`, `radar_back silent_ms=656987` |
| ultrasonic dead or unplugged | unplanned: jumpers knocked while pulling pin 29 (40 times, Dec 7 evening only) | Detected each time; the right side went DEG on the radar alone, recovered | `cap-sonar W sonar_lost reason=no_echo pings=8`, `degraded lost=sonar reason=stale` |
| `cap-*` crash | `kill -9 cap-sonar`, 4 times | Hub saw EOF at once; super restarted it in 100 ms, first heartbeat 60 ms later, the hub back to `healthy` | `fuse-hub W degraded lost=sonar reason=eof`, `dlby-super E child_exit name=cap-sonar signal=KILL`, `child_restart in_ms=100` |
| all sensors lost, `fuse-hub` crash, `alert` crash, child hang, `store` crash, SD full, power cut, `dlby-super` crash | not injected in the soak | — | Still to test |

Two `NOTES` entries (Dec 6 19:23 and Dec 7 18:12) didn't break the line: cap-radar kept
receiving frames, and even logged a target, so these were faults not applied rather
than detections missed.

### Finding: the radar-loss limit was too tight
- **What happened:** 14 radar losses that nobody caused, 6 right and 8 left. Each one logged `radar_silent` and then `radar_back` in the same second, with `silent_ms` between **3032 and 3676**.
- **Why it wasn't wiring:** there were no bad frames on either radar, and the left radar wasn't being touched. So the LD2451 itself sometimes goes 3.0–3.7 s between empty frames, and the 3 s limit called a healthy radar lost.
- **Fix:** the limit was raised to **5 s** after the soak (90d9f9c, agreed by both partners), and `test_soak_gap_keeps_radar_up` pins the 3676 ms gap.
- **Trade-off:** a real unplug now takes up to 5 s to show as degraded.
- **Caveat:** the soak ran the 3 s build. The 5 s limit hasn't had its own long run yet.

### Latency during the soak (idle CPU)
From the end-of-soak histograms (`final=1` lines):

| Path | n | p50 | p99 | max |
|---|---|---|---|---|
| cap-radar → fuse-hub | 143 240 | 14 µs | 20 µs | 51 µs |
| cap-radar-left → fuse-hub | 153 572 | 14 µs | 20 µs | 59 µs |
| fuse-hub → GPIO write (alert) | 1 526 | 27 µs | 37 µs | 42 µs |
| reading origin → GPIO write | 1 526 | 61 µs | 57.8 ms | 57.8 ms |
| cap-sonar → fuse-hub | 3 418 518 | 57.9 ms | 57.9 ms | 57.9 ms |

**The sonar path is the slow one.** cap-sonar classifies each ping at the *next* 60 ms tick, so every reading reaches the hub about one tick late. State changes caused by the sonar inherit that delay, which is why reading origin → GPIO write has a p99 of 57.8 ms. This comes from cap-sonar's design, not from scheduling. These are idle-CPU numbers; the loaded runs and the SCHED_FIFO comparison are in their own section.

## Limitations
Stated against the constraints and substitutions in DESIGN.md §5.

- **Radar range on cyclists is unproven.** The go/no-go test from PROBLEM.md, a cyclist passing at ≥ 20 m, hasn't been run. The furthest detection we've logged is a person on foot at 9 m (`docs/evidence/radar-targets-pi.txt`).
- **Coarse radar data.** The LD2451 reports whole metres and whole km/h, and only targets moving toward it. A slow cyclist can't be told from a walker.
- **Only one ultrasonic.** The left side gets the radar's APPROACHING warning only, never a confirmed IN_ZONE.
- **The HC-SR04 is not waterproof.** The JSN-SR04T for an outdoor pod wasn't fitted, so all ultrasonic results are from indoors.
- **Never mounted on a car.**
  - Every run was on a bench, indoors, on wall power.
  - The 12 V supply, the cable runs to the pods, and the car's own motion are untested.
  - We have no measurements while driving.
- **Sonar latency.** cap-sonar classifies each ping at the next 60 ms tick, so every ultrasonic reading reaches fusion about 58 ms late. That is the end-to-end p99 in the soak.
- **Single-sensor warnings can false-alarm.** In degraded mode the ultrasonic alone warns. In the soak spot it saw a fixed object within about 4 m, so with the right radar unplugged the right side sat in `DEG_IN_ZONE`.
- **The 5 s radar-loss limit** came from the soak, which ran the 3 s build. It hasn't had its own long run, and a real unplug now takes up to 5 s to show as degraded.
- **Faults injected on the real system:** in the soak, these were limited to sensor unplugs and `kill -9 cap-sonar`. The other rows of DESIGN.md §3 are covered by the end-to-end tests with fake sensors (`hub_e2e`, `super_e2e`, `store_e2e`, `alert_e2e`, `test_seglog`), not on the installed service. The hardware watchdog (systemd itself hanging) is untested.
- **The mirror LEDs and buzzer weren't wired during the soak.** The soak shows the patterns alert chose and its `write_errs=0`, not light on a mirror.
- **Stock kernel.** It isn't PREEMPT_RT, so non-preemptible kernel sections are unbounded. SCHED_FIFO bounds scheduling delay, not those.
