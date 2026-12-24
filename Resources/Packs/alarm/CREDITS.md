# 防盜警報（alarm）— CREDITS

防盜警報。`alarm.siren1`（警笛）、`alarm.siren2`（警鈴）、`alarm.siren3`（汽車防盜器）都是**無縫循環**，請以循環方式播放；`alarm.armed`／`alarm.disarmed` 是設防／解除的短提示音。

所有素材都是作者以自由授權釋出的錄音或音效（CC0、CC BY、CC BY-SA）。沒有使用 SlapMac 或任何遊戲、動畫、電影、商業產品的音訊。

共同處理：轉成單聲道、重新取樣成 48 kHz、40 Hz 高通；響度正規化（最響的 400 ms 視窗 RMS，目標 -12 dBFS；循環檔改用整段 RMS），接著用 look-ahead 峰值限制器壓到 −1 dBFS；非循環檔再以 −45 dBFS 修剪頭尾靜音（保留 5 ms pre-roll）、加 5 ms 淡入／10 ms 淡出（超過長度上限而截斷的檔案改用 60 ms 淡出）；最後加 TPDF dither，寫成 16-bit little-endian PCM 的 CAF。

| 我們的檔案 | 群組 | 原始標題 | 作者 | 來源 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `alarm-siren1_01.caf` | `alarm.siren1` | police motorcycle sirene clean .WAV | ikbenraar | <https://freesound.org/people/ikbenraar/sounds/135720/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #135720；無縫循環：自 11.00 s 起取 5.64 s，40 ms 交叉淡化（接縫波形相關 0.99）；成品 5.64 s |
| `alarm-siren2_01.caf` | `alarm.siren2` | Bell better mic  off axis.wav | jameswrowles | <https://freesound.org/people/jameswrowles/sounds/323239/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #323239；無縫循環：自 0.50 s 起取 3.75 s，40 ms 交叉淡化（接縫波形相關 0.59）；成品 3.75 s |
| `alarm-siren3_01.caf` | `alarm.siren3` | CarAlarm.wav | Jlew | <https://freesound.org/people/Jlew/sounds/53840/> | [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/) | 取自 freesound.org HQ preview MP3 of sound #53840；無縫循環：自 25.50 s 起取 3.50 s，40 ms 交叉淡化（接縫波形相關 1.00）；成品 3.50 s |
| `alarm-armed_01.caf` | `alarm.armed` | car chirp.wav | FreqMan | <https://freesound.org/people/FreqMan/sounds/24550/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | 取自 freesound.org HQ preview MP3 of sound #24550；比目標響度低 3 dB；成品 0.72 s |
| `alarm-armed_02.caf` | `alarm.armed` | switching the car alarm on and off.aif | Tomlija | <https://freesound.org/people/Tomlija/sounds/104803/> | [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/) | 取自 freesound.org HQ preview MP3 of sound #104803；擷取 0.30–1.20 s；比目標響度低 3 dB；成品 0.23 s |
| `alarm-armed_03.caf` | `alarm.armed` | Digital Audio — twoTone1.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；比目標響度低 3 dB；成品 0.37 s |
| `alarm-disarmed_01.caf` | `alarm.disarmed` | switching the car alarm on and off.aif | Tomlija | <https://freesound.org/people/Tomlija/sounds/104803/> | [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/) | 取自 freesound.org HQ preview MP3 of sound #104803；擷取 1.80–3.60 s；比目標響度低 3 dB；成品 1.25 s |
| `alarm-disarmed_02.caf` | `alarm.disarmed` | Notification | Fupicat | <https://freesound.org/people/Fupicat/sounds/538149/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #538149；比目標響度低 3 dB；成品 0.65 s |
| `alarm-disarmed_03.caf` | `alarm.disarmed` | Interface Sounds — confirmation_002.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/interface-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；比目標響度低 3 dB；成品 0.52 s |
