# REFLECTION

### Gage Boullosa

Claude was most reliable when I gave it real output to read. When I pasted the `od`
dumps of the LD2451 frames from a walk and a jog, it worked out the target layout
(angle, distance, direction, speed, SNR) from the bytes, and the decoder it wrote from
that worked on the Pi the first time, with both radars. It was the same with logs. After
the 58 h soak, the radars had dropped out 14 times that nobody caused. Claude's first
guess was a loose jumper. But once it had the exit counters (`bad_len=0 bad_tail=0` over
almost 300,000 frames, on a radar I wasn't even touching), it changed its mind: the radar
sometimes goes 3–3.7 s between frames, and our 3 s timeout was too tight. It also didn't
"fix" things it couldn't prove were broken. When restarts seemed to be missing in the
demo dry run, it asked me to rerun with the kills spaced out, and it turned out to be
how I ran the test, not the supervisor.

It was least reliable about anything it couldn't see: my breadboard, my car, and what I
had already told it. It kept working from an old picture of the hardware. It assumed only
one radar was wired. Later it wrote the README as a right-side-only device without
asking, and it proposed putting the alert LED on the dash when it goes on the side
mirrors. Each time I had to correct it. Small numbers slipped too: it told me 13 false
losses and a 3344 ms worst gap before it checked the full log and found 14 and 3676 ms.
And it can't feel when a wire is half in. Two of my "unplugs" in the soak never broke the
connection, and only the logs showed that.

The bug it introduced that I caught: the capture software only ever read the right
radar, even though I had both radars wired and had said the software needed to use both
sensors. Nothing failed and no test caught it, because the left radar simply wasn't part
of the system. I found it while recording the M3 demo video. I pulled a radar's TX wire
to show the degraded warning, and nothing happened. The wire was the left radar's (pin
33, UART4), which no process was reading. A pulled wire with no reaction in the log told
me the software was blind to it. The fix was cap-radar-left (844fc43): the same binary
under a second name reads `/dev/ttyAMA4`, and the hub tracks the left radar's health
separately. The final video pulls both TX wires and shows each side degrade and recover.

What I'd do differently: say exactly what's wired, and where it's going to be mounted, at
the start of every session, and get real captures into the repo before any code that
depends on them. Claude reasons well from evidence, but it fills a gap with a guess that
sounds just as confident.
