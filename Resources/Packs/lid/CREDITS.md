# 開闔蓋（lid）— CREDITS

開蓋（`lid.open`）與闔蓋（`lid.close`）各自的音效：門聲、上升／下降音效、提示音與短樂句。

所有素材都是作者以自由授權釋出的錄音或音效（CC0、CC BY、CC BY-SA）。沒有使用 SlapMac 或任何遊戲、動畫、電影、商業產品的音訊。

共同處理：轉成單聲道、重新取樣成 48 kHz、40 Hz 高通；響度正規化（最響的 400 ms 視窗 RMS，目標 -15 dBFS；循環檔改用整段 RMS），接著用 look-ahead 峰值限制器壓到 −1 dBFS；非循環檔再以 −45 dBFS 修剪頭尾靜音（保留 5 ms pre-roll）、加 5 ms 淡入／10 ms 淡出（超過長度上限而截斷的檔案改用 60 ms 淡出）；最後加 TPDF dither，寫成 16-bit little-endian PCM 的 CAF。

| 我們的檔案 | 群組 | 原始標題 | 作者 | 來源 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `lid-open_01.caf` | `lid.open` | RPG Audio — doorOpen_1.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/rpg-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.91 s |
| `lid-open_02.caf` | `lid.open` | Sci-Fi Sounds — doorOpen_001.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/sci-fi-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.52 s |
| `lid-open_03.caf` | `lid.open` | brush-rising-woosh-muffle-000212_0029S3_D 057-062 069-100 003-007.wav | Gerent | <https://freesound.org/people/Gerent/sounds/558736/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #558736；擷取 0.30–1.50 s；成品 0.96 s |
| `lid-open_04.caf` | `lid.open` | Computer Chimes - Notification.aif | marlonnnnnn | <https://freesound.org/people/marlonnnnnn/sounds/351879/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #351879；成品 0.51 s |
| `lid-open_05.caf` | `lid.open` | Tada Fanfare A | plasterbrain | <https://freesound.org/people/plasterbrain/sounds/397355/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #397355；成品 1.52 s |
| `lid-open_06.caf` | `lid.open` | Cliche Magic Spell Sound | qubodup（剪輯自 Sailor55 的〈Music Box Comb〉：<https://freesound.org/people/Sailor55/sounds/817354/>，CC0） | <https://freesound.org/people/qubodup/sounds/817466/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #817466；截斷到 2.0 s；成品 2.00 s |
| `lid-close_01.caf` | `lid.close` | RPG Audio — doorClose_2.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/rpg-audio> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.54 s |
| `lid-close_02.caf` | `lid.close` | Sci-Fi Sounds — doorClose_001.ogg | Kenney (www.kenney.nl) | <https://kenney.nl/assets/sci-fi-sounds> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 OGG Vorbis inside the pack's zip；成品 0.52 s |
| `lid-close_03.caf` | `lid.close` | thud.wav | xggw | <https://freesound.org/people/xggw/sounds/339114/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #339114；成品 0.86 s |
| `lid-close_04.caf` | `lid.close` | Power Down | noirenex | <https://freesound.org/people/noirenex/sounds/159399/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #159399；成品 1.86 s |
| `lid-close_05.caf` | `lid.close` | TV Shutdown | LilMati | <https://freesound.org/people/LilMati/sounds/523553/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #523553；成品 0.60 s |
| `lid-close_06.caf` | `lid.close` | Fail Sound (Wa-Wa-Wah, with Staccato) | YoshikaMiyafuji | <https://freesound.org/people/YoshikaMiyafuji/sounds/835112/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #835112；成品 1.59 s |
