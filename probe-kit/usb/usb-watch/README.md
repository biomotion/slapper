# usb-watch: USB / port / power probe kit

The kit has three parts:

- A logger for plug/unplug events.
- A pure-Swift `RuleEngine` prototype that picks the per-device sound.
- The small one-shot probes (`../step*.swift`) that verified the plumbing (MacBook Air M5, macOS 27.0.1).

**Safety.** Everything here is read-only:

- No IORegistry writes.
- No device is opened, so no user clients are created.
- No `sudo`, no settings changes, and no audio. Decisions are printed as `WOULD PLAY …`.
- `usb-watch` stops by itself after `--duration` (default 900 s, max 7200 s) or on Ctrl-C.

## Build / test (Command Line Tools only)

```sh
cd usb-watch
swift build -c release          # -> .build/release/usb-watch
swift test                      # Swift Testing: 17 tests / 4 suites (RuleEngine)
```

If `swift test` ever fails with `plugin for module 'TestingMacros' not found`, run it again. This happened once in four runs with the CLT `swiftbuild` backend, and the same code passed on the next run.

## Run

```sh
.build/release/usb-watch --duration 1200                 # default demo rules
.build/release/usb-watch --rules rules.example.json      # your rules
```

Output goes to two places:

- **Terminal:** one line per event.
- **JSONL file:** the full detail, written to `./usb-watch-logs/usb-watch-<date>.jsonl`. Each attach also includes the complete IORegistry property table of the device, **including its serial number**, so do not share this file.

You can drop timestamped markers while it runs. Type a note in the same terminal and press Enter, for example `clicked Allow` or `screen locked now`. The note becomes a `mark` event.

Event types:

| type | meaning |
|---|---|
| `map.controller` / `map.port` | xHCI bus to physical port map, read from the device tree (`bus 0 = Port-USB-C@1 "left-front"`, `bus 1 = Port-USB-C@2 "left-rear"` on the MacBook Air M5) |
| `port.delta` | change in AppleHPMInterface `ConnectionActive`, `Plug Event Count`, `TransportsActive`, `PowerIn.Active`, or authorization keys (`UserAuthorizationStatus`, `TransportsUnauthorized` ...). Polled at 20 Hz (`--poll-hz`) |
| `port.interest` | IOKit interest message sent by a port service. Whether these fire at all is one of the open questions |
| `port.nub.new` / `port.nub.gone` | IOPortTransportState* (USB2/USB3/DisplayPort/CIO) and IOPortFeature* objects published or terminated on a port |
| `usb.publish` | kIOFirstPublishNotification (earliest moment, before drivers are matched) |
| `usb.attach` | kIOFirstMatchNotification. Includes identity, port, `publish->match` ms and `plug->match` ms (time since the port's ConnectionActive went true) |
| `usb.enrich` | interface triples, HID usages and BSD disk names sampled at +150/500/1500/4000 ms |
| `usb.detach` | kIOTerminatedNotification. Identity comes from the cache taken at attach |
| `rule.decision` | coalesced burst (quiet window 450 ms, cap 2.5 s) and the rule that would play |
| `rule.suppressed` / `rule.cancelled` | replug or re-enumeration suppression (1.5 s) |
| `learn` | suggested rule line `{vid,pid,serial,name,category}`. All of them are reprinted at exit, ready to paste |
| `power.change` / `power.port` | `com.apple.system.powersources.source` notification, AC/battery edge, adapter details, and which port has `Power In` active |
| `volume` / `disk.appeared` / `disk.disappeared` | NSWorkspace mount/unmount, and DiskArbitration with the owning USB device when the DA device path is under it |
| `tb.attach` / `tb.detach` | IOThunderboltSwitch (docks and USB4 devices show depth ≥ 1; the Mac's own switches are depth 0) |
| `session` | sleep/wake, display sleep, screen locked/unlocked |

## On-site protocol (about 20 min)

**Before you start:**

1. Unlock the Mac and close other USB tools.
2. Note the setting *System Settings > Privacy & Security > Allow accessories to connect*. Only read it; do not change it.
3. Unplug the charger.
4. Start `usb-watch --duration 1800` in Terminal and leave that window visible.

Wait at least **5 s** between actions. Do each row on **Port-USB-C@1** and then on **Port-USB-C@2**. Type a `mark` before each row, for example `stick port1`.

| # | action | what to note / what it answers |
|---|---|---|
| 0 | Plug a USB stick into the port you *think* is closest to the front. Check that `map.port` and `usb.attach port=` agree on which port it is. | Confirms the device-tree labels `left-front` and `left-rear` |
| 1 | USB stick: plug, wait 10 s, eject in Finder, unplug. Repeat 3 times. | publish→match latency; plug→match latency; `disk.appeared` linked to `usb=`; volume mount delay; detach burst |
| 2 | USB keyboard (and a mouse if you have one): plug and unplug 3 times. | HID 1/6 and 1/2 appear in `usb.enrich`, and when; category correct |
| 3 | Phone. iPhone: plug, wait for the "Trust" prompt, answer it, unplug. Android: plug, then switch the USB mode (charging → file transfer). | re-enumeration bursts; `rule.suppressed` / `rule.cancelled`; iPhone usbmux interface FF/FE/02 |
| 4 | USB-C hub or dock (with things attached to it): plug and unplug 3 times. | burst span and member count: is one decision per plug enough with 450 ms quiet / 2.5 s cap? Hub shown twice (USB2 + USB3)? billboard? `tb.attach`? |
| 5 | Charge-only cable to a phone or power bank, and a cable with nothing on the far end. | `port.delta` with no `usb.attach`. Can the app detect "something plugged" without USB data? |
| 6 | USB-C charger into each port, then MagSafe: plug, wait 5 s, unplug, 3 times each. | `power.change` timing against `port.delta`; adapter Watts/ID; which port reports `PowerIn.Active` |
| 7 | **A device this Mac has never seen** (borrow one if needed): plug it in. If macOS asks *"Allow accessory to connect?"*, wait 3 s, type `prompt shown` + Enter, then click Allow and type `clicked Allow` + Enter. | Does the prompt appear? `usb.attach` arrives only after Allow? Prompt-to-attach latency; how `UserAuthorizationStatus` / `TransportsUnauthorized` change in `port.delta` |
| 8 | **Screen locked:** press Ctrl-Cmd-Q, plug the USB stick, wait 15 s, unlock, wait 10 s, unplug. Repeat with the never-seen device from row 7 (unplug it first). | Is attach delayed until unlock? (`consoleLocked` is logged on every event) |
| 9 | Optional: with the stick and hub attached, close the lid for 2 min, then reopen. | detach/attach pairs around `session` sleep/wake (re-enumeration after wake) |
| 10 | Press Ctrl-C and read the summary. | |

## Rules file

A rules file is a JSON array. `vid` and `pid` can be written as a number or as a `"0x…"` string. Every field a rule sets must match the device. The most specific matching rule wins, scored as serial 8 + pid 4 + vid 2 + category 1. A rule with no match fields is the default and scores 0. `"on"` restricts a rule to `attach` or `detach`.

When a burst contains a hub (or more than 2 devices) and nothing scores above 1, the `{"category":"dock"}` rule is used. Billboard devices (class 0x11) are never chosen.

Serials that look like junk do not count as an identity, for example `0`, `0123456789ABCDEF`, or a single repeated character. A device without a usable serial falls back to the identity `VID:PID@locationID`. See `rules.example.json`.

Categories produced by the categorizer: `hub`, `billboard`, `iPhone`, `android`, `storage`, `keyboard`, `mouse`, `gamepad`, `audio`, `camera`, `printer`, `network`, `hid`, `other`. Use `dock` for the burst-level fallback.

## Developer self-test without USB hardware

`--test-class IOMedia` points the same publish/match/terminate pipeline at IOMedia objects, so attaching a small disk image drives every code path. `../run_pipeline_selftest.sh` does this: attach, then detach with an immediate re-attach (the replug path), then detach.

## Files

- `Sources/RuleEngine/RuleEngine.swift`: model, categorizer, rules (JSON), coalescer, decision. Pure Swift.
- `Sources/usb-watch/`:
  - `USBWatcher.swift`: IOKit USB.
  - `PortWatcher.swift`: HPM ports and port map.
  - `SystemWatchers.swift`: power, volumes, session.
  - `Support.swift`: clock, logger, registry helpers.
  - `main.swift`
- `Tests/RuleEngineTests/RuleEngineTests.swift`: Swift Testing.
