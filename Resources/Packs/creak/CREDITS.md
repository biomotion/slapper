# 蓋子吱嘎聲（creak）— CREDITS

依開闔速度調整音高與音量的吱嘎門聲。`lid.creak` 的每個檔案都是**無縫循環**（在接近零交越點切開，並以 40 ms 交叉淡化接回開頭），請以循環方式播放。

所有素材都是作者以自由授權釋出的錄音或音效（CC0、CC BY、CC BY-SA）。沒有使用 SlapMac 或任何遊戲、動畫、電影、商業產品的音訊。

共同處理：轉成單聲道、重新取樣成 48 kHz、40 Hz 高通；響度正規化（最響的 400 ms 視窗 RMS，目標 -18 dBFS；循環檔改用整段 RMS），接著用 look-ahead 峰值限制器壓到 −1 dBFS；非循環檔再以 −45 dBFS 修剪頭尾靜音（保留 5 ms pre-roll）、加 5 ms 淡入／10 ms 淡出（超過長度上限而截斷的檔案改用 60 ms 淡出）；最後加 TPDF dither，寫成 16-bit little-endian PCM 的 CAF。

| 我們的檔案 | 群組 | 原始標題 | 作者 | 來源 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `lid-creak_01.caf` | `lid.creak` | DOOR LONG CREAK 5.wav | HowardV | <https://freesound.org/people/HowardV/sounds/393801/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #393801；無縫循環：自 2.80 s 起取 2.48 s，50 ms 交叉淡化（接縫波形相關 0.38）；成品 2.48 s |
| `lid-creak_02.caf` | `lid.creak` | slow door hinges_nm.wav | Alex_hears_things | <https://freesound.org/people/Alex_hears_things/sounds/316683/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #316683；無縫循環：自 6.20 s 起取 2.01 s，50 ms 交叉淡化（接縫波形相關 0.08）；成品 2.01 s |
| `lid-creak_03.caf` | `lid.creak` | large_creaking_door.wav | gregswinford（由 HerbertBoland 的〈Creak_3.wav〉放慢而成：<https://freesound.org/people/HerbertBoland/sounds/29690/>，CC BY 4.0） | <https://freesound.org/people/gregswinford/sounds/70101/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | 取自 freesound.org HQ preview MP3 of sound #70101；無縫循環：自 0.80 s 起取 3.45 s，50 ms 交叉淡化（接縫波形相關 0.15）；成品 3.45 s |
| `lid-creak_04.caf` | `lid.creak` | Foley_Mechanism_Wheel_Moderate_Rusty_Loop_Mono.wav | Nox_Sound | <https://freesound.org/people/Nox_Sound/sounds/559470/> | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | 取自 freesound.org HQ preview MP3 of sound #559470；無縫循環：自 3.20 s 起取 4.28 s，50 ms 交叉淡化（接縫波形相關 0.51）；成品 4.28 s |
