# 山羊（咩咩叫到崩潰尖叫） — 音效來源與授權

本音效包的所有音檔都來自 [Freesound](https://freesound.org)，使用各音效頁面公開的 HQ 預覽檔（MP3 128 kbps）再加工。授權以下載當天（2026-10-18）音效頁面標示為準。

共同的加工步驟（以本機 AVFoundation 工具處理）：轉單聲道 48 kHz；30 Hz 高通去直流；去除頭尾靜音（約峰值 −45 dB，金屬類 −55 dB 以保留餘韻），並略過開頭微弱的前音以降低拍打後的反應延遲，保留 5 ms 前導；最多 5 ms 淡入、10 ms 以上淡出；超過 2.5 秒的截短並加長淡出；同包內依 K-weighted（BS.1770）主體 RMS 正規化到約 −16 dBFS（輕拍級再 −2 dB）；look-ahead 限制器把峰值壓在 −1 dBFS；TPDF dither 後輸出 16-bit little-endian PCM、48 kHz、單聲道 CAF。

`slap` 群組收錄全部音檔，順序由輕到重（escalation 模式使用）；`slap.tap`／`slap.slap`／`slap.punch` 分別是輕拍／拍打／重擊三級。

| 檔名 | 等級 | 原始標題 | 作者 | 來源頁面 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `slap_01.caf` | 輕拍 | Goats - Billy in Rut, Take 4 | TheKingOfGeeks360 | <https://freesound.org/people/TheKingOfGeeks360/sounds/866773/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_02.caf` | 輕拍 | goat2.mp3 | saha213131 | <https://freesound.org/people/saha213131/sounds/691476/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.2 s–end; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_03.caf` | 輕拍 | goat.mp3 | saha213131 | <https://freesound.org/people/saha213131/sounds/689407/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_04.caf` | 輕拍 | Goat 5 (C).wav | confusion_music | <https://freesound.org/people/confusion_music/sounds/103414/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_05.caf` | 輕拍 | Goat 1 (C).wav | confusion_music | <https://freesound.org/people/confusion_music/sounds/103410/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_06.caf` | 拍打 | Goat Sound 2.wav | Erokia | <https://freesound.org/people/Erokia/sounds/188182/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_07.caf` | 拍打 | Goats - Kid Bleat, Close Perspective | TheKingOfGeeks360 | <https://freesound.org/people/TheKingOfGeeks360/sounds/792534/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_08.caf` | 拍打 | Single Goat Bleating 2x | Kinoton | <https://freesound.org/people/Kinoton/sounds/581240/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.3 s–1.3 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_09.caf` | 拍打 | Single Goat Bleating 2x | Kinoton | <https://freesound.org/people/Kinoton/sounds/581240/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 2 s–3.1 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_10.caf` | 拍打 | goat.mp3 | saha213131 | <https://freesound.org/people/saha213131/sounds/683259/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0 s–0.85 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_11.caf` | 拍打 | Goat 2 (D).wav | confusion_music | <https://freesound.org/people/confusion_music/sounds/103411/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_12.caf` | 拍打 | Nigerian Dwarf Buck Goat | satoristudios3 | <https://freesound.org/people/satoristudios3/sounds/677220/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_13.caf` | 拍打 | Baby Goat Bleating | OBXJohn | <https://freesound.org/people/OBXJohn/sounds/266616/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_14.caf` | 重擊 | Goat Baa.mp3 | satoristudios3 | <https://freesound.org/people/satoristudios3/sounds/677217/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.17 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_15.caf` | 重擊 | Goats - Billy Goat Bleat | TheKingOfGeeks360 | <https://freesound.org/people/TheKingOfGeeks360/sounds/825399/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_16.caf` | 重擊 | Goat with Laryngitis.MP3 | emilyzitek | <https://freesound.org/people/emilyzitek/sounds/678015/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_17.caf` | 重擊 | goat choir - minor third- two goats bleating simultaneously.WAV | EduFigueres | <https://freesound.org/people/EduFigueres/sounds/267147/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF; 備註：作者自同一段較長錄音擷取 |
| `slap_18.caf` | 重擊 | Happy Goat | poodaddy69 | <https://freesound.org/people/poodaddy69/sounds/495688/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 2.5 s–4.45 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_19.caf` | 重擊 | Goats - Billy in Rut | TheKingOfGeeks360 | <https://freesound.org/people/TheKingOfGeeks360/sounds/846010/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.55 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_20.caf` | 重擊 | TOONAnml-Blue Snowball Microphone, MCU_Goat Screaming, Comedic_Nicholas Judy_TDC | designerschoice | <https://freesound.org/people/designerschoice/sounds/805061/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |

## 姓名標示

以下作者的作品採 Creative Commons 姓名標示授權，依授權條款在此標示（標題、作者、來源連結、授權如上表；本包對原檔做了上表所列的修改）：

- EduFigueres（CC BY 4.0）
- OBXJohn（CC BY 4.0）
- confusion_music（CC BY 4.0）
- designerschoice（CC BY 4.0）

CC0 1.0 的作品依其授權不需要姓名標示，仍列在上表以示感謝。
