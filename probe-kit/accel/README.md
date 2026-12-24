# Accelerometer probe kit (SPU IMU, no root)

These tools were tested on a MacBook Air Mac17,3 (M5) running macOS 27.0.1 (26A434), built with the
Command Line Tools only. Everything runs as the logged-in user: no sudo, no entitlements, no TCC prompt.

## What was established on that Mac

| Question | Answer (log names refer to the original run; the logs are not in this repo) |
|---|---|
| Can a non-root process wake the accelerometer? | **Yes.** `IORegistryEntrySetCFProperty` on the accel `AppleSPUHIDDriver` returns `0x00000000` for all three keys (`step2_wake.log`). |
| Can it read the reports? | **Yes.** `IOHIDDeviceOpen(kIOHIDOptionsTypeNone)` returns `0x00000000`, giving about 803 reports/s of 22 bytes each (`step2_stream.log`). |
| Is the wake needed? | **Yes.** With the driver asleep, IOKit and CoreHID both get 0 reports (`step1_corehid_accel.log`, `step4_stream_no_wake.log`). |
| Which key does the work? | **`ReportInterval` alone.** `SensorPropertyReportingState` and `SensorPropertyPowerState` have no visible effect (`step5_restore_matrix.log`). |
| Does ioreg show the wake? | **No.** `ReportInterval` in ioreg stays 0, and the `SensorProperty*` keys never appear. Use `DebugState._num_events` (it rises about 800/s, and resets to 0 at each start). |
| Rates | 20000/10000/5000/2500/1250/1000 µs give 50.3/100.6/201/401.5/804/804 Hz. 1000 µs is clamped to 800 Hz (`step3_sweep.log`). |
| Restore | Writing 0/0/0 (or just `ReportInterval=0`) is accepted and stops the sensor. After that the visible registry matches baseline. |
| Crash or `kill -9` | **The sensor keeps streaming** at about 812/s until someone writes `ReportInterval=0` (`step5_kill9.log`). |
| Several clients | The setting is global and the last writer wins. A second process can change the rate or stop the sensor under the first one (`step5_twoclients_*.log`). |
| TCC | No Input Monitoring request. `IOHIDCheckAccess(ListenEvent)` reads `Unknown(2)` before and after open. With `--no-access-check`, our process makes **zero** TCC requests, both as a CLI and as an ad-hoc `.app` started with `open` (`tcc_step6b_app_nocheck.log`). |
| Cost | Our process uses 0.4–0.6 % of one core. **WindowServer goes from about 5.3 % to 7.7 % at 800 Hz and to about 6.3 % at 100 Hz**, because the driver sends every sample into the HID event system (`step7_cpu_summary_run2.log`). |

### Report layout (22 bytes, no report ID)

```
off 0-1   uint16 LE  sequence counter (+1 per sample, wraps at 65536; gaps = dropped samples)
off 2-5   0
off 6     int32 LE   x  /65536 -> g (accel) | deg/s (gyro)
off 10    int32 LE   y
off 14    int32 LE   z     (at rest, lying flat: z = -1.006 g, x = +0.075, y = +0.004; |a| = 1.008 g)
off 18    int32 LE   IMU die temperature /65536 -> deg C (matches AppleVoltageDictionary ACCEL_TEMP/GYRO_TEMP)
```

The gyro uses the same layout. At rest |ω| is about 0.2 deg/s, in steps of 0.061 deg/s (±2000 dps scale).

### Delivery mode: per-sample or batched

The **first** session after boot delivered one report per callback. Timestamps were spaced 1244 µs apart
(true sample times) and callbacks arrived about 0.4 ms after the timestamp.

After the sensor had been stopped once (ReportInterval=0) and restarted, delivery switched to **batches of 8
every 10 ms**, for the accel and the gyro alike. In that mode:
- timestamps are regularised to 1250 µs, with small corrections at batch boundaries;
- callback latency is about 5 ms on average and at most 10 ms;
- no samples are lost (the sequence counter is continuous).

This is an observed correlation (n = 2 sensors), not a proven cause. Use the `seq` and kernel timestamps,
never the callback arrival time.

## Build

```sh
./build.sh          # spuprobe, slap-recorder, corehid_probe, build/SlapProbe.app (ad-hoc signed)
```

## Tools

| Tool | Purpose |
|---|---|
| `spuprobe/spuprobe` | Probe CLI: `state`, `wake`, `set`, `setkey`, `sleep`, `stream` (with analysis, `--csv`, `--log`), `sweep`. Usage is in the header of `spuprobe/main.swift`. Only usages 3 (accel) and 9 (gyro) can be written. |
| `corehid_probe` | Public CoreHID path (`HIDDeviceManager` + `HIDDeviceClient.monitorNotifications`). Read-only. |
| `build/SlapProbe.app` | `spuprobe` as an `LSUIElement` app (`com.biomotion.slapprobe`). Run it with `open -W -n build/SlapProbe.app --args stream 3 3 --wake 1250 --restore --log /abs/path.log`. |
| `slap-recorder/slap-recorder` | **On-site recorder** (see below). |
| `slap-recorder/summarize.py` | Per-file and per-label statistics for the recordings. |
| `restore_matrix.sh`, `kill9_test.sh`, `cpu_test.sh`, `batch_trigger_gyro.sh` | The experiments behind the table above. |

**If anything is killed with `kill -9`**, or crashes, the accelerometer keeps running at 800 Hz. Fix it with:

```sh
./slap-recorder/slap-recorder --sleep-now      # or: ./spuprobe/spuprobe sleep 3
./slap-recorder/slap-recorder --status         # "accel streaming: 0 events/s"
```

---

## slap-recorder: on-site recording protocol

```sh
cd <this folder>
./slap-recorder/slap-recorder <label> <seconds> [--out recordings] [--interval 1250] [--show 0.03] [--quiet]
```

- It wakes the accel at 800 Hz and writes `recordings/<label>_<timestamp>.csv`. The columns are `t_s, seq, x_g, y_g, z_g, temp_c, lin_g, jerk_gps, hid_idle_ms, lag_ms`.
- Every 100 ms with motion at or above `--show` g, it prints a live line: peak `lin` (gravity removed), peak jerk, a bar and the running maximum. It also prints a heartbeat once a second.
- It restores the driver on normal end, Ctrl-C, SIGTERM, SIGHUP and its own hard timeout. If another client had the sensor awake, it puts that client's rate back; otherwise it writes 0/0/0. It then prints the rate measured after the restore, which should be 0 events/s.
- The maximum run length is 600 s.

### Before you start
1. Put the Mac on a hard table, lid open at a normal angle, on battery or AC (write down which).
2. Close noisy apps and turn the speaker volume down. The app's own sounds are not part of this test.
3. Run `./slap-recorder/slap-recorder --status`. It should report `accel streaming: 0 events/s`.
4. Wait 1–2 s after each command starts before you act, and keep each repetition about 2 s apart.

### Recordings (one command per class; repeat any class you are unsure about)

| # | Label | Seconds | What to do |
|---|---|---|---|
| 1 | `rest` | 20 | Don't touch the Mac or the table. Breathe normally. |
| 2 | `typing_normal` | 30 | Type normally (a paragraph of text) in any editor. |
| 3 | `typing_hard` | 20 | Type hard and fast, including hammering the space bar and Return. |
| 4 | `trackpad_click` | 20 | 10 normal clicks, then 10 Force Touch (deep) clicks, about 1 s apart. |
| 5 | `palm_tap` | 30 | 10 light taps with the palm on the palm rest, about 2 s apart. |
| 6 | `lid_slap_light` | 30 | 10 light slaps on the back of the lid (open-hand pat), about 2 s apart. |
| 7 | `lid_slap_hard` | 30 | 10 firm slaps on the back of the lid, about 2 s apart. **Don't hit hard enough to risk the screen.** |
| 8 | `side_slap` | 30 | 10 slaps on the left or right edge of the base, about 2 s apart. |
| 9 | `table_knock` | 30 | 10 knocks on the table about 10 cm from the Mac, then 10 at about 40 cm. |
| 10 | `lid_open_close` | 40 | 5 cycles: close the lid slowly to about 20° (don't latch it), open it again; then 3 quicker partial closes. *Fully closing the lid may sleep the Mac. How the sensor and the recorder behave across system sleep is untested, so afterwards run `--status` and, if needed, `--sleep-now`.* |
| 11 | `carry` | 30 | Pick the Mac up, walk a few steps, put it down, and repeat once. |
| 12 | `mixed` | 60 | Type for a while and drop in 5 slaps at random moments. Write down roughly when you slapped. This is the false-positive and false-negative check. |

Example:

```sh
./slap-recorder/slap-recorder lid_slap_hard 30
```

### After recording

```sh
python3 slap-recorder/summarize.py recordings/*.csv              # events >= 0.05 g, merged within 140 ms
python3 slap-recorder/summarize.py recordings/typing_*.csv --thr 0.02
./slap-recorder/slap-recorder --status                            # must say 0 events/s
```

Look for:
- **Separation:** compare the peak g and jerk of typing, trackpad and table knocks with palm tap, lid slap and side slap. Set the detector thresholds from the gap between them.
- **`hid_idle_ms` at each event:** typing and clicking events should show a small value (under about 100 ms), slaps a large one.
- **Clipping:** if `max single axis` sits at a round value (for example 8.000 or 16.000 g) across several hard hits, the sensor saturates. Use jerk and duration rather than peak g for the top tier.
- **`seq gaps`:** should be 0. **`lag_ms`:** about 0.4 ms in per-sample mode, 0–10 ms in batched mode.

### Optional extra checks (each takes about a minute)
- **Delivery mode after a reboot:** right after a fresh boot, run `./spuprobe/spuprobe stream 3 3 --wake 1250 --restore --dump 0` twice, and compare the `delivery:` line between the first and second run. This tests the "first session per-sample, later sessions batched" observation.
- **Axis map:** run `slap-recorder axis 40`. Hold the Mac flat, then tilted about 45° toward you, then about 45° to the right, roughly 5 s each. Check which of x, y and z changes.
- **Restricted states (`motionRestrictedService=Yes`):** start `slap-recorder locked 90 --quiet`, lock the screen with Ctrl-Cmd-Q, wait 30 s, then unlock. Check the CSV for a gap in `t_s` or `seq`.
