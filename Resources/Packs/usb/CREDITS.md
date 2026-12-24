# USB 插拔（usb）— CREDITS

USB 裝置插入（`usb.attach`）、拔除（`usb.detach`），以及接上／拔掉充電器（`power.connect`／`power.disconnect`）。

所有素材都是作者以自由授權釋出的錄音或音效（CC0、CC BY、CC BY-SA）。沒有使用 SlapMac 或任何遊戲、動畫、電影、商業產品的音訊。

共同處理：轉成單聲道、重新取樣成 48 kHz、40 Hz 高通；響度正規化（最響的 400 ms 視窗 RMS，目標 -15 dBFS；循環檔改用整段 RMS），接著用 look-ahead 峰值限制器壓到 −1 dBFS；非循環檔再以 −45 dBFS 修剪頭尾靜音（保留 5 ms pre-roll）、加 5 ms 淡入／10 ms 淡出（超過長度上限而截斷的檔案改用 60 ms 淡出）；最後加 TPDF dither，寫成 16-bit little-endian PCM 的 CAF。

| 我們的檔案 | 群組 | 原始標題 | 作者 | 來源 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `usb-attach_01.caf` | `usb.attach` | Plug IN | unfa | <https://freesound.org/people/unfa/sounds/170379/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #170379；成品 0.48 s |
| `usb-attach_02.caf` | `usb.attach` | Interface Sounds — switch_003.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/interface-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.23 s |
| `usb-attach_03.caf` | `usb.attach` | Digital Audio — zapThreeToneUp.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 1.10 s |
| `usb-attach_04.caf` | `usb.attach` | Digital Audio — highUp.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.37 s |
| `usb-attach_05.caf` | `usb.attach` | Interface Sounds — maximize_005.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/interface-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.52 s |
| `usb-attach_06.caf` | `usb.attach` | Wake Up the Robot | plasterbrain | <https://freesound.org/people/plasterbrain/sounds/266166/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #266166；成品 2.21 s |
| `usb-detach_01.caf` | `usb.detach` | Plug OUT | unfa | <https://freesound.org/people/unfa/sounds/170378/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #170378；成品 1.18 s |
| `usb-detach_02.caf` | `usb.detach` | Interface Sounds — close_002.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/interface-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.31 s |
| `usb-detach_03.caf` | `usb.detach` | Pop sound | deraj | <https://freesound.org/people/deraj/sounds/202230/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #202230；成品 0.21 s |
| `usb-detach_04.caf` | `usb.detach` | Digital Audio — zapThreeToneDown.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 1.24 s |
| `usb-detach_05.caf` | `usb.detach` | Digital Audio — lowDown.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.56 s |
| `usb-detach_06.caf` | `usb.detach` | Interface Sounds — minimize_005.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/interface-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.51 s |
| `power-connect_01.caf` | `power.connect` | Charge up | SamsterBirdies | <https://freesound.org/people/SamsterBirdies/sounds/483883/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #483883；成品 0.47 s |
| `power-connect_02.caf` | `power.connect` | Machine Charge.wav | Glitchedtones | <https://freesound.org/people/Glitchedtones/sounds/375925/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #375925；成品 2.49 s |
| `power-connect_03.caf` | `power.connect` | Digital Audio — powerUp1.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/digital-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.96 s |
| `power-disconnect_01.caf` | `power.disconnect` | sci fi device powers down | squidge316 | <https://freesound.org/people/squidge316/sounds/443465/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #443465；成品 1.52 s |
| `power-disconnect_02.caf` | `power.disconnect` | Power down 2 - Rpg | colorsCrimsonTears | <https://freesound.org/people/colorsCrimsonTears/sounds/609025/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #609025；成品 1.67 s |
| `power-disconnect_03.caf` | `power.disconnect` | power-down-01.wav | newagesoup | <https://freesound.org/people/newagesoup/sounds/348249/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #348249；擷取 1.00–2.70 s；成品 1.30 s |
