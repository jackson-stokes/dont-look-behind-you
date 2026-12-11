<img width="3024" height="4032" alt="IMG_1378" src="https://github.com/user-attachments/assets/25577a50-0d97-4ea7-9f39-721c9dab4f82" />

# Don't Look Behind You

A car-mounted blind-spot warning for cyclists. A Raspberry Pi 5 watches both
sides of the car with a 24 GHz radar looking back along each side, plus an
ultrasonic sensor that confirms a cyclist is right beside the car. It warns the
driver before they turn or change lanes across a cyclist they can't see, with
LEDs on the side mirrors like a factory blind-spot light.

CS370 term project, Colorado State University: Gage Boullosa and Jackson Stokes.

## Hardware
| Part | Interface | Pi 5 pins |
|---|---|---|
| HLK-LD2451 radar, right side | UART2 `/dev/ttyAMA2`, 115200 | TX→29 (GPIO5), RX→7 (GPIO4) |
| HLK-LD2451 radar, left side | UART4 `/dev/ttyAMA4`, 115200 | TX→33 (GPIO13), RX→32 (GPIO12) |
| HC-SR04 ultrasonic, beside the right radar | GPIO | TRIG→16 (GPIO23), ECHO→10k/20k divider→18 (GPIO24) |
| Right mirror LED | GPIO, through 220–330 Ω | 11 (GPIO17) |
| Left mirror LED | GPIO, through 220–330 Ω | 13 (GPIO27) |
| Buzzer | GPIO → 1 kΩ → 2N2222 base | 15 (GPIO22) |

Sensors and buzzer run on 5 V (pins 2/4), with a common ground.

`/boot/firmware/config.txt`, under `[all]`: `dtoverlay=uart2-pi5` and
`dtoverlay=uart4-pi5`. Full wiring: `docs/HARDWARE.md`.

## Architecture
Separate processes, supervised, talking over Unix sockets:

- `dlby-super`: starts every child, restarts crashes and hangs (heartbeats)
- `cap-radar` / `cap-radar-left`: read and decode each side's LD2451 frames
- `cap-sonar`: drives the HC-SR04 with kernel-timestamped GPIO edges
- `fuse-hub`: per-sensor health (OK / DEGRADED / BLIND) and fusion
- `store`: crash-consistent append-only log (CRC records, fsync policy)
- `alert`: drives the mirror LEDs and the buzzer, one pattern per fusion state

Both sides get the radar's early APPROACHING warning; the side with the
ultrasonic also gets the confirmed IN_ZONE warning. The product makes no
network calls, and all detection logic is our own code. Design and failure
modes: `DESIGN.md`. Problem statement: `PROBLEM.md`.

## Build and test
```sh
make            # build
make test       # unit + end-to-end tests
make asan       # same tests under AddressSanitizer/UBSan
```
Needs gcc, make and Linux (GPIO and UART APIs), so build on the Pi, or in a
Linux container on a Mac.

## From a clean Pi to the running system
On a Raspberry Pi 5 with Raspberry Pi OS (64-bit), wired as in the table above:

1. **Packages:**
   ```sh
   sudo apt update && sudo apt install -y git build-essential
   ```
2. **UARTs:** add these two lines at the end of `/boot/firmware/config.txt`, under an
   `[all]` line, then reboot:
   ```
   [all]
   dtoverlay=uart2-pi5
   dtoverlay=uart4-pi5
   ```
   Check that both radars' devices exist: `ls /dev/ttyAMA2 /dev/ttyAMA4`.
3. **Build and test:**
   ```sh
   git clone https://github.com/jackson-stokes/dont-look-behind-you.git
   cd dont-look-behind-you
   make && make test
   ```
   Or, from the submitted tar: `tar xf <file>.tar && cd dont-look-behind-you`.
   Wait for `all tests passed (build)`.
4. **Install and start the service:** it starts at every boot from then on, and
   the journal is kept on disk so logs survive a reboot.
   ```sh
   sudo make install
   sudo mkdir -p /var/log/journal
   sudo systemctl daemon-reload && sudo systemctl daemon-reexec
   sudo systemctl restart systemd-journald
   sudo systemctl enable --now dlby
   ```
5. **Check it:**
   ```sh
   journalctl -u dlby -f
   ```
   Within about 2 s you should see a `first_heartbeat` line for each of the six
   children, then `fuse-hub … I healthy` and `state side=right/left … to=CLEAR`.
   Walk toward a radar and its side goes to `APPROACHING`, and its mirror LED lights.
   Unplug a sensor's data wire and, within 5 s, the log shows `W degraded lost=…`.
6. **Read the stored log:**
   ```sh
   sudo build/tools/dlby-logcat /var/lib/dlby/log
   ```
   The last line should end in `bad=0 … contiguous=1`.

To stop it: `sudo systemctl stop dlby`. The LEDs and buzzer are driven low on every stop.

## Run without installing
```sh
export DLBY_RUN_DIR=$HOME/dlby-demo/run DLBY_LOG_DIR=$HOME/dlby-demo/log DLBY_BIN_DIR=$HOME/dlby-demo/bin
build/dlby-super                         # starts all children
build/tools/dlby-logcat ~/dlby-demo/log  # summarise the stored log
```
Step-by-step demo, including fake sensors with no hardware: `docs/DEMO.md`.

## Status
- Done:
  - capture for both radars and the ultrasonic, with radar target decoding;
  - supervisor with SCHED_FIFO;
  - crash-consistent store;
  - per-side fusion and mirror LED / buzzer alert;
  - a 58 h soak on the Pi.
- Evidence from the real hardware: `docs/evidence/`. The soak is in `docs/evidence/soak/`.
- Measurements and limitations: `EVALUATION.md`.
