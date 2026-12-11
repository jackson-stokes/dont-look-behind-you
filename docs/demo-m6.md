# M6 demo day: script and walkthrough (Gage and Jackson)

About 30 minutes, in three parts (handout §11):
1. **Live demo** (about 10 min). The graders unplug something at a moment they choose.
2. **Individual defenses.**
3. **Live modification**, each of us alone at the keyboard.

**What's graded in the demo:**
- graceful degradation;
- honest reporting through our own interface (the mirror LEDs and buzzer);
- the log line proving the system noticed.

**Setup:** two Terminal windows on the laptop, both SSH'd into the Pi (`ssh yeahbrah@10.0.0.123`).
- **T1** shows the live log and is never typed into once started.
- **T2** is where every command goes.

Copy only the grey command boxes. "Say" lines are talking points; put them in your own words.

---

## Part A: the night before
**A1. Hardware** (Pi **off** while wiring)
- Both radars:
  - right radar TX → **pin 29**, RX → pin 7;
  - left radar TX → **pin 33**, RX → pin 32.
- Sonar:
  - TRIG → pin 16;
  - ECHO → 10k → **pin 18**, and pin 18 → 20k → GND.
- Right mirror LED: pin 11 → 330 Ω → LED → GND.
- Left mirror LED: pin 13 → 330 Ω → LED → GND.
- Buzzer, if wired: pin 15 → 1 kΩ → 2N2222 base.
- Press every jumper in firmly.
- **Label the three wires the graders are likely to pull:** pin 29 (right radar), pin 33 (left radar), pin 18 (sonar ECHO). Pull by the plastic housing, never 5 V or GND.
- Point the ultrasonic at **open space** at least 4 m deep. If it sees a wall, the right side sits in `DEG_IN_ZONE` whenever its radar is out, and the buzzer beats every second.

**A2. LED test, with the service stopped**
```sh
sudo systemctl stop dlby
sudo pinctrl set 17 op dh; sleep 1; sudo pinctrl set 17 dl; sudo pinctrl set 27 op dh; sleep 1; sudo pinctrl set 27 dl
sudo systemctl start dlby
```
Wait for: the right LED, then the left LED, each lit for 1 s.

**A3. Check the build matches the submission**
```sh
cd ~/dlby-src && git pull && git log --oneline -1 && make && make test 2>&1 | tail -2 && sudo make install && sudo systemctl daemon-reload && sudo systemctl restart dlby
```
Wait for: `all tests passed (build)`.

**Know the answer if asked:** the soak ran `497e09f`, and the demo runs the submitted
code. The only change to the product since the soak is the radar-loss limit (3 s → 5 s),
made *because of* the soak.

**A4. Rehearse Part C once, end to end**, including every fault in C5. Then rehearse the
live modifications in Part E without the agent.

---

## Part B: 10 minutes before
**B1. T1: the live log** (leave it running; it's what the graders watch)
```sh
journalctl -u dlby -f -n 0 | grep --line-buffered -E 'state side=|degraded|blind|healthy|sensor_up|radar_silent|radar_back|sonar_lost|sonar_back|child_|heartbeat_lost|outputs_forced_off|hub_lost|I target'
```

**B2. T2: health check**
```sh
systemctl is-active dlby; journalctl -u dlby --no-pager --since "-10 min" | grep -E 'start wall|healthy' | tail -2
```
Wait for:
- `active`;
- a `start wall=… version=…` line;
- `fuse-hub … I healthy`.

Both mirror LEDs should give a **short blink every 2 s**: that's CLEAR, which means "watching, nothing there".

If it isn't healthy, see Part D.

**LED cheat sheet** (keep it on paper next to you):

| State | Mirror LED | Buzzer | Means |
|---|---|---|---|
| CLEAR | short blink every 2 s | silent | watching, nothing there |
| APPROACHING | **solid** | silent | the radar sees something closing |
| IN_ZONE (right only) | **solid** | beeps 4×/s | radar and ultrasonic agree: someone is beside the car |
| DEG_CLEAR | double blink every 2 s | one chirp on entry | a sensor is lost on that side; the other is still watching |
| DEG_APPROACHING | flashes 1×/s | silent | warning from the surviving sensor only |
| DEG_IN_ZONE | flashes 1×/s | beep every 1 s | ultrasonic alone sees something close |
| BLIND / HUB_LOST | fast blink 4×/s | double chirp every 30 s | that side can't see anything. **Don't trust it** |
| dark | off | off | not running. The supervisor and systemd force the outputs low when alert dies |

---

## Part C: the demo script
**C1. The problem (Gage, 1 min)**
> **Say:**
> - A driver turning or changing lanes doesn't see a cyclist coming up in the blind spot, and turns across them. The right-hook is the classic case.
> - Factory blind-spot monitoring is missing on older cars and tuned for cars, not bikes.
> - A phone can't do it: the sensors have to be outside the car, aimed at the blind spot, awake the whole drive.

**C2. The hardware (Gage, 1 min)**, pointing at the breadboard
> **Say:**
> - **Radars:** two 24 GHz LD2451s, one looking back along each side, on their own UARTs. They report range, speed and direction, out to about 9 m on foot so far.
> - **Ultrasonic:** one HC-SR04 beside the right radar. It confirms someone is right beside the car.
> - **Warnings:** the left side gets the radar's early warning; the right side also gets the confirmed one.
> - **Alert:** the LEDs stand in for the side-mirror lights, plus a buzzer.

**C3. The architecture (Jackson, 2 min).** T2:
```sh
ps -eo pid,cls,rtprio,rss,comm | grep -E 'dlby-super|fuse-hub|alert|cap-|store'
```
> **Say:**
> - **Processes:** one per job, each its own process, under `dlby-super`.
> - **Data flow:** the capture processes send to `fuse-hub` over Unix sockets. It fuses per side, sends states to `alert` and everything to `store`.
> - **Supervision:** every child heartbeats to the supervisor. A crash or hang is restarted in 100 ms, with backoff.
> - **Scheduling:** point at the `FF` / rtprio column. The alert chain runs SCHED_FIFO: alert 80, hub 70, capture 60. `store` runs at normal priority, so disk I/O never delays a warning.
> - **Boundary:** no network calls. The systemd unit allows Unix sockets only.

**C4. Live walk-up (Gage walks, Jackson narrates)**
1. Gage starts about 8 m back, **directly in front of the right radar**, and walks toward it at normal pace until beside the ultrasonic.
   - Expect in T1: `I target …`, `state side=right … to=APPROACHING` (if first seen beyond about 4 m), then `to=IN_ZONE`.
   - **The right LED goes solid**, then the buzzer beeps.
2. Gage steps away.
   - Expect: back to `to=CLEAR` within a few seconds; short blinks again.
3. Same toward the **left radar**.
   - Expect: `state side=left … to=APPROACHING`; **the left LED goes solid**.

> **Jackson says:**
> - **Right side:** the radar sees him closing, so it goes to APPROACHING and the LED goes solid. Once the ultrasonic confirms someone beside the car, it's IN_ZONE and the buzzer comes in.
> - **Left side:** the left has no ultrasonic, so it stops at APPROACHING.

**C5. The graders' fault**: answer as a tag team. **Say what you expect *before* it
appears, and point at the T1 line when it does.**

| They do | What appears (T1) | LEDs | Who explains |
|---|---|---|---|
| **Pull pin 29** (right radar TX) | within **5 s**: `cap-radar W radar_silent dev=/dev/ttyAMA2`, `fuse-hub W degraded lost=radar reason=stale`, `state side=right … to=DEG_CLEAR` | right: double blink + one chirp; left unchanged | **Gage**: no valid frame for 5 s; why 5 s (the soak). **Jackson**: the right side runs on the ultrasonic alone |
| …replug it | `radar_back silent_ms=…`, `sensor_up name=radar`, `healthy`, `to=CLEAR` | back to short blinks | Gage |
| **Pull pin 33** (left radar TX) | within 5 s: `radar_silent dev=/dev/ttyAMA4`, `degraded lost=radar_left`, `state side=left … to=BLIND` | left: fast 4 Hz blink; right unchanged | **Gage**: the same detection. **Jackson**: the left has nothing else, so it says BLIND instead of pretending it's clear |
| **Pull pin 18** (sonar ECHO) | within about 0.5 s (8 pings): `cap-sonar W sonar_lost reason=no_echo pings=8`, `degraded lost=sonar`, `state side=right … to=DEG_CLEAR` | right: double blink | **Gage**: with no echo edge, cap-sonar sends nothing, so the hub sees silence. **Jackson**: the right falls back to radar-only warnings |
| **Pull everything** | `fuse-hub E blind lost=radar,sonar,radar_left` | both: fast blink + double chirp | Jackson |
| **Kill a process**, e.g. `sudo kill -9 $(pgrep -x cap-sonar)` | `dlby-super E child_exit name=cap-sonar signal=KILL`, `child_restart in_ms=100`, `child_start`, `first_heartbeat`, `healthy` | brief DEG, then back | **Jackson** |
| **Kill alert** | `child_exit name=alert …`, **`outputs_forced_off gpio=17,27,22`**, restart | **go dark**, then resume | **Jackson**: dark means not running. A dead alert can't leave a light stuck on |
| **Kill fuse-hub** | `child_exit name=fuse-hub`, restart in 100 ms; if it's down more than 1 s, `alert W hub_lost` | possibly a fast blink (HUB_LOST), then back | Jackson |

> **If they ask "how do you know it noticed?":** point at the `W degraded` or `E child_exit` line in T1. It's also stored in the journal for good: `journalctl -u dlby --since "-5 min"`.

**C6. The evidence (2 min)**
> **Gage says:**
> - **The soak:** 58 hours, zero unplanned restarts, store `bad=0 contiguous=1` over 3.7 M records, memory and file counts flat for every process (show `docs/evidence/soak/footprint.png`).
> - **What it found:** 14 false radar losses, which is why the limit is now 5 s. Everything is in `docs/evidence/soak/README.md`.
>
> **Jackson says:** the latency results and the SCHED_FIFO comparison, from `EVALUATION.md`.

---

## Part D: if something goes wrong
| Symptom | Do |
|---|---|
| `systemctl is-active dlby` isn't `active` | `sudo systemctl restart dlby`, then B2 |
| Never `healthy`, `degraded lost=sonar` repeating | Reseat the sonar jumpers and divider. In T1, `sonar_up` then `healthy` |
| `degraded lost=radar` or `radar_left` with nothing unplugged | Reseat pins 29/7 or 33/32. Then wait 5 s for `radar_back` |
| Walk-up gives no `I target` | Walk **straight at the radar's face**, faster (at least 2 km/h), starting 5–8 m out |
| An LED never lights but the log shows `pattern …` | A wiring problem: check the LED's direction and the resistor to GND |
| The Pi rebooted | Nothing to do: the service is enabled and restarts at boot. Restart T1, then B2 |

**Say it honestly if it happens:** "That's a loose breadboard jumper, and you can see the
system reported it." It's the same behaviour the graders are testing for.

---

## Part E: defenses and the live modification
**Defense prep (each of us, about our own code):**
- **Gage:** `src/capture/`.
  - What wakes each process (`poll` on the tty and heartbeat fds; `timerfd` + GPIO edge events).
  - Kernel echo timestamps; `O_CLOEXEC` on the UART.
  - Parser resync and the decoder's `EINVAL` path.
  - Why cap-sonar goes quiet; why 5 s; why the sonar path is 58 ms.
- **Jackson:** super, store, fusion, alert, SCHED_FIFO.
- **Across the boundary:** one question each from the other person's half. Gage: backoff, heartbeat hang detection, CRC and torn tail, the fusion states. Jackson: the LD2451 frame, echo-to-distance maths, the divider, the tty raw mode.
- **PROMPTLOG:** one judgment call each. Know the "why" behind your episodes, especially Gage's 3, 4, 6 and 10.

**Live modification**: the loop for any small change, on the Pi:
```sh
cd ~/dlby-src && make && make test 2>&1 | tail -2 && sudo make install && sudo systemctl restart dlby
```
Then show the change in the log, e.g. `journalctl -u dlby -n 30 --no-pager`.

**Practise these without help** (Gage, in `src/capture/`):
- Add `max_silent_ms=` to cap-radar's `exit` line.
- Add `snr=` to the `I target` line.
- Make the sonar's "far" cutoff (25 ms) an environment variable, and update the test that pins it.
- Change the sonar trigger or echo GPIO through an environment variable.

Know which test covers each one, and run `make test` before saying "done".
