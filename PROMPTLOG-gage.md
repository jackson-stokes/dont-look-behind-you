# PROMPTLOG: Gage Boullosa

Annotated episodes from my Claude Code sessions (CS370 term project §10, §12).
Each one names what I asked, what the agent did, what I or the evidence pushed
back on, and what changed. Transcripts: `~/.claude/projects/*dont-look-behind-you*/`,
copied out at each milestone.

| # | Episode | Required type |
|---|---|---|
| 1 | From a bike to a car | revised plan |
| 2 | Two radars vs. two cooperating sensors | revised plan |
| 3 | The 3 s radar limit was too tight | tool-output debugging loop with real hardware evidence; change agreed across the ownership boundary |
| 4 | "RADAR no data" that wasn't true | tool-output debugging loop with real hardware evidence; rejected diff |
| 5 | The radar is slower than the hub expected | evidence across the ownership boundary |
| 6 | fuse-hub ignores sonar flags | review of my partner's work |
| 7 | Restarts that seemed to be missing | tool-output debugging loop with real hardware evidence |
| 8 | config.txt sections on the Pi | tool-output debugging loop |
| 9 | "There are two radars on there" | agent error caught from hardware behaviour; revised plan |
| 10 | LEDs on the side mirrors | rejected diff |

---

## 1. From a bike to a car (revised plan)
**Asked:** plan the hardware and inventory for a bike handlebar device that warns of
cars approaching from behind.
**Agent:** produced a plan; I rejected it twice ("don't write any code yet at all",
"we are still in planning stages"), then asked about running on an ESP32 with an
18650 battery shield for size.
**Pushback:** the agent pointed out that the handout requires a Raspberry Pi as the
product board, so an ESP32 could only be a bench tool. Size and power on a bike
made a Pi impractical.
**Changed:** the product moved to a car (Pi 5 in the cabin, sensor pod on the right
rear quarter) and the problem became the right-hook. The ESP32 stayed for bench tests.
Evidence: docs/HARDWARE.md (175c2b6), PROBLEM.md.
**My take:** Pushing back on the early plans was right: I wasn't ready for code and
the agent would have happily written it. The car move came from the handout's Pi
requirement more than from me, and it made a better problem: the right-hook has a
clear moment (the turn) where a warning matters.

## 2. Two radars vs. two cooperating sensors (revised plan)
**Asked:** sensors for the car version.
**Agent:** warned that two independent radars would not meet §3.1, which requires
the sensors to cooperate, not merely coexist.
**Changed:** an LD2451 radar (rearward, long range) fused with an HC-SR04
(sideways, blind-spot zone), handing off CLEAR -> APPROACHING -> IN_ZONE.
Later I wanted a sensor on each side of the car. What we built is one radar per side
plus the ultrasonic on the right only: the right side keeps radar + ultrasonic
cooperating, and the left radar adds coverage (844fc43).
**My take:** The agent was right that two radars alone don't satisfy §3.1, but I
was right that a car needs both sides covered. Doing both, with cooperation on the
right where the right-hook happens, kept the requirement and the real use case.

## 3. The 3 s radar limit was too tight (hardware evidence; across the boundary)
**Evidence:** the 58 h soak (docs/evidence/soak/) logged 14 `radar_silent` /
`radar_back` pairs that nobody caused, 6 on the right radar and 8 on the left, each
with `silent_ms` between 3032 and 3676 and the radar back in the same second.
**Agent:** first guessed a loose pin-29 jumper. The exit counters ruled that out:
`bad_payload=0 bad_len=0 bad_tail=0` over 297 000 frames on both radars, and the
left radar's wires weren't being touched. So the LD2451 itself sometimes leaves
3.0-3.7 s between empty frames, and the 3 s loss limit (RADAR_LOSS_NS in
src/hub/health.h, Jackson's) was calling a healthy radar lost.
**Changed:** I took the evidence to Jackson and he agreed; the agent then planned
the change and I approved it. RADAR_LOSS_NS went from 3 s to 5 s, a new test
(test_soak_gap_keeps_radar_up) pins the 3676 ms gap, and DESIGN.md and DEMO.md
were updated. make test and make asan passed on the Pi before the commit (90d9f9c).
Cost: a real unplug now takes up to 5 s to show as degraded.
**My take:** 

## 4. "RADAR no data" that wasn't true (hardware evidence; rejected diff)
**Evidence:** bench capture (docs/evidence/sensor-check.txt): `RADAR no data`
warnings appeared right after valid frames, and the target LED (D26) never lit.
**Agent:** traced it to `loop()` taking `millis()` before `radar_poll()`; frames
stamped later make `now - last_*` underflow to a huge number. Earlier it had also
found D26 reading the frame tail on empty frames (fixed in e450720).
**Rejected:** the agent proposed moving `now = millis()` after `radar_poll()`. I
rejected that plan and asked for a full project review first; the fix is still
deferred. The note in docs/evidence/pi-sensor-smoke.txt records that those lines
are a sketch artifact, not a radar fault.
**My take:** The fix looked right, but the bench sketch isn't the product, and I
didn't want to spend time polishing it before knowing where the project stood. The
review first was the better order; the bug is documented so nobody chases it.

## 5. The radar is slower than the hub expected (evidence across the boundary)
**Evidence:** empty LD2451 frames arrive every ~1.39 s with no target (bench), and
every ~1.44 s on the Pi (docs/evidence/m3-capture-pi.txt).
**Problem:** fuse-hub's radar loss timeout was 1 s, so a healthy radar with nothing
in view would have been declared lost.
**Changed:** Jackson raised it to 3 s from the bench evidence (e425b77).
**My take:** This is why we captured real frames before writing cap-radar. A
number picked from a datasheet would have made a healthy radar look broken.

## 6. fuse-hub ignores sonar flags (review of my partner's work)
**Questioned:** while planning cap-sonar, the agent read fuse-hub.c and found the
hub counts any SONAR message as "alive" and never reads `flags`. A dead sensor
reporting `SONAR_NO_ECHO` every ping would never be declared lost.
**Decided:** cap-sonar sends nothing when there is no echo edge or the line is stuck
high, so the hub's 8-ping staleness detects it. An echo wider than 25 ms is still
sent with `SONAR_NO_ECHO` (alive, nothing in range). Alternative for Jackson: have
the hub read the flags.
**Answer from Jackson:** given in his code rather than in words: he kept health
detecting a dead sonar by silence, which
is what cap-sonar relies on, and made fusion read the flags: in his fusion state
machine (e47aeae, src/hub/fuse.c:61) a ping only counts as a zone hit when it has
neither `SONAR_NO_ECHO` nor `SONAR_STUCK_HIGH`.
**Changed:** cap-sonar (0590067); verified on the Pi: open air gave `far=11`,
`missed=0`, no false `sonar_lost`.
**My take:** Going quiet was the smallest change that stayed inside my folder and
worked with the hub as written. Long term the hub should read the flags so a dead
sensor is reported with a reason, not just by silence; that's Jackson's call.

## 7. Restarts that seemed to be missing (hardware evidence)
**Evidence:** first demo dry run: `child_restart name=fuse-hub in_ms=100` with no
`child_start` after it, then `stop signal=TERM`; only ~8 s of records.
**Agent:** did not call it a supervisor bug. Hypothesis: the SEGV, KILL and TERM
were pasted together and landed within milliseconds, so super stopped before the
100 ms restart fired. Asked for a rerun with the kills spaced out and the full log.
**Result:** rerun showed a new fuse-hub pid (2832), cap-sonar restarted
(`child_start`, `first_heartbeat`, `sonar_up`, `healthy`), store exited last,
`bad=0 contiguous=1`. Not a bug.
**My take:** Good that the agent asked for a rerun instead of "fixing" the
supervisor. The problem was how I ran the test, not the code.

## 8. config.txt sections on the Pi (tool-output debugging loop)
**Evidence:** `grep` of /boot/firmware/config.txt showed bracketed sections and
existing overlays.
**Agent:** an appended line lands in whatever section is last and may not apply to
a Pi 5, so it added `[all]` before `dtoverlay=uart2-pi5`.
**Result:** `pinctrl get 4-5` showed `TXD2`/`RXD2`; `/dev/ttyAMA2` present
(docs/evidence/pi-sensor-smoke.txt).
**My take:** I wouldn't have known config.txt sections apply per board. Checking
with `pinctrl` afterwards proved the overlay took effect instead of assuming it.

## 9. "There are two radars on there" (agent error; revised plan)
**Saw:** recording the demo, I pulled a radar TX wire and the hub never reported
`degraded`.
**Agent:** had assumed one radar was wired. The wire I pulled was the left radar's
(pin 33, UART4), which no software read yet, so nothing could notice it.
**Pushback:** I corrected it ("there are two radars on there dude", "i told you way
earlier that the software needed to use both sensors").
**Changed:** cap-radar-left (844fc43): the same binary under a second name reads
/dev/ttyAMA4 and tags messages `side=1`; the hub tracks `radar_left` health;
super runs it as a seventh child. The final video run pulls both TX lines and
shows degraded/recover for each side (docs/evidence/m3-demo-pi.txt, 08bb301).
**My take:** The agent worked from an old picture of the hardware and didn't check
it against what I'd wired. The hardware behaviour exposed it: a pulled wire with
no reaction meant the software wasn't reading it. Since then I state the wiring
up front.

## 10. LEDs on the side mirrors (rejected diff)
**Asked:** a short README for the project.
**Agent:** wrote it as a right-side-only device, a framing it had chosen without
asking me even though both radars were wired and read. I called that out: "why are
you specifying right side when we have two sensors? I am getting real sick of you
making these decisions withoiut my approval." Then I told it to fix the framing
everywhere, and it proposed this diff to PROBLEM.md:
`with an alert LED on the dash or right A-pillar.` -> `with an alert LED on the dash.`
**Rejected:** "the leds will be on the side mirrors like on a regular car." The
diff was never written.
**Changed:** PROBLEM.md, README.md, CLAUDE.md, DESIGN.md and docs/HARDWARE.md now
say both sides are watched, the right side also has the ultrasonic, and the alert
is an LED on each side mirror like a factory blind-spot light (af6127d). The
agent now asks before any framing or design change.
**My take:** 
