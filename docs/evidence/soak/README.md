# 48-hour soak, Pi 5 "hoopty", 2026-12-05 to 2026-12-07

The raw files here are unedited, exported on the Pi after the run:

| File | What |
|---|---|
| `START`, `END` | `date -Is` at start and end |
| `NOTES` | Faults injected, written by hand at the time |
| `journal-final.log` | `journalctl -u dlby -o short-iso --since START`, after the stop |
| `logcat.txt` | `dlby-logcat /var/lib/dlby/log` over the store's log |

The store's log itself (135 MB, 17 segments) is in the submission tar only.

## Setup
- **Build:** 497e09f, installed with `sudo make install` and run by systemd (`dlby.service`, root, `sched=fifo`).
- **Processes:** all six children (store, fuse-hub, alert, cap-radar, cap-radar-left, cap-sonar).
- **Hardware:**
  - wall power, Pi indoors;
  - both radars and the ultrasonic on the breadboard;
  - no LEDs or buzzer wired yet: alert drove GPIO 17, 27 and 22 with nothing attached.
- **Persistent journal:** enabled first, so a reset couldn't lose the log.
- **First line of `journal-final.log`:** the walk-up run stopping (`dlby-super[2170]`), because the export starts at the soak's first second.

## Result
| | |
|---|---|
| Runtime | 58 h 6 min (`report_end reports=117 uptime_s=209161`) |
| End | Orderly: every child `exit code=0`, super `exit code=0`, `outputs_off gpio=17,27,22`, `Deactivated successfully` |
| Restarts | 4 (`restarts=4`), all from the injected `kill -9` |
| Store | 3 718 478 records, `bad=0 contiguous=1`, `refused=0 rejected=0`. The one dropped record (`gap_dropped=1`) is the hub's first message, sent before store was connected |
| Radar frames | right 143 240, left 153 572; `bad_payload=0 bad_len=0 bad_tail=0 dropped=0` on both |
| CPU | `Consumed 5min 54.444s CPU time` for the whole tree, about 0.17% |

## Faults, matched to the log
**`kill -9 cap-sonar`, 4 of 4 recovered.** Each one logged `E child_exit name=cap-sonar signal=KILL`, `child_restart in_ms=100`, `child_start`, and `first_heartbeat ... ms=60`. Each restart began within about 5 s of its NOTES time (the delay is typing the sudo password).

| NOTES | Log |
|---|---|
| Dec 6 19:24:14 | 19:24:17 |
| Dec 6 22:47:36 | 22:47:41 |
| Dec 7 22:38:37 | 22:38:41 |
| Dec 7 22:40:44 | 22:40:44 |

**Right radar unplugged (pin 29).** When the line was actually broken, the loss was detected 3 s after the last frame. The log shows `W radar_silent dev=/dev/ttyAMA2`, then `W degraded lost=radar reason=stale`, then the right side going to a `DEG_` state:

| Detected | Recovered (`sensor_up name=radar`) | Down for |
|---|---|---|
| Dec 7 18:13:51 | 18:25:11 | 11 min |
| Dec 7 18:25:24 | 22:31:24 | 4 h |
| Dec 7 22:31:51 | 22:32:21 | 30 s |

During the 4-hour outage, the right side ran on the ultrasonic alone and nothing else was affected.

**Two notes with no detected fault.** The NOTES entries at Dec 6 19:23:41 and Dec 7 18:12:42–18:13:07 have no `radar_silent` after them. The right radar kept delivering frames: cap-radar even logged a target at 18:13:33. So the line wasn't actually broken (the wire stayed in contact, or a different wire was pulled). These are faults not applied, not detections missed.

**Unplanned, explained.** These were caused by handling the breadboard and aren't in NOTES:
- **Left radar, Dec 6 13:43:29–13:54:23** (`radar_back silent_ms=656987`) and **Dec 7 22:34:54–22:37:30** (`silent_ms=159366`). Both were detected (`lost=radar_left`) and both recovered.
- **All 40 `sonar_lost reason=no_echo` lines**: Dec 7 18:xx–22:xx, while the jumpers were being pulled. There were none in the other ~54 h.

## Finding: the 3 s radar-loss limit is too tight
There are 14 short radar losses that nobody caused: 6 on the right and 8 on the left. Each logged `radar_silent`, then `radar_back` in the same second, with `silent_ms` between **3032 and 3676**.
- No frame was ever corrupted (`bad_len=0 bad_tail=0 bad_payload=0`, on both radars).
- The left radar wasn't touched for most of them.

So this isn't wiring: the LD2451 occasionally leaves about 3.0–3.7 s between empty frames, and the 3 s limit counts that as a loss. Raising the limit (it's in `src/hub/health.h`) is a team decision, recorded in EVALUATION.md.

## Also seen
`fuse-hub counts n=117` gives `right_in_zone=752 left_approach=776 right_approach=6`. These came from real radar targets near the soak spot (`target_frames` 6387 right, 6125 left). `zone_unconfirmed=769` counts ultrasonic zone hits with no radar track behind them. At the walk-up, the ultrasonic alone gave `DEG_IN_ZONE`, so it sees a fixed object within about 4 m in this spot.
