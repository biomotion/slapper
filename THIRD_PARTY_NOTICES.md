# Third-party notices

Slapper's source code is under the [MIT License](LICENSE). Parts of it are derived from, or modelled on, the
projects below. The sounds in `Resources/Packs` are **not** covered by the MIT License; see the last section.

## taigrr/spank, taigrr/apple-silicon-accelerometer, olvvier/apple-silicon-accelerometer (MIT)

- <https://github.com/taigrr/spank>
- <https://github.com/taigrr/apple-silicon-accelerometer>
- <https://github.com/olvvier/apple-silicon-accelerometer>

Used for:

- the voting impact detector (`Sources/SlapCore/Detection/VotingImpactDetector.swift`, `Sources/SlapCore/Detection/Voting/`):
  a Swift port of `detector.go`, with its windows re-timed in seconds and extra gating;
- the escalation formula (`Sources/SlapCore/Play/Escalation.swift`) and the loudness curve (`Sources/SlapCore/Loudness.swift`);
- how the accelerometer is woken and how its reports are laid out (`Sources/SlapHardware/AccelDriver.swift`, `probe-kit/accel/`).

```
MIT License

Copyright (c) 2026 Tai Groot
Copyright (c) 2026 olvvier (original Python implementation)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## samhenrigold/LidAngleSensor (Apache License 2.0)

<https://github.com/samhenrigold/LidAngleSensor> — licence text: [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt)

Used for the mapping from lid speed to creak volume and pitch (`CreakModel` in `Sources/SlapCore/Lid/LidModels.swift`),
after its `CreakAudioEngine`, and for how the lid angle sensor is read. Changes: rewritten as a pure value type with a
different velocity estimate, the output gain clamped to 1 and scaled by a user volume, and different audio recordings.

## AbdullahFID/MacSlapApp (MIT, as stated in its README)

<https://github.com/AbdullahFID/MacSlapApp> — the README says "MIT", but the repository had no licence file or
copyright line when this was written, so there is none to reproduce here.

Used for the design of the default detector (amplitude plus jerk over an adaptive noise floor), its starting threshold
values (`Sources/SlapCore/ImpactDetector.swift`, `DetectorConfig.preset` in `Sources/SlapCore/Contracts.swift`) and the
logarithmic loudness curve (`Sources/SlapCore/Loudness.swift`, shared with spank).

## SlapMac

Slapper imitates the features of [SlapMac](https://slapmac.com), a commercial app. It is not affiliated with or endorsed
by its developer, and contains no audio, logos or artwork from it, nor any code copied from the app or its website.

The Lid Effects (fold curve, follower, feather, perspective, blur layers, shading and the values of the three styles),
parts of Motion Cues (band geometry, follower time constant, sensitivity multipliers, dots per side) and a few timing
defaults (slap cooldown, combo announcer delay) are Swift reimplementations that follow the behaviour and parameters of
the public demos on slapmac.com.

## Sounds (`Resources/Packs`)

Every clip is a processed version of a freely licensed recording: CC0 1.0, CC BY 3.0, CC BY 4.0 or CC BY-SA 4.0.
The `CREDITS.md` in each pack lists, per file, the original title, author, source page, licence and what was changed.

- Keep the `CREDITS.md` files when you redistribute the packs or an app bundle that contains them.
- The clips marked CC BY-SA 4.0 (in `combo` and `man`) are adaptations and stay under CC BY-SA 4.0.
