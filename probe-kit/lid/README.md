# Lid probe kit: lid angle sensor + clamshell/power notifications

Measured on a MacBook Air Mac17,3 (M5), macOS 27.0.1 (26A434), Command Line Tools only.
Nothing in this kit writes IORegistry properties, changes settings, or puts the Mac to sleep.
Every tool exits on its own.

## Files

| File | What it is |
|---|---|
| `LASCommon.swift` | Shared helpers: finding the las device, GetReport, angle decoding, root-domain reads, PM message constants, monotonic clock |
| `las_probe.swift` | `read`: opens las and tries the GetReport variants. `poll [sec] [hz]`: measures latency and update cadence, and counts input-report callbacks. `match`: compares matching dictionaries |
| `power_probe.swift` | Registers a clamshell-interest notification and IORegisterForSystemPower on one dispatch-queue port, listens N seconds, then deregisters |
| `lid_logger.swift` | **On-site logger.** Records the angle at 100 Hz, clamshell/power/NSWorkspace events, caps and screens to a CSV, and writes a summary at exit. Optional test tone (off by default) |
| `analyze_lid_log.py` | Offline analysis of a logger CSV: cadence, clamshell-edge angles, lead times, event timeline, sleep gaps, tone render stalls |
| `build.sh` | Builds everything with `swiftc -O -swift-version 5 -parse-as-library`. `./build.sh app` also builds the ad-hoc-signed `build/LASProbe.app` |
| `logs/` | Where the tools write their output (created by `build.sh`, not in this repo) |

## Measured (lid open and stationary, around 114°)

- **Reading the angle works without root and without a TCC prompt.** The working path is IOHIDManager or IOHIDDeviceCreate on las, then `IOHIDDeviceOpen(kIOHIDOptionsTypeNone)`, then `IOHIDDeviceGetReport`.
  - Without the open, GetReport returns `0xE00002CD kIOReturnNotOpen`.
  - `IOHIDCheckAccess(ListenEvent)` reads `Unknown(2)` before and after the open, both from the CLI and from an ad-hoc `.app` started with `open`.
  - The tccd log shows only preflight queries and no access request, so no prompt appeared.
- **Report 1** (Feature or Input, ID 1) returns `len=3` and `01 72 00`, which is 114° in whole degrees.
- **Report 7** returns `len=5` and `07 ac 2c 00 00`, which is 0x2CAC = 11436, or **114.36° in 0.01° units**. The payload is 32-bit little-endian even though the descriptor declares 50 bits.
  - Report 1 equals floor(report 7) on all 801 samples at rest. Whether it is floor or round can only be decided while the lid moves.
- Any buffer of 3 bytes or more works. A 1–2 byte buffer returns `0xE00002DB` (kIOReturnNoSpace); `MaxFeatureReportSize=1` is irrelevant.
- **GetReport latency** is about 1.0–1.1 ms mean, 1.2–1.8 ms p99 and 4.5 ms max (two 10 s runs). Polling both reports at 100 Hz (200 calls/s) costs 2.4–4.4% of one core.
- **At rest, report 7 changes every 100 ms (10 Hz)**, with ±0.05° noise. Polling faster than 10 Hz gives no new data while still; the rate while moving must be measured on site.
- **Unsolicited input reports arrive at exactly 1 Hz** (ID 1, 3 bytes), with no driver activation. The las AppleSPUHIDDriver keeps `ReportInterval=0`, `_num_events=0`.
- **Matching:**
  - `PrimaryUsagePage/PrimaryUsage` or `DeviceUsagePage/DeviceUsage` with VID/PID matches 1 device (las).
  - LidAngleSensor's literal `UsagePage/Usage` with VID/PID matches 4 (accel, als-temp, gyro, las), the same as VID/PID alone.
  - The literal keys alone match 17 devices.
- **Power plumbing:**
  - `IORegisterForSystemPower` returns a non-zero port, and `IOServiceAddInterestNotification(IOPMrootDomain, kIOGeneralInterest)` returns `0x0`.
  - Constants were checked against the SDK with clang: 0xE0000270/280/290/300/320/340 and 0xE0034100; the clamshell bits are 0x1 = closed and 0x2 = causes sleep.
  - "System Capabilities" = 15 (CPU|Graphics|Audio|Network).
  - `AppleClamshellCausesSleep = No` while an external or virtual display (e.g. BetterDisplay) is present.
- **AVAudioEngine:** a cold engine start takes about 120 ms (`engine_start` row). The macOS 27 SDK deprecates `connect(_:to:format:)` and `play()`; use `connectNode(_:to:format:)` and `playAudio()` instead, which throw.

## Build

```sh
cd <this folder>
./build.sh            # needs only the Command Line Tools
./las_probe read      # quick check: prints "angle1=NNN deg" lines
```

## On-site protocol (you at the Mac)

The logger prints a live status line: `angle1`, `angle7`, `clamshell=open|CLOSED`, `caps`.
**Type a short note and press Enter before each trial** (for example `slow close 3`). It becomes a `mark` row in the CSV.
Stop it with Ctrl-C, or let `--duration` run out. The summary is printed and saved next to the CSV as `*.summary.txt`.

### Session 1: calibration without sleep (external or virtual display connected)

Check that closing the lid will not sleep the Mac:
`ioreg -r -k AppleClamshellState -d1 | grep -E 'ClamshellState|CausesSleep'` should show `AppleClamshellCausesSleep = No`.

```sh
./lid_logger --duration 900
```

1. `range`: open the lid to its maximum, then bring it back to about 90°.
2. `slow close 1..5`: close smoothly over about 3–4 s from about 110° to fully shut. Hold 3 s, then open slowly to about 110°. Wait 3 s.
3. `fast close 1..5`: close in about 0.3–0.5 s (a normal brisk close, not a slam). Hold 3 s, then reopen.
4. `creep 1..3`: close slowly to about 15°, then step down about 1° at a time and hold 2 s at each step until the status shows `CLOSED`. Then open about 1° at a time until it shows `open` again. This measures the switch angle and its hysteresis.
5. `still`: leave the lid untouched for 30 s (noise and cadence at rest).
6. `wobble`: open and close in small, fast movements around 90° for 10 s (update rate while moving).

### Session 2: real clamshell sleep (no external or virtual display)

1. Disconnect external displays and turn off any virtual display yourself; the probe never changes them.
2. Confirm that `ioreg -r -k AppleClamshellState -d1 | grep CausesSleep` now shows `Yes`.
3. Run `./lid_logger --duration 900`, then do the trials:
   - `sleep slow 1..3`: slow close, keep it closed for **30 s**, then open.
   - `sleep fast 1..3`: fast close, keep it closed 30 s, then open.
   - `linger abort 1..2`: close, then reopen within about 2 s. The sleep is aborted during the about 5 s dark-wake linger.
4. After the session, run:
   ```sh
   pmset -g log | grep -E 'Sleep|Wake|DarkWake|Clamshell|Display is turned' | tail -80 > logs/pmset_after_session2.txt
   ```
5. Reconnect your displays.

What to look for:
- the order and latency of `clamshell_msg` EDGE, `caps` (15 to 9?), `ws_screensDidSleep`, `power SystemWillSleep` (about +5 s?), and on wake `power SystemWillPowerOn`, `SystemHasPoweredOn`, `ws_didWake`, `las_recovered`;
- the `SLEEP GAP` lines in the analyzer.

### Session 3 (optional): close-sound audibility with `--tone` (OFF unless you pass it)

- Set the system volume to a comfortable level first. `--tone-volume` (default 0.5) only scales the logger's own mixer.
- The internal mic is cut in hardware when the lid closes, so record with your phone held near the hinge.
- Run each without an external or virtual display (real sleep), then with one (no sleep):

```sh
./lid_logger --duration 600 --tone --tone-at angle --tone-angle 30     # tone starts at 30 deg while closing
./lid_logger --duration 600 --tone --tone-at angle --tone-angle 20
./lid_logger --duration 600 --tone --tone-at angle --tone-angle 10
./lid_logger --duration 600 --tone --tone-at clamshell                 # tone starts at the clamshell message
./lid_logger --duration 600 --tone --tone-at willsleep                 # tone at WillSleep, ack held <= 2 s
./lid_logger --duration 600 --tone --tone-open-angle 15                # also an "open" tone when reopening
```

- Use slow and fast closes, and write down for each whether the tone was **full, cut, or silent**.
- The CSV rows `tone_start`, `tone_end` and `tone_render` (every 20 ms) show when audio render time stopped advancing; the analyzer lists the stalls.
- By default the audio engine starts only when the lid is closing (`engine_start` row, about 120 ms cold) and stops after 3 s idle. Add `--tone-engine-always` to keep it running.

Other options: `--hz N`, `--no-hires`, `--changes-only`, `--quiet`, `--hold-sleep-ms MS` (≤2000; tests a delayed WillSleep ack, which then shows as "slow" in `pmset -g log`), `--out PATH`. Run `./lid_logger --help` for the full list.

### Analyse

```sh
python3 analyze_lid_log.py logs/lid_YYYYMMDD_HHMMSS.csv --timeline
```

If you measure another Mac model, an issue with the model and the `*.summary.txt` is welcome.

## Safety notes

- The tools are read-only towards the system. They open las without seizing it (shared with cameracaptured and audioanalyticsd).
- The logger acks `CanSystemSleep` and `WillSleep` immediately. The only exceptions are `--hold-sleep-ms` and `--tone-at willsleep`, both capped at 2 s; the kernel limit is 30 s.
- `lid_logger` stops after `--duration` (default 300 s, max 7200), with a hard watchdog 15 s later. `las_probe` and `power_probe` stop within 60 s.
