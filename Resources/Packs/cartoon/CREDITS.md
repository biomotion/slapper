# 卡通（彈簧、叭叭、滑倒） — 音效來源與授權

本音效包的所有音檔都來自 [Freesound](https://freesound.org)，使用各音效頁面公開的 HQ 預覽檔（MP3 128 kbps）再加工。授權以下載當天（2026-10-18）音效頁面標示為準。

共同的加工步驟（以本機 AVFoundation 工具處理）：轉單聲道 48 kHz；30 Hz 高通去直流；去除頭尾靜音（約峰值 −45 dB，金屬類 −55 dB 以保留餘韻），並略過開頭微弱的前音以降低拍打後的反應延遲，保留 5 ms 前導；最多 5 ms 淡入、10 ms 以上淡出；超過 2.5 秒的截短並加長淡出；同包內依 K-weighted（BS.1770）主體 RMS 正規化到約 −16 dBFS（輕拍級再 −2 dB）；look-ahead 限制器把峰值壓在 −1 dBFS；TPDF dither 後輸出 16-bit little-endian PCM、48 kHz、單聲道 CAF。

`slap` 群組收錄全部音檔，順序由輕到重（escalation 模式使用）；`slap.tap`／`slap.slap`／`slap.punch` 分別是輕拍／拍打／重擊三級。

| 檔名 | 等級 | 原始標題 | 作者 | 來源頁面 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `slap_01.caf` | 輕拍 | Squeaky Toy #1 | Breviceps | <https://freesound.org/people/Breviceps/sounds/468443/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_02.caf` | 輕拍 | Squeaky Dog Toy | DANMITCH3LL | <https://freesound.org/people/DANMITCH3LL/sounds/232017/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_03.caf` | 輕拍 | Boink_v3.wav | simon.rue | <https://freesound.org/people/simon.rue/sounds/61847/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_04.caf` | 輕拍 | Bicycle Horn | AntumDeluge | <https://freesound.org/people/AntumDeluge/sounds/188039/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_05.caf` | 輕拍 | Clown_Horn.mp3 | inplay | <https://freesound.org/people/inplay/sounds/251611/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_06.caf` | 拍打 | Boing 2 | magnuswaker | <https://freesound.org/people/magnuswaker/sounds/540790/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_07.caf` | 拍打 | BaDoink.wav | BaDoink | <https://freesound.org/people/BaDoink/sounds/565800/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_08.caf` | 拍打 | Bonk.wav | facklere | <https://freesound.org/people/facklere/sounds/458572/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_09.caf` | 拍打 | Bike Horn double toot.wav | Stickinthemud | <https://freesound.org/people/Stickinthemud/sounds/27882/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_10.caf` | 拍打 | Rubber Chicken 1.wav | dogwomble | <https://freesound.org/people/dogwomble/sounds/475734/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_11.caf` | 拍打 | Slide Whistle, Descending, A.wav | InspectorJ | <https://freesound.org/people/InspectorJ/sounds/402581/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_12.caf` | 拍打 | FX swanee whistle up.wav | v0idation | <https://freesound.org/people/v0idation/sounds/497092/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_13.caf` | 拍打 | Slap - Cartoony | AdminMP | <https://freesound.org/people/AdminMP/sounds/383201/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF; 備註：原檔是 CC0 素材的 remix：“whip02.wav” by snowflakes（<https://freesound.org/people/snowflakes/sounds/72190/>）與 “face punch.aif” by makemebad（<https://freesound.org/people/makemebad/sounds/95735/>），兩者皆 CC0 |
| `slap_14.caf` | 重擊 | Boing.wav | juskiddink | <https://freesound.org/people/juskiddink/sounds/140867/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_15.caf` | 重擊 | Bonk Sound effect | thecoolcookie17 | <https://freesound.org/people/thecoolcookie17/sounds/573047/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_16.caf` | 重擊 | Slip.wav | fordps3 | <https://freesound.org/people/fordps3/sounds/533233/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_17.caf` | 重擊 | TOONImpt-CU_Slip And Fall 02_Nicholas Judy_TDC | designerschoice | <https://freesound.org/people/designerschoice/sounds/805086/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_18.caf` | 重擊 | Cartoon Fall | plasterbrain | <https://freesound.org/people/plasterbrain/sounds/395443/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_19.caf` | 重擊 | cartoon-sound-single-boing | sdroliasnick | <https://freesound.org/people/sdroliasnick/sounds/731262/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_20.caf` | 重擊 | Cartoon, Stunned 02.wav | LilMati | <https://freesound.org/people/LilMati/sounds/455215/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |

## 姓名標示

以下作者的作品採 Creative Commons 姓名標示授權，依授權條款在此標示（標題、作者、來源連結、授權如上表；本包對原檔做了上表所列的修改）：

- DANMITCH3LL（CC BY 4.0）
- InspectorJ（CC BY 4.0）
- Stickinthemud（CC BY 4.0）
- designerschoice（CC BY 4.0）
- dogwomble（CC BY 4.0）
- fordps3（CC BY 4.0）
- juskiddink（CC BY 4.0）

CC0 1.0 的作品依其授權不需要姓名標示，仍列在上表以示感謝。
